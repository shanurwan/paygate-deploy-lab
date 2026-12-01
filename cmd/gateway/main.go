// gateway terminates terminal payment sessions (one WebSocket per terminal)
// and forwards payments to the acquirer host.
//
// DRAIN=off is the common default: SIGTERM ends the process, and every
// session on the pod is cut, including payments waiting on the acquirer.
// DRAIN=on: on SIGTERM the pod reports not-ready, keeps serving while the
// load balancer removes it, then stops starting new payments (answers
// "retry"), lets in-flight payments finish, closes each idle session with
// 1012 (service restart), and exits.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"

	"github.com/shanurwan/paygate-deploy-lab/internal/protocol"
	"github.com/shanurwan/paygate-deploy-lab/internal/store"
)

var (
	mSessions = promauto.NewGauge(prometheus.GaugeOpts{Name: "gateway_sessions_active", Help: "Open terminal sessions."})
	mInflight = promauto.NewGauge(prometheus.GaugeOpts{Name: "gateway_payments_inflight", Help: "Payments waiting on the acquirer."})
	mDraining = promauto.NewGauge(prometheus.GaugeOpts{Name: "gateway_draining", Help: "1 while the pod drains."})
	mPayments = promauto.NewCounterVec(prometheus.CounterOpts{Name: "gateway_payments_total", Help: "Payment messages by outcome."}, []string{"outcome"})
	mDuration = promauto.NewHistogram(prometheus.HistogramOpts{Name: "gateway_acquirer_seconds", Help: "Acquirer authorise latency.",
		Buckets: []float64{.25, .5, 1, 1.5, 2, 3, 5, 10}})
	mClosed = promauto.NewCounterVec(prometheus.CounterOpts{Name: "gateway_sessions_closed_total", Help: "Sessions closed by reason."}, []string{"reason"})
)

type config struct {
	Drain        bool
	DrainDelay   time.Duration // keep serving while the endpoint is removed
	DrainTimeout time.Duration // give up waiting for in-flight payments
	StaleAfter   time.Duration // a pending key older than this, unknown to the acquirer, is re-sent
	AcquirerURL  string
	Secret       []byte
	PublicWSURL  string
}

type session struct {
	id       string
	conn     *websocket.Conn
	inflight atomic.Int32
	goaway   atomic.Int64 // unix ms when goaway was sent
}

