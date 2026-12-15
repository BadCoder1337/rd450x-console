# RD450X Console on OpenWrt

Build the static console binary for the router before packaging it. For
Routerich AX3000 v1 (`aarch64_cortex-a53`), run from the project root:

```sh
git submodule update --init
go generate ./internal/webui
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOARM64=v8.0 go build -trimpath \
  -ldflags '-s -w -X main.version=0.8.0-openwrt' \
  -o bin/rd450x-console.openwrt ./cmd/rd450x-console
```

In the SDK for the router firmware, install the LuCI feed and add both
directories under `openwrt/` to `package/` (symlinks are fine). Select
`luci-app-rd450x` as a module in `make menuconfig`, then build:

```sh
make package/rd450x-console/compile package/luci-app-rd450x/compile \
  RD450X_CONSOLE_BINARY=/absolute/path/to/rd450x-console.openwrt
```

Install both packages. Re-login to LuCI so the session picks up the new
`luci-app-rd450x` ACL. **Services → RD450X Console** configures the BMC
profiles; assign a distinct port to each. The console is always served over
HTTPS: it reuses the certificate and key configured under `uhttpd.main`, or
falls back to a self-signed certificate if none is set. A non-admin account
needs write access to the app's LuCI ACL group to launch the console and use
its controls.
