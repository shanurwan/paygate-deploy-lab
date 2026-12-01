// acquirer simulates an acquirer host behind the gateway.
//
// It is deliberately NOT idempotent: every POST /authorize is a new charge,
// committed the moment the request arrives (as on a real host, the charge
// exists even if the caller disconnects before the response). It also offers
// a transaction-status inquiry by the gateway's reference, and a ledger that
// counts purchases charged more than once.
package main

import (
	"encoding/json"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"
)

type charge struct {
	Ref      string `json:"ref"`
	Purchase string `json:"purchase"`
	Amount   int64  `json:"amount"`
	AuthCode string `json:"auth_code"`
	Status   string `json:"status"`
}

type ledger struct {
	mu         sync.Mutex
	byRef      map[string]charge
	byPurchase map[string]int
	seq        int
}

func newLedger() *ledger {
	return &ledger{byRef: map[string]charge{}, byPurchase: map[string]int{}}
}

func envDur(k string, d time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(k)); err == nil {
		return v
	}
	return d
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	minLat := envDur("AUTH_LATENCY_MIN", 800*time.Millisecond)
	maxLat := envDur("AUTH_LATENCY_MAX", 2500*time.Millisecond)
	l := newLedger()

	mux := http.NewServeMux()
	mux.HandleFunc("POST /authorize", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Ref      string `json:"ref"`
			Purchase string `json:"purchase"`
			Amount   int64  `json:"amount"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Ref == "" {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		l.mu.Lock()
		l.seq++
		c := charge{Ref: req.Ref, Purchase: req.Purchase, Amount: req.Amount,
			AuthCode: fmt.Sprintf("A%06d", l.seq), Status: "approved"}
		if req.Amount%97 == 0 { // a small, deterministic share of declines
			c.Status, c.AuthCode = "declined", ""
		}
		if _, dup := l.byRef[req.Ref]; dup {
			log.Warn("same gateway reference authorised twice", "ref", req.Ref)
		}
		l.byRef[req.Ref] = c
		if c.Status == "approved" {
			l.byPurchase[req.Purchase]++
		}
		l.mu.Unlock()

		time.Sleep(minLat + time.Duration(rand.Int64N(int64(maxLat-minLat)+1)))
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(c)
	})
	mux.HandleFunc("GET /authorize/{ref}", func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		c, ok := l.byRef[r.PathValue("ref")]
		l.mu.Unlock()
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(c)
	})
	mux.HandleFunc("GET /ledger", func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		defer l.mu.Unlock()
		out := map[string]int{"charges": 0, "purchases_charged": len(l.byPurchase), "purchases_charged_twice_or_more": 0, "extra_charges": 0}
		for _, n := range l.byPurchase {
			out["charges"] += n
			if n > 1 {
				out["purchases_charged_twice_or_more"]++
				out["extra_charges"] += n - 1
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(out)
	})
	// GET /ledger/purchase/{id} returns how many times a purchase was charged.
	mux.HandleFunc("GET /ledger/purchase/{id}", func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		n := l.byPurchase[r.PathValue("id")]
		l.mu.Unlock()
		_, _ = w.Write([]byte(strconv.Itoa(n)))
	})
	mux.HandleFunc("POST /ledger/reset", func(w http.ResponseWriter, r *http.Request) {
		l.mu.Lock()
		l.byRef, l.byPurchase, l.seq = map[string]charge{}, map[string]int{}, 0
		l.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })

	addr := ":" + envOr("PORT", "8081")
	log.Info("acquirer listening", "addr", addr, "latency_min", minLat, "latency_max", maxLat)
	if err := http.ListenAndServe(addr, mux); err != nil {
		log.Error("server", "err", err)
		os.Exit(1)
	}
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}
