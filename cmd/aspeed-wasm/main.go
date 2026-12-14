//go:build js && wasm

package main

import (
	"encoding/binary"
	"errors"
	"syscall/js"

	"rd450x-console/internal/kvm/codec"
)

func main() {
	var decoder *codec.Decoder
	var buffer []byte
	decode := js.FuncOf(func(_ js.Value, args []js.Value) any {
		size := args[0].Length()
		if size < 4 || size > 8<<20+4 {
			return "invalid ASPEED batch size"
		}
		if cap(buffer) < size {
			buffer = make([]byte, size)
		}
		buffer = buffer[:size]
		js.CopyBytesToGo(buffer, args[0])

		if args[1].Bool() || decoder == nil {
			decoder = codec.New()
		}
		frame, err := decodeBatch(decoder, buffer)
		if err != nil {
			return err.Error()
		}
		pixels := js.Global().Get("Uint8Array").New(len(frame.Pix))
		js.CopyBytesToJS(pixels, frame.Pix)
		return map[string]any{"width": frame.W, "height": frame.H, "pixels": pixels}
	})
	js.Global().Set("rd450xDecodeASPEED", decode)
	js.Global().Call("postMessage", map[string]any{"type": "ready"})
	select {}
}

func decodeBatch(decoder *codec.Decoder, batch []byte) (*codec.Frame, error) {
	for len(batch) >= 4 {
		size := int(binary.BigEndian.Uint32(batch))
		batch = batch[4:]
		if size <= 0 || size > len(batch) {
			break
		}
		frame := batch[:size]
		batch = batch[size:]
		if len(batch) == 0 {
			return decoder.DecodeRGBA(frame)
		}
		if err := decoder.Apply(frame); err != nil {
			return nil, err
		}
	}
	return nil, errors.New("invalid ASPEED frame length")
}
