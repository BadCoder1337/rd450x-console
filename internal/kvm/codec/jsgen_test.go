package codec

import (
	"bytes"
	"fmt"
	"os"
	"testing"
)

// TestJSTablesCurrent is a golden-file check: it regenerates the browser
// decoder's tables from this package and fails if the committed
// internal/webui/assets/js/aspeed-tables.js drifted. On mismatch it rewrites
// the file so the fix is a `git add` away.
func TestJSTablesCurrent(t *testing.T) {
	var buf bytes.Buffer
	w := func(format string, a ...any) { fmt.Fprintf(&buf, format, a...) }

	w("// Auto-generated from internal/kvm/codec/tables.go — do not edit by hand.\n")
	w("// Regenerate: go test -run TestJSTablesCurrent ./internal/kvm/codec\n\n")

	emitU8 := func(name string, v []byte) {
		w("export const %s = new Uint8Array([", name)
		for i, x := range v {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
		w("\n]);\n\n")
	}
	emitI8 := func(name string, v []int8) {
		w("export const %s = new Int8Array([", name)
		for i, x := range v {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
		w("\n]);\n\n")
	}
	emitI16 := func(name string, v []int16) {
		w("export const %s = new Int16Array([", name)
		for i, x := range v {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
		w("\n]);\n\n")
	}
	emitI32 := func(name string, v []int) {
		w("export const %s = new Int32Array([", name)
		for i, x := range v {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
		w("\n]);\n\n")
	}

	emitU8("zigzag", zigzag[:])
	emitU8("dezigzag", dezigzag[:])
	emitI8("stdDCLuminanceNrcodes", stdDCLuminanceNrcodes[:])
	emitI16("stdDCLuminanceValues", stdDCLuminanceValues[:])
	emitI8("stdDCChrominanceNrcodes", stdDCChrominanceNrcodes[:])
	emitI16("stdDCChrominanceValues", stdDCChrominanceValues[:])
	emitI8("stdACLuminanceNrcodes", stdACLuminanceNrcodes[:])
	emitI16("stdACLuminanceValues", stdACLuminanceValues[:])
	emitI8("stdACChrominanceNrcodes", stdACChrominanceNrcodes[:])
	emitI16("stdACChrominanceValues", stdACChrominanceValues[:])
	emitI32("dcLuminanceHuffmancode", dcLuminanceHuffmancode)
	emitI32("dcChrominanceHuffmancode", dcChrominanceHuffmancode)
	emitI32("acLuminanceHuffmancode", acLuminanceHuffmancode)
	emitI32("acChrominanceHuffmancode", acChrominanceHuffmancode)

	w("export const tblY = new Int8Array([")
	for sel := 0; sel < 8; sel++ {
		for i, x := range tblY[sel] {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
	}
	w("\n]);\n\n")
	w("export const tblUV = new Int8Array([")
	for sel := 0; sel < 8; sel++ {
		for i, x := range tblUV[sel] {
			if i%16 == 0 {
				w("\n  ")
			}
			w("%d,", x)
		}
	}
	w("\n]);\n\n")

	w("export const decodeKeys = new Uint8Array([")
	for i, b := range decodeKeys {
		if i%16 == 0 {
			w("\n  ")
		}
		w("%d,", b)
	}
	w("\n]);\n\n")

	w("export const aanScaleFactor = new Float64Array([")
	for i, x := range aanScaleFactor {
		if i%8 == 0 {
			w("\n  ")
		}
		w("%s,", fmt.Sprintf("%.8g", x))
	}
	w("\n]);\n")

	const path = "../../webui/assets/js/aspeed-tables.js"
	onDisk, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	if !bytes.Equal(buf.Bytes(), onDisk) {
		if err := os.WriteFile(path, buf.Bytes(), 0644); err != nil {
			t.Fatalf("rewrite %s: %v", path, err)
		}
		t.Fatal("aspeed-tables.js was stale; regenerated — review and commit it")
	}
}
