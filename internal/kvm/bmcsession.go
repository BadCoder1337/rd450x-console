package kvm

import (
	"context"
	"sync"
)

// bmcSession manages the lazy BMC connection lifecycle. The video session is
// established on the first connect() (a viewer arrived) and released on
// release() (the last viewer left), so an idle server holds no session on the
// card's tiny session pool. Calls are idempotent and safe for concurrent use.
type bmcSession struct {
	parent context.Context
	spawn  func(ctx context.Context)

	mu     sync.Mutex
	cancel context.CancelFunc
	done   chan struct{}
}

// newBMCSession returns a bmcSession whose spawn starts the connect loop under
// a child of parent. spawn must block until its context is cancelled.
func newBMCSession(parent context.Context, spawn func(ctx context.Context)) *bmcSession {
	return &bmcSession{parent: parent, spawn: spawn}
}

func (s *bmcSession) connect() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cancel != nil || s.parent.Err() != nil {
		return
	}
	ctx, cancel := context.WithCancel(s.parent)
	done := make(chan struct{})
	s.cancel = cancel
	s.done = done
	go func() {
		defer close(done)
		s.spawn(ctx)
	}()
}

func (s *bmcSession) release() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cancel != nil {
		s.cancel()
		<-s.done
		s.cancel = nil
	}
}
