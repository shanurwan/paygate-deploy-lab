// loadgen simulates a fleet of payment terminals holding one session each.
//
// CLIENT=legacy models terminals you cannot update: when the session drops
// while a payment is in flight, the terminal shows "outcome unknown" and the
// cashier presents the card again (a new payment key for the same purchase).
// CLIENT=resilient reconnects and resumes the same key, so the gateway can
// answer from its idempotency record.
//
// At the end it reads the acquirer ledger and prints one JSON summary.
package main

import (
	"bytes"
	"context"
	crand "crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/rand/v2"
	"net/http"
	"os"
	"regexp"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/shanurwan/paygate-deploy-lab/internal/protocol"
)

type stats struct {
	started, approved, declined          atomic.Int64
	unknownOutcome, represented, resumed atomic.Int64
	retriedDraining, reconnects          atomic.Int64
	connectFailures, unfinished          atomic.Int64
	goaways                              atomic.Int64

	mu         sync.Mutex
	latencies  []time.Duration
	connectErr map[string]int // distinct connect errors and how often each happened
	// per-second timeline since start
	tl map[int]*bucket
}

type bucket struct{ Done, Unknown, Reconnects int }

func (s *stats) at(t0 time.Time) *bucket {
	sec := int(time.Since(t0).Seconds())
	b, ok := s.tl[sec]
	if !ok {
		b = &bucket{}
		s.tl[sec] = b
	}
	return b
}

type purchase struct {
	id     string
	key    string
	amount int64
	start  time.Time
	sent   bool
	resend bool
}

var (
	gatewayURL  = flag.String("gateway", envOr("GATEWAY_URL", "http://gateway:8080"), "gateway base URL")
	acquirerURL = flag.String("acquirer", envOr("ACQUIRER_URL", "http://acquirer:8081"), "acquirer base URL (ledger)")
	terminals   = flag.Int("terminals", 200, "number of terminals")
	duration    = flag.Duration("duration", 120*time.Second, "how long to start new purchases")
	think       = flag.Duration("think", time.Second, "mean pause between purchases per terminal")
	mode        = flag.String("client", envOr("CLIENT", "legacy"), "legacy or resilient")
	resetLedger = flag.Bool("reset-ledger", true, "reset the acquirer ledger before the run")
	caFile      = flag.String("ca", "", "PEM file of the CA that signed the gateway certificate (wss:// to a private CA)")
)

func main() {
	flag.Parse()
	if *mode != "legacy" && *mode != "resilient" {
		fmt.Fprintln(os.Stderr, "client must be legacy or resilient")
		os.Exit(2)
	}
	if *caFile != "" {
		pem, err := os.ReadFile(*caFile)
		pool := x509.NewCertPool()
		if err != nil || !pool.AppendCertsFromPEM(pem) {
			fmt.Fprintln(os.Stderr, "ca: cannot load", *caFile, err)
			os.Exit(2)
		}
		// http.DefaultClient serves both the token request and the WebSocket dial.
		tr := http.DefaultTransport.(*http.Transport).Clone()
		tr.TLSClientConfig = &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}
		tr.MaxIdleConnsPerHost = 64
		http.DefaultClient.Transport = tr
	}
	if *resetLedger {
		resp, err := http.Post(*acquirerURL+"/ledger/reset", "application/json", nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, "reset ledger:", err)
			os.Exit(1)
		}
		resp.Body.Close()
	}
	st := &stats{tl: map[int]*bucket{}}
	t0 := time.Now()
	stopNew := t0.Add(*duration)
	hard, cancel := context.WithDeadline(context.Background(), stopNew.Add(60*time.Second))
	defer cancel()

	var wg sync.WaitGroup
	for i := 0; i < *terminals; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			time.Sleep(time.Duration(rand.Int64N(int64(2 * time.Second)))) // spread connects
			t := &terminal{id: fmt.Sprintf("T%05d", i), st: st, t0: t0}
			t.run(hard, stopNew)
		}(i)
	}
	wg.Wait()
	summarize(st, t0)
}

type terminal struct {
	id   string
	st   *stats
	t0   time.Time
	conn *websocket.Conn
}

func (t *terminal) connect(ctx context.Context) error {
	body, _ := json.Marshal(protocol.TokenRequest{TerminalID: t.id})
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, *gatewayURL+"/v1/token", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("token: %s", resp.Status)
	}
	var tr protocol.TokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&tr); err != nil {
		return err
	}
	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(dctx, tr.WSURL+"?token="+tr.Token, nil)
	if err != nil {
		return err
	}
	t.conn = c
	return nil
}

func (t *terminal) closeConn() {
	if t.conn != nil {
		_ = t.conn.CloseNow()
		t.conn = nil
	}
}

