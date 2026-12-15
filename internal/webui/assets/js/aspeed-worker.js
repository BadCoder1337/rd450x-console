// aspeed-worker.js — a module worker that decodes ASPEED video frames in pure
// JavaScript (see aspeed.js) and hands the resulting RGBA frames to noVNC's
// render queue as VideoFrames.
import { decodeBatch } from "./aspeed.js";

let decoder = null;

postMessage({ type: "ready" });

self.onmessage = ({ data: { id, batch, reset, width, height } }) => {
    try {
        const result = decodeBatch(decoder, new Uint8Array(batch), reset);
        decoder = result.decoder;
        if (result.width !== width || result.height !== height) {
            throw new Error("ASPEED frame size did not match the RFB rectangle");
        }
        const frame = new VideoFrame(result.pixels, {
            format: "RGBA",
            codedWidth: result.width,
            codedHeight: result.height,
            timestamp: Math.round(performance.now() * 1000),
        });
        postMessage({ type: "frame", id, frame }, [frame]);
    } catch (error) {
        postMessage({ type: "error", message: String(error) });
    }
};
