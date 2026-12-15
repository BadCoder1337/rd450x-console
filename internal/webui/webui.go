// Package webui serves the embedded noVNC client and bridges its WebSocket to
// the in-process RFB server.
package webui

//go:generate go run ../../scripts/build_wasm_go

import (
	"context"
	"embed"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os/exec"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"rd450x-console/internal/rfb"
)

// shutdownGrace is how long the bridge waits after the last noVNC session ends
// before tearing itself down. It lets a page reload (a disconnect immediately
// followed by a reconnect) keep the bridge — and the BMC session — alive.
const shutdownGrace = 5 * time.Second

// novnc is a git submodule (novnc/noVNC, pinned to v1.7.0). Run
// `git submodule update --init` after cloning so these files exist at build
// time. Plain `embed novnc` (not `all:`) skips the submodule's .git pointer
// and .github/ — none of which are served at runtime.
//
//go:embed novnc
var novncFiles embed.FS

// assetFiles holds our own toolbar extension (power + virtual-media UI) injected
// into the otherwise-pristine noVNC page at serve time. Kept outside the novnc
// submodule so it stays untouched and updatable. The toolbar is split into ES
// modules under assets/js (entry: js/main.js); go:embed pulls the whole subtree.
//
//go:embed assets
var assetFiles embed.FS

//go:embed assets/video-import.html
var videoImport string

// BrowserDecoderBuilt reports whether the browser-side ASPEED decoder (a pure
// JS module) is embedded. It is committed under assets/js, so this is true for
// any normal build; the check guards against an accidental embed regression.
func BrowserDecoderBuilt() bool {
	_, err := fs.Stat(assetFiles, "assets/js/aspeed.js")
	return err == nil
}

// injectSnippet is spliced in just before </body> of noVNC's vnc.html. It pulls
// in our stylesheet and toolbar entry module without modifying the embedded
// submodule. The entry is loaded as a native ES module (which defers by default,
// so no `defer` attribute), letting it `import` the rest of the toolbar code.
const injectSnippet = `<link rel="stylesheet" href="rd450x/inject.css">` +
	`<script type="module" src="rd450x/js/main.js"></script>` + "\n</body>"

// Config carries optional HTTPS and authentication settings for the console.
type Config struct {
	Auth          func(http.Handler) http.Handler
	TLSCert       string
	TLSKey        string
	BrowserDecode bool
}

