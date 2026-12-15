// aspeed-diff.mjs — differential: decode a captured frame corpus with the JS
// decoder and compare each RGBA SHA-256 against the Go reference (go.sha256
// produced by scripts/framedump_go). Run:
//   node internal/webui/decodertest/aspeed-diff.mjs <corpus-dir>
import { readFile, readdir } from "node:fs/promises";
import { createHash } from "node:crypto";
import { ASPEEDDecoder } from "../assets/js/aspeed.js";

const dir = process.argv[2];

const frames = (await readdir(dir)).filter(f => f.endsWith(".bin")).sort();
const go = new Map(
    (await readFile(`${dir}/go.sha256`, "utf8")).trim().split("\n").map(l => {
        const i = l.indexOf(" ");
        return [l.slice(0, i), l.slice(i + 1)];
    })
);

const decoder = new ASPEEDDecoder();
let mismatch = 0;
for (const f of frames) {
    const bytes = new Uint8Array(await readFile(`${dir}/${f}`));
    const { width, height, pixels } = decoder.decodeRGBA(bytes);
    const hash = createHash("sha256").update(pixels).digest("hex");
    const want = go.get(f);
    if (hash === want) {
        console.log(`OK   ${f}  ${width}x${height}  ${bytes.length}B  ${hash.slice(0, 16)}`);
    } else {
        mismatch++;
        console.log(`FAIL ${f}: js=${hash} go=${want}`);
    }
}
console.log(`\n${frames.length} frames, ${mismatch} mismatch(es)`);
process.exit(mismatch ? 1 : 0);
