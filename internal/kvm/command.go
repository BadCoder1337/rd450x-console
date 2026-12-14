package kvm

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"strconv"
	"time"

	"rd450x-console/internal/config"
	"rd450x-console/internal/kvm/codec"
	"rd450x-console/internal/power"
	"rd450x-console/internal/rfb"
	"rd450x-console/internal/ubus"
	"rd450x-console/internal/webui"
)

// powerControl adapts *power.Controller to webui.ControlHandler, mapping the
// toolbar's string actions onto typed chassis-control commands.
type powerControl struct{ c *power.Controller }

func (p powerControl) Power(ctx context.Context, action string) error {
	return p.c.Do(ctx, power.Action(action))
}

func (p powerControl) PowerStatus(ctx context.Context) (bool, error) {
	return p.c.Status(ctx)
}

// RunCommand implements `rd450x-console kvm`.
//
// It starts a local web server hosting the embedded noVNC client and acts as the
// RFB (VNC) server behind it. When credentials are present it connects to the
// BMC, completes the IVTP handshake, serves ASPEED or Raw video, and forwards
// browser keyboard/mouse events back as USB HID reports.
// Without credentials it serves an animated test pattern so the
// noVNC↔RFB pipeline is still verifiable end-to-end.
func RunCommand(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("kvm", flag.ContinueOnError)
	host := fs.String("host", "", "BMC host (default: IPMI_HOST)")
	user := fs.String("user", "", "BMC user (default: IPMI_USER)")
	port := fs.Int("port", 7582, "KVM video port")
	useTLS := fs.Bool("tls", true, "wrap the video socket in TLS (kvmsecure)")
	listen := fs.String("listen", "127.0.0.1:6080", "local web server address")
	noBrowser := fs.Bool("no-browser", false, "do not open a browser automatically")
	persistent := fs.Bool("no-idle-shutdown", false, "keep the bridge alive when no browser is connected (server mode)")
	video := fs.String("video", "auto", "video decoding: auto, client (requires WASM), or server (Raw RFB)")
	tlsCert := fs.String("tls-cert", "", "TLS certificate file (serve HTTPS when set with -tls-key)")
	tlsKey := fs.String("tls-key", "", "TLS private key file")
	luciAuth := fs.Bool("luci-auth", false, "require a valid LuCI (ubus) session for every request")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *video != "auto" && *video != "client" && *video != "server" {
		return fmt.Errorf("--video must be auto, client, or server")
	}

	cfg := webui.Config{TLSCert: *tlsCert, TLSKey: *tlsKey}
	if *luciAuth {
		_, port, err := net.SplitHostPort(*listen)
		if err != nil {
			return err
		}
		number, err := strconv.ParseUint(port, 10, 16)
		if err != nil || number == 0 {
			return fmt.Errorf("--luci-auth requires a numeric --listen port within 1–65535")
		}
		port = strconv.FormatUint(number, 10)
		luci := ubus.New("")
		redeem := func(ctx context.Context, ticket string) string {
			return luci.Redeem(ctx, ticket, port)
		}
		cfg.Auth = webui.NewSession(redeem, luci.Valid, "__Host-rd450x-"+port, 30*time.Minute).Wrap
	}

	// A cancellable child context so a noVNC disconnect (or signal) tears down
	// both the web server and the BMC client — the latter's deferred Close()
	// releases the card's web session. Without this, closing the browser tab
	// would orphan the video/web session on the BMC.
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	creds := config.Load(*host, *user)

	var (
		src          rfb.Source
		sink         rfb.Sink
		control      webui.ControlHandler
		vmediaCtl    webui.VMediaController
		onConnect    func()
		onDisconnect func()
	)
	if !*persistent {
		onDisconnect = cancel
	}

	if creds.Host != "" && creds.User != "" && creds.Password != "" {
		// Power control rides standard IPMI chassis control over RMCP+ (UDP 623),
		// independent of the KVM video port.
		control = powerControl{power.New(creds.Host, config.PortOr(623), creds.User, creds.Password)}
		// Virtual media opens an AMI IUSB redirection per attach, backed by bytes
		// the browser streams on demand (File.slice / WebUSB). It reuses the KVM
		// client's web session for auth, so the live client is published to it once
		// connected (below).
		vmCtl := newVMediaControl(creds.Host)
		vmediaCtl = vmCtl
		cfg.BrowserDecode = *video != "server" && webui.BrowserDecoderBuilt()
		if *video == "client" && !cfg.BrowserDecode {
			return fmt.Errorf("--video=client requires WASM assets; run go generate ./internal/webui before building")
		}
		if *video == "auto" && !cfg.BrowserDecode {
			log.Print("kvm: WASM decoder not built; serving Raw RFB")
		}
		bridge := newVideoBridge(1024, 768, cfg.BrowserDecode)
		// The BMC connects asynchronously, so the real HID sink isn't available
		// until then. A late-binding sink discards input until it is published,
		// avoiding a data race on the pointer.
		late := newLateSink()
		src = bridge
		sink = late

		opts := Options{Host: creds.Host, Port: *port, TLS: *useTLS, User: creds.User}
		// Lazy connect: the BMC video session is established on the first
		// viewer and released when the last one leaves, so an idle server
		// holds no session on the card's tiny pool.
		bmc := newBMCSession(ctx, func(bmcCtx context.Context) {
			connectBMC(bmcCtx, opts, creds.Password, bridge, late, vmCtl)
		})
		defer bmc.release()
		onConnect = bmc.connect
		if *persistent {
			// Server mode: keep the web server up, drop only the BMC session.
			onDisconnect = bmc.release
		}
	} else {
		log.Printf("kvm: IPMI_USER/IPMI_PASSWORD not set — serving test pattern only")
		src = rfb.NewTestPattern(ctx, 1024, 768)
		sink = rfb.NopSink()
	}

	return webui.Serve(ctx, *listen, src, sink, !*noBrowser, onConnect, onDisconnect, control, vmediaCtl, cfg)
}

