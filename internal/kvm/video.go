package kvm

import (
	"bytes"
	"context"
	"errors"
	"log"
	"sync"

	"rd450x-console/internal/kvm/codec"
	"rd450x-console/internal/rfb"
)

const (
	videoHistoryFrames = 128
	videoHistoryBytes  = 12 << 20
	videoBatchFrames   = 8
)

type compressedFrame struct {
	w, h int
	data []byte
}

// videoBridge shares one BMC stream between viewers. ASPEED is stateful; the
// bounded history lets a viewer start only if it can replay from frame zero.
type videoBridge struct {
	*rfb.FrameSource
	local bool

	mu         sync.Mutex
	changed    chan struct{}
	stop       context.CancelFunc
	epoch      uint64
	native     *codec.Decoder
	rawCount   int
	localCount int
	history    [videoHistoryFrames]compressedFrame
	first      uint64
	end        uint64
	bytes      int
}

func newVideoBridge(w, h int, local bool) *videoBridge {
	return &videoBridge{
		FrameSource: rfb.NewFrameSource(w, h),
		local:       local,
		changed:     make(chan struct{}),
	}
}

func (v *videoBridge) notify() {
	close(v.changed)
	v.changed = make(chan struct{})
}

func (v *videoBridge) begin(stop context.CancelFunc) {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.stop = stop
	v.epoch++
	if v.rawCount > 0 {
		v.native = codec.New()
	}
	v.notify()
}

func (v *videoBridge) finish() {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.stop = nil
	v.native = nil
	clear(v.history[:])
	v.first, v.end, v.bytes = 0, 0, 0
	v.notify()
}

func (v *videoBridge) restart() {
	v.stop()
	v.stop = nil
}

func (v *videoBridge) OpenVideo(preferASPEED bool) (func(context.Context) (rfb.ASPEEDBatch, error), func(), error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.first != 0 && v.stop != nil && v.native == nil {
		if v.localCount > 0 {
			// Reopening the connection would log out the BMC web session and
			// can interrupt another viewer's virtual media.
			return nil, nil, rfb.ErrVideoHistory
		}
		// No viewer uses this stream; the reload grace period kept it alive.
		v.restart()
	}
	if v.local && preferASPEED && (v.first == 0 || v.stop == nil) {
		v.localCount++
		if v.rawCount == 0 {
			v.native = nil
		}
		log.Print("kvm: viewer selected ASPEED (browser decoding)")
		var epoch, cursor uint64
		return func(ctx context.Context) (rfb.ASPEEDBatch, error) {
				return v.nextBatch(ctx, &epoch, &cursor)
			}, func() {
				v.mu.Lock()
				defer v.mu.Unlock()
				v.localCount--
			}, nil
	}

	v.rawCount++
	if v.stop != nil && v.native == nil {
		v.enableNative()
	}
	log.Print("kvm: viewer selected Raw (server decoding)")
	return nil, func() {
		v.mu.Lock()
		defer v.mu.Unlock()
		v.rawCount--
		if v.rawCount == 0 && v.localCount > 0 {
			v.native = nil
		}
	}, nil
}

// enableNative catches up to the live stream without reopening the BMC
// connection when the replay history still contains frame zero.
func (v *videoBridge) enableNative() {
	v.native = codec.New()
	for i := uint64(0); i < v.end; i++ {
		frame := v.history[i%videoHistoryFrames].data
		if i+1 == v.end {
			_ = v.decode(frame)
		} else {
			_ = v.native.Apply(frame)
		}
	}
}

// publish retains the bytes before the IVTP reader reuses its buffer. The
// native decoder can be skipped entirely when all viewers selected ASPEED.
func (v *videoBridge) publish(w, h int, frame []byte) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.stop == nil {
		return nil
	}
	if v.local {
		for v.end-v.first >= videoHistoryFrames || v.bytes+len(frame) > videoHistoryBytes {
			index := v.first % videoHistoryFrames
			v.bytes -= len(v.history[index].data)
			v.history[index] = compressedFrame{}
			v.first++
		}
		v.history[v.end%videoHistoryFrames] = compressedFrame{w, h, bytes.Clone(frame)}
		v.end++
		v.bytes += len(frame)
		v.notify()
	}
	if v.native == nil {
		return nil
	}
	return v.decode(frame)
}

func (v *videoBridge) decode(frame []byte) error {
	f, err := v.native.Decode(frame)
	if err != nil {
		return err
	}
	v.Update(f.W, f.H, f.Pix)
	return nil
}

func (v *videoBridge) nextBatch(ctx context.Context, epoch, cursor *uint64) (rfb.ASPEEDBatch, error) {
	for {
		v.mu.Lock()
		if v.stop != nil {
			if *epoch != v.epoch {
				*epoch, *cursor = v.epoch, 0
			}
			if *cursor < v.first {
				v.mu.Unlock()
				return rfb.ASPEEDBatch{}, errors.New("ASPEED viewer fell behind the BMC stream")
			}
			if *cursor < v.end {
				first := v.history[*cursor%videoHistoryFrames]
				batch := rfb.ASPEEDBatch{W: first.w, H: first.h, Reset: *cursor == 0}
				size := 0
				for *cursor < v.end && len(batch.Frames) < videoBatchFrames {
					f := v.history[*cursor%videoHistoryFrames]
					if f.w != batch.W || f.h != batch.H || size+4+len(f.data) > rfb.MaxASPEEDPayload {
						break
					}
					batch.Frames = append(batch.Frames, f.data)
					size += 4 + len(f.data)
					*cursor += 1
				}
				v.mu.Unlock()
				return batch, nil
			}
		}
		changed := v.changed
		v.mu.Unlock()
		select {
		case <-ctx.Done():
			return rfb.ASPEEDBatch{}, ctx.Err()
		case <-changed:
		}
	}
}
