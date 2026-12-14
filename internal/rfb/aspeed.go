package rfb

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
)

// Private RD450X encoding, negotiated through SetEncodings. This version
// carries an ordered batch of ASPEED frames from a single BMC video session.
const encASPEED int32 = 0x52443458 // "RD4X"

const MaxASPEEDPayload = 8<<20 + 4

var ErrVideoHistory = errors.New("cannot join this ASPEED session after its initial frames have expired")

type ASPEEDBatch struct {
	W, H   int
	Reset  bool
	Frames [][]byte
}

// VideoSource can open a compressed viewer or fall back to its Raw Source.
// The returned close function releases the viewer in either mode.
type VideoSource interface {
	Source
	OpenVideo(preferASPEED bool) (next func(context.Context) (ASPEEDBatch, error), close func(), err error)
}

func writeASPEED(w *bufio.Writer, batch ASPEEDBatch) error {
	var hdr [24]byte
	binary.BigEndian.PutUint16(hdr[2:], 1) // one full-screen rectangle
	binary.BigEndian.PutUint16(hdr[8:], uint16(batch.W))
	binary.BigEndian.PutUint16(hdr[10:], uint16(batch.H))
	binary.BigEndian.PutUint32(hdr[12:], uint32(encASPEED))
	size := 0
	for _, frame := range batch.Frames {
		size += 4 + len(frame)
	}
	binary.BigEndian.PutUint32(hdr[16:], uint32(size))
	if batch.Reset {
		binary.BigEndian.PutUint32(hdr[20:], 1)
	}
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	for _, frame := range batch.Frames {
		if err := writeU32(w, uint32(len(frame))); err != nil {
			return err
		}
		if _, err := w.Write(frame); err != nil {
			return err
		}
	}
	return w.Flush()
}