// connectBMC establishes the BMC session, wires video frames into the bridge and
// builds the HID sink, publishing it through late for the RFB server. It also
// publishes the live client to vmCtl so virtual media can reuse the web session.
//
// The BMC's video-session pool is tiny and an orphaned session (e.g. from a
// previous process that was killed without a graceful shutdown) can block new
// ones for a while, so both a failed connect and a dropped session are retried
// until ctx is cancelled rather than serving a dead frame source forever.
func connectBMC(ctx context.Context, opts Options, password string, bridge *videoBridge, late *lateSink, vmCtl *vmediaControl) {
	for {
		c, err := Connect(ctx, opts, password)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			log.Printf("kvm: BMC connect failed: %v (retrying in %s)", err, reconnectDelay)
			if !sleepCtx(ctx, reconnectDelay) {
				return
			}
			continue
		}
		log.Printf("kvm: connected to BMC %s:%d, streaming video fragments", opts.Host, opts.Port)
		vmCtl.setClient(c)

		sessionCtx, cancel := context.WithCancel(ctx)
		hid := NewSink(sessionCtx, c, 1024, 768)
		frames := 0
		bridge.begin(cancel)
		c.onFrame = func(frame []byte) {
			frames++
			w, h, err := codec.FrameSize(frame)
			if err != nil {
				if frames == 1 || frames%60 == 0 {
					log.Printf("kvm: frame %d: %v", frames, err)
				}
				return
			}
			hid.SetFrameSize(w, h)
			if err := bridge.publish(w, h, frame); err != nil && (frames == 1 || frames%60 == 0) {
				log.Printf("kvm: frame %d, decode failed: %v", frames, err)
			}
		}
		late.set(hid)

		err = c.Run(sessionCtx)
		restarting := sessionCtx.Err() != nil && ctx.Err() == nil
		cancel()
		bridge.finish()
		late.set(rfb.NopSink())
		vmCtl.setClient(nil)
		if restarting {
			log.Print("kvm: reopening BMC stream to synchronize video decoders")
			continue
		}
		if err != nil && ctx.Err() == nil {
			log.Printf("kvm: BMC session ended: %v", err)
		}
		if ctx.Err() != nil {
			return
		}
		log.Printf("kvm: BMC session lost — reconnecting in %s", reconnectDelay)
		if !sleepCtx(ctx, reconnectDelay) {
			return
		}
	}
}

// reconnectDelay is how long to wait before re-establishing a dropped or failed
// BMC video session.
const reconnectDelay = 5 * time.Second

// sleepCtx blocks for d or until ctx is cancelled; false means ctx was cancelled.
func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}
