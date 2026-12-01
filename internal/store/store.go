// Package store is the gateway's idempotency store: one record per payment
// key, shared by every gateway replica, so a payment resumed on another pod
// is never sent to the acquirer twice.
package store

import (
	"context"
	"errors"
	"sync"
	"time"
)

// Record is the state of one payment key.
type Record struct {
	Key      string
	Purchase string
	Amount   int64
	Status   string // pending, approved, declined
	AuthCode string
	Created  time.Time
}

var ErrNotFound = errors.New("not found")

// Store is implemented by DynamoDB (production) and Memory (tests).
type Store interface {
	// Begin creates a pending record. If the key already exists it returns
	// the existing record and created=false.
	Begin(ctx context.Context, r Record) (existing Record, created bool, err error)
	// Complete sets the final status of a key.
	Complete(ctx context.Context, key, status, authCode string) error
	Get(ctx context.Context, key string) (Record, error)
}

// Memory is an in-process Store for tests.
type Memory struct {
	mu sync.Mutex
	m  map[string]Record
}

func NewMemory() *Memory { return &Memory{m: map[string]Record{}} }

func (s *Memory) Begin(_ context.Context, r Record) (Record, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if old, ok := s.m[r.Key]; ok {
		return old, false, nil
	}
	s.m[r.Key] = r
	return r, true, nil
}

func (s *Memory) Complete(_ context.Context, key, status, auth string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.m[key]
	if !ok {
		return ErrNotFound
	}
	r.Status, r.AuthCode = status, auth
	s.m[key] = r
	return nil
}

func (s *Memory) Get(_ context.Context, key string) (Record, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.m[key]
	if !ok {
		return Record{}, ErrNotFound
	}
	return r, nil
}
