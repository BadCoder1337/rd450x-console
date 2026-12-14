package kvm

import (
	"context"
	"testing"
	"time"
)

func TestSleepCtxCancelled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if sleepCtx(ctx, time.Minute) {
		t.Fatal("cancelled ctx must return false immediately")
	}
}

func TestSleepCtxWaits(t *testing.T) {
	start := time.Now()
	if !sleepCtx(context.Background(), 20*time.Millisecond) {
		t.Fatal("live ctx must return true")
	}
	if time.Since(start) < 20*time.Millisecond {
		t.Fatal("did not wait the full duration")
	}
}