type gateway struct {
	cfg      config
	log      *slog.Logger
	store    store.Store
	http     *http.Client
	ready    atomic.Bool
	draining atomic.Bool
	inflight atomic.Int32

	mu       sync.Mutex
	sessions map[*session]struct{}
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	cfg := config{
		Drain:        os.Getenv("DRAIN") == "on",
		DrainDelay:   envDur("DRAIN_DELAY", 5*time.Second),
		DrainTimeout: envDur("DRAIN_TIMEOUT", 40*time.Second),
		StaleAfter:   envDur("STALE_AFTER", 10*time.Second),
		AcquirerURL:  envOr("ACQUIRER_URL", "http://acquirer:8081"),
		Secret:       []byte(envOr("SESSION_SECRET", "dev-only-secret")),
		PublicWSURL:  os.Getenv("PUBLIC_WS_URL"),
	}
	st, err := newStore(context.Background())
	if err != nil {
		log.Error("store", "err", err)
		os.Exit(1)
	}
	g := &gateway{cfg: cfg, log: log, store: st, sessions: map[*session]struct{}{},
		http: &http.Client{Timeout: 15 * time.Second}}
	g.ready.Store(true)

	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/token", g.token)
	mux.HandleFunc("GET /v1/ws", g.ws)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if !g.ready.Load() {
			http.Error(w, "draining", http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	mux.Handle("GET /metrics", promhttp.Handler())
	srv := &http.Server{Addr: ":" + envOr("PORT", "8080"), Handler: mux, ReadHeaderTimeout: 5 * time.Second}

	if cfg.Drain {
		sig := make(chan os.Signal, 1)
		signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
		go func() {
			<-sig
			g.drain(srv)
			os.Exit(0)
		}()
	}
	log.Info("gateway listening", "addr", srv.Addr, "drain", cfg.Drain)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Error("server", "err", err)
		os.Exit(1)
	}
	select {} // drain goroutine exits the process
}

func newStore(ctx context.Context) (store.Store, error) {
	table := os.Getenv("DYNAMODB_TABLE")
	if table == "" {
		return store.NewMemory(), nil
	}
	awsCfg, err := awsconfig.LoadDefaultConfig(ctx)
	if err != nil {
		return nil, err
	}
	client := dynamodb.NewFromConfig(awsCfg, func(o *dynamodb.Options) {
		if ep := os.Getenv("DYNAMODB_ENDPOINT"); ep != "" {
			o.BaseEndpoint = aws.String(ep)
		}
	})
	return &store.Dynamo{Client: client, Table: table, TTL: 7 * 24 * time.Hour}, nil
}

// ---- session bootstrap ----

func (g *gateway) sign(terminal string, exp int64) string {
	payload := fmt.Sprintf("%s.%d", terminal, exp)
	mac := hmac.New(sha256.New, g.cfg.Secret)
	mac.Write([]byte(payload))
	return base64.RawURLEncoding.EncodeToString([]byte(payload)) + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (g *gateway) verify(tok string) (string, bool) {
	p, sig, ok := strings.Cut(tok, ".")
	if !ok {
		return "", false
	}
	raw, err := base64.RawURLEncoding.DecodeString(p)
	if err != nil {
		return "", false
	}
	terminal, expS, ok := strings.Cut(string(raw), ".")
	if !ok {
		return "", false
	}
	var exp int64
	if _, err := fmt.Sscan(expS, &exp); err != nil || time.Now().Unix() > exp {
		return "", false
	}
	want := g.sign(terminal, exp)
	return terminal, hmac.Equal([]byte(want), []byte(p+"."+sig))
}

func (g *gateway) token(w http.ResponseWriter, r *http.Request) {
	var req protocol.TokenRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.TerminalID == "" {
		http.Error(w, "terminal_id required", http.StatusBadRequest)
		return
	}
	wsURL := g.cfg.PublicWSURL
	if wsURL == "" {
		wsURL = "ws://" + r.Host + "/v1/ws"
	}
	resp := protocol.TokenResponse{Token: g.sign(req.TerminalID, time.Now().Add(10*time.Minute).Unix()), WSURL: wsURL}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

// ---- sessions ----

func (g *gateway) ws(w http.ResponseWriter, r *http.Request) {
	terminal, ok := g.verify(r.URL.Query().Get("token"))
	if !ok {
		http.Error(w, "invalid token", http.StatusUnauthorized)
		return
	}
	if g.draining.Load() {
		http.Error(w, "draining", http.StatusServiceUnavailable)
		return
	}
	c, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	s := &session{id: terminal, conn: c}
	g.mu.Lock()
	g.sessions[s] = struct{}{}
	g.mu.Unlock()
	mSessions.Inc()
	defer func() {
		g.mu.Lock()
		delete(g.sessions, s)
		g.mu.Unlock()
		mSessions.Dec()
	}()
	if g.draining.Load() { // raced with drain start
		g.sendGoAway(s)
	}

	ctx := r.Context()
	for {
		var m protocol.Msg
		if err := wsjson.Read(ctx, c, &m); err != nil {
			reason := "client"
			if websocket.CloseStatus(err) == websocket.StatusServiceRestart {
				reason = "drain"
			}
			mClosed.WithLabelValues(reason).Inc()
			return
		}
		switch m.Type {
		case protocol.TypePayment:
			if g.draining.Load() {
				mPayments.WithLabelValues("retry_draining").Inc()
				g.send(s, protocol.Msg{Type: protocol.TypeRetry, Key: m.Key, Reason: "draining"})
				continue
			}
			s.inflight.Add(1)
			g.inflight.Add(1)
			mInflight.Inc()
			g.send(s, protocol.Msg{Type: protocol.TypeAccepted, Key: m.Key})
			go func(m protocol.Msg) {
				defer func() { s.inflight.Add(-1); g.inflight.Add(-1); mInflight.Dec() }()
				g.send(s, g.pay(m))
			}(m)
		case protocol.TypeQuery:
			go func(m protocol.Msg) { g.send(s, g.query(m.Key)) }(m)
		}
	}
}

func (g *gateway) send(s *session, m protocol.Msg) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = wsjson.Write(ctx, s.conn, m)
}

func (g *gateway) sendGoAway(s *session) {
	if s.goaway.CompareAndSwap(0, time.Now().UnixMilli()) {
		g.send(s, protocol.Msg{Type: protocol.TypeGoAway, Reason: "draining"})
	}
}

// ---- payments ----

// pay starts or resumes a payment. The idempotency record is created before
// the acquirer is called, so a key resent to any replica is never charged
// twice.
func (g *gateway) pay(m protocol.Msg) protocol.Msg {
	// Detached from the session: if the terminal disconnects, the payment
	// still completes and is recorded for a later query.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	rec, created, err := g.store.Begin(ctx, store.Record{Key: m.Key, Purchase: m.Purchase, Amount: m.Amount,
		Status: protocol.StatusPending, Created: time.Now()})
	if err != nil {
		g.log.Error("store begin", "key", m.Key, "err", err)
		mPayments.WithLabelValues("store_error").Inc()
		return protocol.Msg{Type: protocol.TypeResult, Key: m.Key, Status: protocol.StatusPending, Reason: "store"}
	}
	if !created {
		mPayments.WithLabelValues("resumed").Inc()
		return g.resolve(ctx, rec)
	}
	return g.authorize(ctx, rec)
}

