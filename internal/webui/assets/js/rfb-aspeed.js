import RFB from "../../core/rfb.js?upstream";

const ASPEED = 0x52443458;
const MAX_PAYLOAD = (8 << 20) + 4;
const enabledSockets = new WeakSet();

// Keep the full upstream list (including future encodings). The socket-local
// opt-in is the only change to noVNC's SetEncodings and rendering pipeline.
const sendEncodings = RFB.messages.clientEncodings;
RFB.messages.clientEncodings = function (socket, encodings) {
    return sendEncodings.call(this, socket,
        enabledSockets.has(socket) ? [ASPEED, ...encodings] : encodings);
};

function startWorker() {
    if (typeof Worker === "undefined" || typeof WebAssembly === "undefined" ||
        typeof VideoFrame === "undefined") {
        return null;
    }
    return new Promise(resolve => {
        let worker;
        try {
            worker = new Worker(new URL("./aspeed-worker.js", import.meta.url));
        } catch (error) {
            console.warn("ASPEED worker unavailable", error);
            resolve(null);
            return;
        }
        function finish(ready) {
            clearTimeout(timeout);
            worker.onmessage = null;
            worker.onerror = null;
            if (!ready) {
                worker.terminate();
            }
            resolve(ready ? new Decoder(worker) : null);
        }
        const timeout = setTimeout(() => finish(false), 8000);
        worker.onmessage = ({ data }) => finish(data.type === "ready");
        worker.onerror = () => finish(false);
    });
}

class Decoder {
    constructor(worker) {
        this.worker = worker;
        this.pending = new Map();
        this.id = 0;
        worker.onmessage = ({ data }) => {
            if (data.type === "error") {
                this.fail(data.message);
                return;
            }
            const result = this.pending.get(data.id);
            if (!result) {
                data.frame.close();
                return;
            }
            this.pending.delete(data.id);
            clearTimeout(result.timeout);
            result.frame = data.frame;
            result.ready = true;
            result.resolve();
        };
        worker.onerror = event => this.fail(event.message);
    }

    fail(message) {
        console.warn("ASPEED unavailable; using server decoding:", message);
        decoder = null;
        this.clear();
        this.worker.terminate();
        this.fallback?.();
    }

    clear() {
        for (const result of this.pending.values()) {
            clearTimeout(result.timeout);
        }
        this.pending.clear();
    }

    decodeRect(x, y, width, height, sock, display) {
        if (sock.rQwait("ASPEED header", 8)) {
            return false;
        }
        const size = sock.rQshift32();
        const flags = sock.rQshift32();
        if (size < 4 || size > MAX_PAYLOAD || (flags & ~1) !== 0) {
            throw new Error("Invalid ASPEED rectangle header");
        }
        if (sock.rQwait("ASPEED payload", size, 8)) {
            return false;
        }

        const batch = sock.rQshiftBytes(size).buffer;
        const id = this.id++;
        const result = { ready: false };
        result.promise = new Promise(resolve => { result.resolve = resolve; });
        result.timeout = setTimeout(() => this.fail("decode timed out"), 10000);
        this.pending.set(id, result);
        display.videoFrame(x, y, width, height, result);
        this.worker.postMessage({ id, batch, width, height, reset: (flags & 1) !== 0 }, [batch]);
        return true;
    }
}

let decoder = await startWorker();

export default class ConsoleRFB extends RFB {
    constructor(target, endpoint, options) {
        super(target, endpoint, options);
        if (!decoder || typeof endpoint !== "string") {
            return;
        }
        const url = new URL(endpoint, location.href);
        if (url.host !== location.host || url.pathname !== "/websockify") {
            return;
        }

        const activeDecoder = decoder;
        this._decoders[ASPEED] = activeDecoder;
        enabledSockets.add(this._sock);
        activeDecoder.fallback = () => {
            this.addEventListener("disconnect", () => {
                queueMicrotask(() => {
                    const fallbackURL = new URL(location.href);
                    fallbackURL.searchParams.set("video", "server");
                    fallbackURL.searchParams.set("autoconnect", "true");
                    location.replace(fallbackURL);
                });
            }, { once: true });
            this.disconnect();
        };
        this.addEventListener("disconnect", () => {
            activeDecoder.clear();
            activeDecoder.fallback = null;
        }, { once: true });
    }
}
