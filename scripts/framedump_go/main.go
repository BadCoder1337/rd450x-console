// Command framedump_go captures raw ASPEED video frames from a BMC and, for each,
// records the Go reference decoder's RGBA output checksum. The raw frames and the
// checksums are a differential-test corpus for the browser JS decoder
// (internal/webui/assets/js/aspeed.js).
//
// Usage (with a tunnel to the BMC, or direct):
//
//	rd450x-console framedump --host 127.0.0.1 --port 17582 --frames 40 --out /tmp/corpus
package main

import (
	"context"
	"crypto/sha256"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	"rd450x-console/internal/config"
	"rd450x-console/internal/kvm"
	"rd450x-console/internal/kvm/codec"
)

func main() {
	host := flag.String("host", "", "BMC host (default: IPMI_HOST)")
	user := flag.String("user", "", "BMC user (default: IPMI_USER)")
	port := flag.Int("port", 7582, "KVM video port")
	frames := flag.Int("frames", 40, "how many frames to capture")
	out := flag.String("out", "", "output directory for frame_NNN.bin")
	flag.Parse()

	if *out == "" {
		log.Fatal("-out is required")
	}
	if err := os.MkdirAll(*out, 0755); err != nil {
		log.Fatal(err)
	}

	config.LoadDotEnv(".env")
	creds := config.Load(*host, *user)
	if creds.Host == "" || creds.User == "" || creds.Password == "" {
		log.Fatal("IPMI credentials not configured (IPMI_USER/IPMI_PASSWORD/IPMI_HOST or .env)")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// The BMC's video-session pool is tiny; a stale session from an earlier
	// process can make the handshake time out. Retry a few times.
	var c *kvm.Client
	for attempt := 1; ; attempt++ {
		cc, err := kvm.Connect(ctx, kvm.Options{Host: creds.Host, Port: *port, TLS: true, User: creds.User}, creds.Password)
		if err == nil {
			c = cc
			break
		}
		if attempt >= 6 {
			log.Fatalf("connect: %v", err)
		}
		log.Printf("connect attempt %d: %v (retrying)", attempt, err)
		select {
		case <-ctx.Done():
			log.Fatal("cancelled")
		case <-time.After(5 * time.Second):
		}
	}

	decoder := codec.New()
	n := 0
	shaFile, err := os.Create(filepath.Join(*out, "go.sha256"))
	if err != nil {
		log.Fatal(err)
	}
	defer shaFile.Close()

	c.SetRawFrames(func(frame []byte) {
		if n >= *frames {
			cancel()
			return
		}
		name := fmt.Sprintf("frame_%03d.bin", n)
		path := filepath.Join(*out, name)
		if err := os.WriteFile(path, frame, 0644); err != nil {
			log.Fatalf("write %s: %v", name, err)
		}
		f, err := decoder.DecodeRGBA(frame)
		if err != nil {
			log.Printf("frame %d: decode failed: %v", n, err)
		} else {
			fmt.Fprintf(shaFile, "%s %x\n", name, sha256.Sum256(f.Pix))
		}
		log.Printf("captured %s (%d bytes)", name, len(frame))
		n++
	})

	if err := c.Run(ctx); err != nil && ctx.Err() == nil {
		log.Fatalf("run: %v", err)
	}
	log.Printf("captured %d frames to %s", n, *out)
}