func (t *terminal) run(ctx context.Context, stopNew time.Time) {
	defer t.closeConn()
	var cur *purchase
	var reconnectWhenIdle bool
	backoff := 100 * time.Millisecond
	for ctx.Err() == nil {
		if cur == nil && time.Now().After(stopNew) {
			return
		}
		if t.conn == nil {
			if err := t.connect(ctx); err != nil {
				t.st.connectFailures.Add(1)
				t.st.noteConnectErr(err)
				time.Sleep(backoff + time.Duration(rand.Int64N(int64(backoff))))
				backoff = min(backoff*2, 2*time.Second)
				continue
			}
			backoff = 100 * time.Millisecond
		}
		if cur == nil {
			cur = &purchase{id: newID(), amount: 100 + rand.Int64N(20000), start: time.Now()}
			cur.key = newID()
			t.st.started.Add(1)
			cur.resend = true
		}
		if cur.resend {
			if err := t.write(ctx, protocol.Msg{Type: protocol.TypePayment, Key: cur.key, Purchase: cur.id, Amount: cur.amount}); err != nil {
				t.lost(cur)
				continue
			}
			cur.sent, cur.resend = true, false
		}

		// Wait for the outcome of cur.
		rctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		var m protocol.Msg
		err := wsjson.Read(rctx, t.conn, &m)
		cancel()
		if err != nil {
			if ctx.Err() != nil {
				t.st.unfinished.Add(1)
				return
			}
			t.lost(cur)
			continue
		}
		switch m.Type {
		case protocol.TypeAccepted:
		case protocol.TypeGoAway:
			t.st.goaways.Add(1)
			if *mode == "resilient" {
				reconnectWhenIdle = true
			}
		case protocol.TypeRetry:
			// Not started on this pod: resend the same key elsewhere.
			t.st.retriedDraining.Add(1)
			cur.resend = true
			t.closeConn()
			t.reconnected()
		case protocol.TypeResult:
			if m.Key != cur.key {
				continue
			}
			switch m.Status {
			case protocol.StatusApproved, protocol.StatusDeclined:
				if m.Status == protocol.StatusApproved {
					t.st.approved.Add(1)
				} else {
					t.st.declined.Add(1)
				}
				t.st.mu.Lock()
				t.st.latencies = append(t.st.latencies, time.Since(cur.start))
				t.st.at(t.t0).Done++
				t.st.mu.Unlock()
				cur = nil
				if reconnectWhenIdle {
					reconnectWhenIdle = false
					t.closeConn()
					t.reconnected()
				}
				time.Sleep(time.Duration(rand.Int64N(int64(2 * *think))))
			case protocol.StatusPending:
				time.Sleep(time.Second)
				_ = t.write(ctx, protocol.Msg{Type: protocol.TypeQuery, Key: cur.key})
			case protocol.StatusUnknown:
				cur.resend = true
			}
		}
	}
	if cur != nil {
		t.st.unfinished.Add(1)
	}
}

func (t *terminal) write(ctx context.Context, m protocol.Msg) error {
	wctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return wsjson.Write(wctx, t.conn, m)
}

// lost handles a session that dropped while cur was outstanding.
func (t *terminal) lost(cur *purchase) {
	t.closeConn()
	t.reconnected()
	if cur == nil || !cur.sent {
		if cur != nil {
			cur.resend = true
		}
		return
	}
	if *mode == "legacy" {
		// The terminal cannot tell whether the card was charged. The cashier
		// presents the card again: same purchase, new payment key.
		t.st.unknownOutcome.Add(1)
		t.st.represented.Add(1)
		t.st.mu.Lock()
		t.st.at(t.t0).Unknown++
		t.st.mu.Unlock()
		cur.key = newID()
	} else {
		t.st.resumed.Add(1)
	}
	cur.resend = true
}

func (t *terminal) reconnected() {
	t.st.reconnects.Add(1)
	t.st.mu.Lock()
	t.st.at(t.t0).Reconnects++
	t.st.mu.Unlock()
}

func summarize(st *stats, t0 time.Time) {
	lat := st.latencies
	sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
	pct := func(p float64) string {
		if len(lat) == 0 {
			return "0s"
		}
		return lat[min(len(lat)-1, int(p*float64(len(lat))))].Round(10 * time.Millisecond).String()
	}
	ledger := map[string]int{}
	if resp, err := http.Get(*acquirerURL + "/ledger"); err == nil {
		_ = json.NewDecoder(resp.Body).Decode(&ledger)
		resp.Body.Close()
	} else {
		fmt.Fprintln(os.Stderr, "ledger:", err)
	}
	secs := make([]int, 0, len(st.tl))
	for k := range st.tl {
		secs = append(secs, k)
	}
	sort.Ints(secs)
	timeline := make([][4]int, 0, len(secs))
	for _, k := range secs {
		b := st.tl[k]
		timeline = append(timeline, [4]int{k, b.Done, b.Unknown, b.Reconnects})
	}
	out := map[string]any{
		"client":                               *mode,
		"terminals":                            *terminals,
		"elapsed":                              time.Since(t0).Round(time.Second).String(),
		"purchases_started":                    st.started.Load(),
		"approved":                             st.approved.Load(),
		"declined":                             st.declined.Load(),
		"unfinished":                           st.unfinished.Load(),
		"outcome_unknown_at_till":              st.unknownOutcome.Load(),
		"card_presented_again":                 st.represented.Load(),
		"resumed_same_key":                     st.resumed.Load(),
		"retry_from_draining_pod":              st.retriedDraining.Load(),
		"goaway_received":                      st.goaways.Load(),
		"reconnects":                           st.reconnects.Load(),
		"connect_failures":                     st.connectFailures.Load(),
		"connect_errors":                       st.connectErrors(),
		"latency_p50":                          pct(0.50),
		"latency_p99":                          pct(0.99),
		"latency_max":                          pct(1.0),
		"acquirer_ledger":                      ledger,
		"timeline_sec_done_unknown_reconnects": timeline,
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(out)
}

func newID() string {
	b := make([]byte, 12)
	if _, err := crand.Read(b); err != nil {
		panic(errors.New("crypto/rand"))
	}
	return hex.EncodeToString(b)
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func (s *stats) noteConnectErr(err error) {
	// Drop the query string (it carries the session token) and keep the cause.
	msg := tokenInURL.ReplaceAllString(err.Error(), "?token=…")
	if len(msg) > 240 {
		msg = msg[:240]
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.connectErr == nil {
		s.connectErr = map[string]int{}
	}
	s.connectErr[msg]++
}

func (s *stats) connectErrors() map[string]int {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make(map[string]int, len(s.connectErr))
	for k, v := range s.connectErr {
		out[k] = v
	}
	return out
}

var tokenInURL = regexp.MustCompile(`\?token=[^\s"]*`)
