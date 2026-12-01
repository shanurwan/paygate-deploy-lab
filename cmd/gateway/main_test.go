package main

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/shanurwan/paygate-deploy-lab/internal/protocol"
	"github.com/shanurwan/paygate-deploy-lab/internal/store"
)

// fakeAcquirer charges on every POST (not idempotent, like the real host) and
// answers status inquiries.
type fakeAcquirer struct {
	mu      sync.Mutex
	charges map[string]int
	calls   atomic.Int32
	delay   time.Duration
}

func newFakeAcquirer(delay time.Duration) (*fakeAcquirer, *httptest.Server) {
	f := &fakeAcquirer{charges: map[string]int{}, delay: delay}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /authorize", func(w http.ResponseWriter, r *http.Request) {
		var req struct{ Ref string }
		_ = json.NewDecoder(r.Body).Decode(&req)
		f.calls.Add(1)
		f.mu.Lock()
		f.charges[req.Ref]++
		f.mu.Unlock()
		time.Sleep(f.delay)
		_ = json.NewEncoder(w).Encode(map[string]string{"status": "approved", "auth_code": "A1"})
	})
	mux.HandleFunc("GET /authorize/{ref}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		n := f.charges[r.PathValue("ref")]
		f.mu.Unlock()
		if n == 0 {
			http.NotFound(w, r)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"status": "approved", "auth_code": "A1"})
	})
	return f, httptest.NewServer(mux)
}

func newTestGateway(acq string, st store.Store) *gateway {
	g := &gateway{
		cfg: config{AcquirerURL: acq, StaleAfter: 50 * time.Millisecond, Secret: []byte("s"),
			DrainDelay: 10 * time.Millisecond, DrainTimeout: 2 * time.Second},
		log:      slog.New(slog.NewTextHandler(io.Discard, nil)),
		store:    st,
		http:     &http.Client{Timeout: 5 * time.Second},
		sessions: map[*session]struct{}{},
	}
	g.ready.Store(true)
	return g
}

func TestSameKeyChargedOnce(t *testing.T) {
	acq, srv := newFakeAcquirer(0)
	defer srv.Close()
	g := newTestGateway(srv.URL, store.NewMemory())
	m := protocol.Msg{Type: protocol.TypePayment, Key: "k1", Purchase: "p1", Amount: 500}

	first := g.pay(m)
	second := g.pay(m) // resent after a reconnect, possibly to another replica
	if first.Status != protocol.StatusApproved || second.Status != protocol.StatusApproved {
		t.Fatalf("want approved twice, got %q then %q", first.Status, second.Status)
	}
	if n := acq.charges["k1"]; n != 1 {
		t.Fatalf("key charged %d times, want 1", n)
	}
}

func TestConcurrentResendChargedOnce(t *testing.T) {
	acq, srv := newFakeAcquirer(100 * time.Millisecond)
	defer srv.Close()
	g := newTestGateway(srv.URL, store.NewMemory())
	g.cfg.StaleAfter = time.Minute
	m := protocol.Msg{Type: protocol.TypePayment, Key: "k2", Purchase: "p2", Amount: 500}

	var wg sync.WaitGroup
	for range 10 {
		wg.Add(1)
		go func() { defer wg.Done(); g.pay(m) }()
	}
	wg.Wait()
	if n := acq.charges["k2"]; n != 1 {
		t.Fatalf("10 concurrent resends charged %d times, want 1", n)
	}
}

