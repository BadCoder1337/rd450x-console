package kvm

import (
	"context"
	"sync"
	"testing"
	"time"
)

func TestBMCSessionLifecycle(t *testing.T) {
	var mu sync.Mutex
	var spawnCount, releaseCount int

	spawn := func(ctx context.Context) {
		mu.Lock()
		spawnCount++
		mu.Unlock()
		<-ctx.Done() // block until released
		mu.Lock()
		releaseCount++
		mu.Unlock()
	}

	s := newBMCSession(context.Background(), spawn)

	// connect is idempotent: a second call while connected must not respawn.
	s.connect()
	s.connect()
	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	if spawnCount != 1 {
		t.Fatalf("want 1 spawn, got %d", spawnCount)
	}
	mu.Unlock()

	// release cancels the session; a further release is a no-op.
	s.release()
	s.release()
	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	if releaseCount != 1 {
		t.Fatalf("want 1 release, got %d", releaseCount)
	}
	mu.Unlock()

	// a new connect after release spawns a fresh session.
	s.connect()
	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	if spawnCount != 2 {
		t.Fatalf("want 2 spawns after reconnect, got %d", spawnCount)
	}
	mu.Unlock()
	s.release()
}
