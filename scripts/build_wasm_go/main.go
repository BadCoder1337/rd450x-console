// Command build_wasm_go generates browser decoder assets from internal/webui.
package main

import (
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
)

func main() {
	const dir = "assets/wasm"
	if err := os.MkdirAll(dir, 0755); err != nil {
		log.Fatal(err)
	}

	dst := filepath.Join(dir, "decoder.wasm")
	build := exec.Command("go", "build", "-trimpath", "-ldflags=-s -w", "-o", dst, "../../cmd/aspeed-wasm")
	build.Env = append(os.Environ(), "GOOS=js", "GOARCH=wasm", "CGO_ENABLED=0")
	build.Stdout, build.Stderr = os.Stdout, os.Stderr
	if err := build.Run(); err != nil {
		log.Fatal(err)
	}

	runtimeJS, err := os.ReadFile(filepath.Join(runtime.GOROOT(), "lib", "wasm", "wasm_exec.js"))
	if err != nil {
		log.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "wasm_exec.js"), runtimeJS, 0644); err != nil {
		log.Fatal(err)
	}
}