// A pod died after recording the key but before the acquirer saw it: the
// record is pending and unknown to the acquirer. Once stale, a resend
// authorises it exactly once.
func TestStalePendingIsAuthorisedOnce(t *testing.T) {
	acq, srv := newFakeAcquirer(0)
	defer srv.Close()
	st := store.NewMemory()
	_, _, _ = st.Begin(context.Background(), store.Record{Key: "k3", Purchase: "p3", Status: protocol.StatusPending,
		Created: time.Now().Add(-time.Second)})
	g := newTestGateway(srv.URL, st)

	res := g.pay(protocol.Msg{Type: protocol.TypePayment, Key: "k3", Purchase: "p3"})
	if res.Status != protocol.StatusApproved {
		t.Fatalf("status %q", res.Status)
	}
	res = g.pay(protocol.Msg{Type: protocol.TypePayment, Key: "k3", Purchase: "p3"})
	if n := acq.charges["k3"]; n != 1 || res.Status != protocol.StatusApproved {
		t.Fatalf("charged %d times (status %q), want 1", n, res.Status)
	}
}

// A pod died after the acquirer charged but before the result was stored:
// the inquiry recovers the outcome without a second charge.
func TestPendingRecoveredByInquiry(t *testing.T) {
	acq, srv := newFakeAcquirer(0)
	defer srv.Close()
	acq.charges["k4"] = 1
	st := store.NewMemory()
	_, _, _ = st.Begin(context.Background(), store.Record{Key: "k4", Status: protocol.StatusPending, Created: time.Now()})
	g := newTestGateway(srv.URL, st)

	res := g.query("k4")
	if res.Status != protocol.StatusApproved {
		t.Fatalf("status %q", res.Status)
	}
	if acq.calls.Load() != 0 || acq.charges["k4"] != 1 {
		t.Fatalf("inquiry must not authorise again: %d calls", acq.calls.Load())
	}
}

func TestUnknownKey(t *testing.T) {
	_, srv := newFakeAcquirer(0)
	defer srv.Close()
	g := newTestGateway(srv.URL, store.NewMemory())
	if res := g.query("nope"); res.Status != protocol.StatusUnknown {
		t.Fatalf("status %q", res.Status)
	}
}

// While draining, a new payment is refused before anything is charged, and an
// in-flight payment still completes before the session is closed.
func TestDrainFinishesInflightAndRefusesNew(t *testing.T) {
	acq, asrv := newFakeAcquirer(300 * time.Millisecond)
	defer asrv.Close()
	g := newTestGateway(asrv.URL, store.NewMemory())
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/ws", g.ws)
	gsrv := httptest.NewServer(mux)
	defer gsrv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	url := "ws" + strings.TrimPrefix(gsrv.URL, "http") + "/v1/ws?token=" + g.sign("T1", time.Now().Add(time.Minute).Unix())
	c, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer c.CloseNow()

	_ = wsjson.Write(ctx, c, protocol.Msg{Type: protocol.TypePayment, Key: "inflight", Purchase: "p", Amount: 1})
	var m protocol.Msg
	_ = wsjson.Read(ctx, c, &m) // accepted
	if m.Type != protocol.TypeAccepted {
		t.Fatalf("got %+v", m)
	}

	done := make(chan struct{})
	go func() { g.drain(&http.Server{}); close(done) }()
	time.Sleep(50 * time.Millisecond) // past DrainDelay: now draining

	_ = wsjson.Write(ctx, c, protocol.Msg{Type: protocol.TypePayment, Key: "new", Purchase: "p2", Amount: 1})
	var got []protocol.Msg
	for {
		var m protocol.Msg
		if err := wsjson.Read(ctx, c, &m); err != nil {
			if websocket.CloseStatus(err) != websocket.StatusServiceRestart {
				t.Fatalf("closed with %v, want 1012 service restart", err)
			}
			break
		}
		got = append(got, m)
	}
	<-done

	var sawResult, sawRetry bool
	for _, m := range got {
		if m.Type == protocol.TypeResult && m.Key == "inflight" && m.Status == protocol.StatusApproved {
			sawResult = true
		}
		if m.Type == protocol.TypeRetry && m.Key == "new" {
			sawRetry = true
		}
	}
	if !sawResult || !sawRetry {
		t.Fatalf("want in-flight result and retry for the new payment, got %+v", got)
	}
	if acq.charges["new"] != 0 {
		t.Fatal("a payment refused during drain was charged")
	}
}
