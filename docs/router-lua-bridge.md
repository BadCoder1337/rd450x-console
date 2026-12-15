# Router-version bridge (Lua)

Replace the Go `kvm` binary on the router with a pure-Lua daemon that bridges the
BMC's IVTP/ASPEED stream to the browser (noVNC) over WebSocket, with video decoded
in the browser (already JS). This is a router-only subproject: the desktop Go
binary (`sol` + `kvm` with server transcode, SOL, virtual media) stays as-is.

## Dropped vs. kept

- **Dropped**: server-side transcode (`--video=server`, Raw RFB + `codec`), SOL,
  virtual media (`internal/kvm/vmedia`, `/control` plane).
- **Kept**: KVM video (browser decoding), keyboard/mouse (HID), power control
  (IPMI RMCP+ over UDP 623).

## Verified on the router (RouteRich 25.12.6, apk, `aarch64_cortex-a53`)

- `lua` 5.1.5, `luasocket` 3.1.0, `luci.jsonc`, `nixio` (socket/poll, **no** tls).
- `luasec` 1.3.2 installed (`apk add luasec`, zero extra deps — uses the
  already-present OpenSSL 3.x).
- **TLS 1.0 to BMC:7582 works**: `protocol="tlsv1"`, `ciphers="DEFAULT:@SECLEVEL=0"`,
  `verify="none"`. Non-blocking handshake + first IVTP header
  (`type=23 SESSION_ACCEPTED, size=49`) confirmed. Cipher: `ECDHE-RSA-AES256-SHA`.

The BMC only speaks TLS 1.0; OpenSSL 3.x disables it at the default security
level, hence the mandatory `@SECLEVEL=0`.

## Architecture

```
luci-app-rd450x (existing)      → profile config, launch ticket, ACL   (uhttpd, Lua)
rd450x-bridge (new, Lua 5.1)    → nixio/luasocket + luasec:
    ├─ TLS → BMC:7582             IVTP: web-login → validate → resume → frames → HID
    ├─ WebSocket "binary"         RFC6455 + RFB 3.8 (Raw/ASPEED) → noVNC
    ├─ HTTP(S) :6080              static noVNC + JS assets; reuses uhttpd's cert
    └─ RMCP+ (UDP 623)            power on/off/reset/status
```

The bridge mirrors the current Go binary's webui+rfb+kvm roles, minus transcode /
SOL / vmedia. noVNC and the JS decoder are served as static files (slimmed).

## Module layout (`router/rd450x-bridge/lua/rd450x/`)

| Module | Ports | Contents |
|---|---|---|
| `ivtp.lua` | `internal/kvm/ivtp.go`, `session.go` | header, opcodes, `buildValidatePacket` |
| `hid.lua` | `internal/kvm/usbhid.go`, `hid.go` | keysym→USB tables, keyboard/mouse reports, HID sink |
| `rfb.lua` | `internal/rfb/*` | RFB 3.8 handshake + framebuffer + ASPEED batch |
| `ws.lua` | (new) | RFC6455 WebSocket framing, `binary` subprotocol |
| `bmc.lua` | `transport.go`, `session.go`, `client.go` | web login, TLS dial, handshake, read loop, keepalive |
| `bridge.lua` | `video.go`, `bmcsession.go` | share one BMC stream, history + batching, lifecycle |
| `power.lua` | `internal/power`, `go-ipmi` | RMCP+ power control |
| `auth.lua` | (new) | HMAC-SHA1 signed launch tickets + session cookies |
| `config.lua` | `internal/config` | uci/.env credential loading |
| `init.lua` | `command.go` | entry + arg parsing |

## Console authentication

The bridge binds `0.0.0.0:$web_port`, so access must be authenticated or the KVM
stream (video + HID + power) is open to anyone on the LAN. Auth is HMAC-SHA1
signed, keyed by a per-router secret at `/etc/rd450x/auth.secret` (generated on
first boot with 0600 perms; shared with the LuCI launcher):

1. LuCI mints a **one-time launch ticket** `nonce.expiry.mac` (MAC over
   `nonce.expiry.port`, 30 s TTL) and redirects to `vnc.html?auth=…`.
2. The bridge redeems it once (`usedTickets`, replay → 403) and drops an
   **HttpOnly/Secure/SameSite=Strict session cookie** `rd450x_session`.
3. The `/websockify` and `/control` WebSocket upgrades check that cookie; static
   assets stay open. Page reloads work off the cookie; a fresh launch is needed
   only once the browser session ends.

Pass `--no-auth` to serve the console open — test-pattern runs only; the init.d
service always authenticates.

## Phases

1. Foundational framing (`ivtp`, `hid`, `rfb`, `ws`) + deterministic tests.
2. BMC transport (`bmc`): web login, dial, handshake, frame loop.
3. Bridge: event loop, stream sharing, RFB+WS server, static serve.
4. Power control (`power`): RMCP+.
5. Slim noVNC (strip docs/tests/vendor, minify `core/`) → ~1 MB.
6. Packaging (`openwrt/rd450x-bridge`), init.d, and `openwrt.yml` CI (SDK build).

## Concurrency model

Single-threaded `socket.select()` event loop over all fds (BMC TLS socket, N
browser WS sockets, listening socket). Each connection is non-blocking with a
read buffer + write buffer; TLS `wantread`/`wantwrite` map onto select. One BMC
connection is shared by all viewers with a bounded frame history so a new viewer
can replay from frame zero.