// Serve serves noVNC and its video and control WebSockets until ctx is cancelled.
// onConnect runs when the first viewer arrives. onDisconnect runs after the
// last viewer leaves and the reload grace period expires.
func Serve(ctx context.Context, listen string, src rfb.Source, sink rfb.Sink, openBrowser bool, onConnect func(), onDisconnect func(), control ControlHandler, vmedia VMediaController, cfg Config) error {
	useTLS := cfg.TLSCert != "" && cfg.TLSKey != ""
	if !useTLS && (cfg.Auth != nil || cfg.TLSCert != "" || cfg.TLSKey != "") {
		return fmt.Errorf("HTTPS requires both --tls-cert and --tls-key")
	}

	sub, err := fs.Sub(novncFiles, "novnc")
	if err != nil {
		return err
	}
	assets, err := fs.Sub(assetFiles, "assets")
	if err != nil {
		return err
	}

	// Track live noVNC sessions so a closed tab (no reconnect within the grace
	// period) tears the bridge down, while a page reload does not.
	var (
		connMu     sync.Mutex
		activeConn int
		graceTimer *time.Timer
	)

	mux := http.NewServeMux()
	mux.Handle("/", http.FileServer(http.FS(sub)))
	// Our toolbar extension assets, and the injected variant of vnc.html.
	mux.Handle("/rd450x/", http.StripPrefix("/rd450x/", http.FileServer(http.FS(assets))))
	mux.HandleFunc("/vnc.html", func(w http.ResponseWriter, r *http.Request) {
		serveInjectedVNC(w, r, sub, cfg.BrowserDecode)
	})
	// Out-of-band control plane (power / virtual media), separate from the RFB
	// video socket so a control action never stalls framebuffer updates.
	mux.HandleFunc("/control", func(w http.ResponseWriter, r *http.Request) {
		c, err := websocket.Accept(w, r, nil)
		if err != nil {
			log.Printf("webui: control ws accept: %v", err)
			return
		}
		defer c.CloseNow()
		// Virtual-media read responses carry up to the IUSB 128 KiB max transfer, well
		// over coder/websocket's 32 KiB default read limit — raise it or those frames fail.
		c.SetReadLimit(maxControlFrame)
		serveControl(r.Context(), c, control, vmedia)
	})
	mux.HandleFunc("/websockify", func(w http.ResponseWriter, r *http.Request) {
		c, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			Subprotocols: []string{"binary"},
		})
		if err != nil {
			log.Printf("webui: ws accept: %v", err)
			return
		}
		defer c.CloseNow()

		connCtx := r.Context()
		nc := websocket.NetConn(connCtx, c, websocket.MessageBinary)
		viewing := false
		onViewer := func() {
			connMu.Lock()
			defer connMu.Unlock()
			if activeConn == 0 && onConnect != nil {
				onConnect()
			}
			activeConn++
			viewing = true
			if graceTimer != nil {
				graceTimer.Stop()
				graceTimer = nil
			}
			log.Printf("webui: noVNC connected from %s", r.RemoteAddr)
		}
		if err := rfb.Serve(connCtx, nc, src, sink, onViewer); err != nil {
			log.Printf("webui: RFB session ended: %v", err)
			if errors.Is(err, rfb.ErrVideoHistory) {
				_ = c.Close(websocket.StatusTryAgainLater, err.Error())
			}
		}
		if !viewing {
			return
		}

		// Session ended. If nothing reconnects within the grace period (i.e. the
		// tab was closed, not reloaded), tear the bridge down so we don't leak
		// the BMC video/web session (the card's session pool is tiny).
		connMu.Lock()
		activeConn--
		if activeConn == 0 && onDisconnect != nil && ctx.Err() == nil {
			var timer *time.Timer
			timer = time.AfterFunc(shutdownGrace, func() {
				connMu.Lock()
				defer connMu.Unlock()
				if graceTimer == timer && ctx.Err() == nil {
					graceTimer = nil
					log.Printf("webui: noVNC idle for %s — releasing BMC session", shutdownGrace)
					onDisconnect()
				}
			})
			graceTimer = timer
		}
		connMu.Unlock()
	})

	var handler http.Handler = mux
	if cfg.Auth != nil {
		handler = cfg.Auth(mux)
	}
	srv := &http.Server{
		Addr:        listen,
		Handler:     handler,
		BaseContext: func(net.Listener) context.Context { return ctx },
	}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()

	// resize=off renders the framebuffer 1:1 (no scaling), matching JViewer's
	// pixel-perfect output. Scaling to fit (resize=scale) blurs with bilinear or,
	// with nearest-neighbour, unevenly thickens pixel-font strokes at the
	// fractional zoom factor — so we keep it off.
	scheme := "http"
	if useTLS {
		scheme = "https"
	}
	url := fmt.Sprintf("%s://%s/vnc.html?autoconnect=true&path=websockify&resize=off", scheme, listen)
	log.Printf("webui: open %s", url)
	if openBrowser {
		go openURL(url)
	}

	var serveErr error
	if useTLS {
		serveErr = srv.ListenAndServeTLS(cfg.TLSCert, cfg.TLSKey)
	} else {
		serveErr = srv.ListenAndServe()
	}
	if serveErr != nil && serveErr != http.ErrServerClosed {
		return serveErr
	}
	return nil
}

// serveInjectedVNC serves noVNC's vnc.html with our toolbar extension spliced in
// before </body>, leaving the embedded submodule untouched on disk.
func serveInjectedVNC(w http.ResponseWriter, r *http.Request, sub fs.FS, browserDecode bool) {
	b, err := fs.ReadFile(sub, "vnc.html")
	if err != nil {
		http.Error(w, "vnc.html not found", http.StatusInternalServerError)
		return
	}
	html := strings.Replace(string(b), "</body>", injectSnippet, 1)
	if browserDecode && r.URL.Query().Get("video") != "server" {
		html = strings.Replace(html, "<head>", "<head>\n"+videoImport, 1)
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = w.Write([]byte(html))
}

func openURL(url string) {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "windows":
		cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", url)
	case "darwin":
		cmd = exec.Command("open", url)
	default:
		cmd = exec.Command("xdg-open", url)
	}
	if err := cmd.Start(); err != nil {
		log.Printf("webui: could not open browser: %v", err)
	}
}
