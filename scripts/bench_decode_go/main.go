// Command bench_decode_go measures the native Go ASPEED decoder's throughput on
// a captured frame corpus, for comparison with the browser JS and WASM decoders
// (internal/webui/decodertest/bench-decode.mjs).
//
// Usage: bench_decode_go -dir <corpus> -duration 3s
package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"rd450x-console/internal/kvm/codec"
)

func main() {
	dir := flag.String("dir", "", "corpus directory of frame_NNN.bin files")
	duration := flag.Duration("duration", 3*time.Second, "measurement duration")
	flag.Parse()
	if *dir == "" {
		fmt.Fprintln(os.Stderr, "-dir is required")
		os.Exit(2)
	}

	frames := load(*dir)
	d := codec.New()
	for _, f := range frames {
		if _, err := d.DecodeRGBA(f); err != nil {
			fmt.Fprintln(os.Stderr, "warmup decode failed:", err)
			os.Exit(1)
		}
	}

	total := 0
	start := time.Now()
	for time.Since(start) < *duration {
		d = codec.New()
		for _, f := range frames {
			if _, err := d.DecodeRGBA(f); err != nil {
				fmt.Fprintln(os.Stderr, "decode failed:", err)
				os.Exit(1)
			}
			total++
		}
	}
	elapsed := time.Since(start)
	fps := float64(total) / elapsed.Seconds()
	msPer := float64(elapsed.Microseconds()) / float64(total) / 1000.0
	fmt.Printf("go    %8d frames  %8.1f fps  %7.3f ms/frame\n", total, fps, msPer)
}

func load(dir string) [][]byte {
	entries, err := os.ReadDir(dir)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	var names []string
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".bin") {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	frames := make([][]byte, 0, len(names))
	for _, n := range names {
		b, err := os.ReadFile(filepath.Join(dir, n))
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		frames = append(frames, b)
	}
	if len(frames) == 0 {
		fmt.Fprintln(os.Stderr, "no frame_*.bin files in", dir)
		os.Exit(1)
	}
	return frames
}
