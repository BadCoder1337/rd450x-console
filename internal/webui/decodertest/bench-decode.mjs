// bench-decode.mjs — decode-throughput comparison of the browser JS ASPEED
// decoder and the WASM (Go→wasm) decoder on the same frame corpus. Pairs with
// scripts/bench_decode_go for the native Go baseline.
//
// Usage: node internal/webui/decodertest/bench-decode.mjs <corpus-dir> [duration-ms]
import { readFile, readdir } from "node:fs/promises";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import process from "node:process";
import { ASPEEDDecoder } from "../assets/js/aspeed.js";

const dir = process.argv[2];
const duration = Number(process.argv[3] || 3000);

const files = (await readdir(dir)).filter(f => f.endsWith(".bin")).sort();
const frames = [];
for (const f of files) frames.push(new Uint8Array(await readFile(`${dir}/${f}`)));

function report(name, total, ms) {
    console.log(`${name}  ${String(total).padStart(7)} frames  ${(total * 1000 / ms).toFixed(1).padStart(8)} fps  ${(ms / total).toFixed(3).padStart(7)} ms/frame`);
}

// --- JS decoder ------------------------------------------------------------
{
    let d = new ASPEEDDecoder();
    for (const f of frames) d.decodeRGBA(f);
    const deadline = performance.now() + duration;
    let total = 0;
    while (performance.now() < deadline) {
        d = new ASPEEDDecoder();
        for (const f of frames) { d.decodeRGBA(f); total++; }
    }
    report("js  ", total, performance.now() - (deadline - duration));
}

// --- WASM decoder ----------------------------------------------------------
{
    // wasm_exec.js (Go) expects a few Node globals when run under Node ESM.
    globalThis.require = createRequire(import.meta.url);
    globalThis.process = process;
    globalThis.postMessage = () => {};
    await import("../assets/wasm/wasm_exec.js");

    const go = new globalThis.Go();
    const wasmBytes = await readFile(fileURLToPath(new URL("../assets/wasm/decoder.wasm", import.meta.url)));
    const { instance } = await WebAssembly.instantiate(wasmBytes, go.importObject);
    go.run(instance); // runs main(), which registers rd450xDecodeASPEED then blocks

    for (let i = 0; i < 1000 && typeof globalThis.rd450xDecodeASPEED !== "function"; i++) {
        await new Promise(r => setTimeout(r, 5));
    }
    if (typeof globalThis.rd450xDecodeASPEED !== "function") {
        throw new Error("WASM decoder did not initialize");
    }
    const wasmDecode = globalThis.rd450xDecodeASPEED;

    const batchFor = frame => {
        const b = new Uint8Array(4 + frame.length);
        new DataView(b.buffer).setUint32(0, frame.length); // big-endian
        b.set(frame, 4);
        return b;
    };

    let reset = true;
    for (const f of frames) { wasmDecode(batchFor(f), reset); reset = false; }

    const deadline = performance.now() + duration;
    let total = 0;
    while (performance.now() < deadline) {
        reset = true;
        for (const f of frames) { wasmDecode(batchFor(f), reset); reset = false; total++; }
    }
    report("wasm", total, performance.now() - (deadline - duration));
}