func (g *gateway) query(key string) protocol.Msg {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	rec, err := g.store.Get(ctx, key)
	if errors.Is(err, store.ErrNotFound) {
		return protocol.Msg{Type: protocol.TypeResult, Key: key, Status: protocol.StatusUnknown}
	}
	if err != nil {
		return protocol.Msg{Type: protocol.TypeResult, Key: key, Status: protocol.StatusPending, Reason: "store"}
	}
	return g.resolve(ctx, rec)
}

// resolve answers for an existing key. A pending key is checked with the
// acquirer (status inquiry); only if the acquirer never saw it and the record
// is stale is the authorisation sent again.
func (g *gateway) resolve(ctx context.Context, rec store.Record) protocol.Msg {
	if rec.Status != protocol.StatusPending {
		return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: rec.Status, AuthCode: rec.AuthCode}
	}
	c, found, err := g.inquire(ctx, rec.Key)
	if err == nil && found {
		_ = g.store.Complete(ctx, rec.Key, c.Status, c.AuthCode)
		mPayments.WithLabelValues("recovered_by_inquiry").Inc()
		return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: c.Status, AuthCode: c.AuthCode}
	}
	if err == nil && time.Since(rec.Created) > g.cfg.StaleAfter {
		mPayments.WithLabelValues("resent_stale").Inc()
		return g.authorize(ctx, rec)
	}
	return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: protocol.StatusPending}
}

type acqCharge struct {
	Status   string `json:"status"`
	AuthCode string `json:"auth_code"`
}

func (g *gateway) authorize(ctx context.Context, rec store.Record) protocol.Msg {
	body, _ := json.Marshal(map[string]any{"ref": rec.Key, "purchase": rec.Purchase, "amount": rec.Amount})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, g.cfg.AcquirerURL+"/authorize", strings.NewReader(string(body)))
	req.Header.Set("Content-Type", "application/json")
	start := time.Now()
	resp, err := g.http.Do(req)
	if err != nil {
		mPayments.WithLabelValues("acquirer_error").Inc()
		return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: protocol.StatusPending, Reason: "acquirer"}
	}
	defer resp.Body.Close()
	mDuration.Observe(time.Since(start).Seconds())
	var c acqCharge
	if resp.StatusCode != http.StatusOK || json.NewDecoder(resp.Body).Decode(&c) != nil {
		mPayments.WithLabelValues("acquirer_error").Inc()
		return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: protocol.StatusPending, Reason: "acquirer"}
	}
	if err := g.store.Complete(ctx, rec.Key, c.Status, c.AuthCode); err != nil {
		g.log.Error("store complete", "key", rec.Key, "err", err)
	}
	mPayments.WithLabelValues(c.Status).Inc()
	return protocol.Msg{Type: protocol.TypeResult, Key: rec.Key, Status: c.Status, AuthCode: c.AuthCode}
}

func (g *gateway) inquire(ctx context.Context, key string) (acqCharge, bool, error) {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, g.cfg.AcquirerURL+"/authorize/"+key, nil)
	resp, err := g.http.Do(req)
	if err != nil {
		return acqCharge{}, false, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return acqCharge{}, false, nil
	}
	if resp.StatusCode != http.StatusOK {
		return acqCharge{}, false, fmt.Errorf("inquiry: %s", resp.Status)
	}
	var c acqCharge
	return c, true, json.NewDecoder(resp.Body).Decode(&c)
}

// ---- drain ----

func (g *gateway) drain(srv *http.Server) {
	start := time.Now()
	g.ready.Store(false)
	g.log.Info("drain: not ready, still serving", "delay", g.cfg.DrainDelay)
	time.Sleep(g.cfg.DrainDelay)

	g.draining.Store(true)
	mDraining.Set(1)
	g.mu.Lock()
	for s := range g.sessions {
		go g.sendGoAway(s)
	}
	g.mu.Unlock()

	deadline := time.Now().Add(g.cfg.DrainTimeout)
	for time.Now().Before(deadline) {
		g.mu.Lock()
		left := len(g.sessions)
		for s := range g.sessions {
			ga := s.goaway.Load()
			if s.inflight.Load() == 0 && ga != 0 && time.Since(time.UnixMilli(ga)) > time.Second {
				go s.conn.Close(websocket.StatusServiceRestart, "draining")
			}
		}
		g.mu.Unlock()
		if left == 0 && g.inflight.Load() == 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = srv.Shutdown(ctx)
	g.log.Info("drain: done", "took", time.Since(start).String(), "inflight_left", g.inflight.Load())
}

func envDur(k string, d time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(k)); err == nil {
		return v
	}
	return d
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
