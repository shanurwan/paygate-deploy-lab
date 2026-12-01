// Package protocol defines the terminal <-> gateway session messages.
//
// The flow is "cloud-to-cloud": a terminal (or POS) asks the gateway for a
// session token over HTTPS, opens one long-lived WebSocket, and sends payment
// requests over it. Each payment carries an idempotency key chosen by the
// terminal; resending the same key never charges twice.
package protocol

// Message types.
const (
	// terminal -> gateway
	TypePayment = "payment" // start (or resume) a payment
	TypeQuery   = "query"   // ask for the outcome of a payment by key

	// gateway -> terminal
	TypeAccepted = "accepted" // payment received and started
	TypeResult   = "result"   // final or pending outcome
	TypeRetry    = "retry"    // not started; resend on another connection
	TypeGoAway   = "goaway"   // this connection is draining; reconnect when idle
)

// Payment statuses carried in a result.
const (
	StatusApproved = "approved"
	StatusDeclined = "declined"
	StatusPending  = "pending" // outcome not known yet; query again
	StatusUnknown  = "unknown" // no record of this key
)

// Msg is the single envelope used in both directions.
type Msg struct {
	Type string `json:"type"`
	// Key is the terminal's idempotency key for one payment attempt.
	Key string `json:"key,omitempty"`
	// Purchase identifies the shopper's purchase. A legacy terminal that
	// re-presents a card after a lost connection creates a new Key for the
	// same Purchase; the acquirer ledger uses it to count duplicate charges.
	Purchase string `json:"purchase,omitempty"`
	Amount   int64  `json:"amount,omitempty"` // minor units
	Status   string `json:"status,omitempty"`
	AuthCode string `json:"auth_code,omitempty"`
	Reason   string `json:"reason,omitempty"`
}

// TokenRequest / TokenResponse are the HTTPS session bootstrap.
type TokenRequest struct {
	TerminalID string `json:"terminal_id"`
}

type TokenResponse struct {
	Token string `json:"token"`
	WSURL string `json:"ws_url"`
}
