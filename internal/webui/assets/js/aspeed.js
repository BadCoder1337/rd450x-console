// aspeed.js — a clean-room port of the AMI/ASPEED KVM video decoder to
// hand-tuned JavaScript (see internal/kvm/codec/*.go, the reference Go port of
// JViewer-SOC's Decoder.java). The wire format is a tile-based hybrid of VQ
// (vector quantization) and JPEG (DCT + Huffman + quantization), YUV 4:2:0,
// with optional RC4 of the entropy-coded data and delta (skip) tiles.
//
// The Go reference uses int32/int64 and uint32 arithmetic. The JS port relies
// on one fact that makes plain Number (f64) arithmetic exact here: every
// intermediate value stays below 2^53, and the only wrap sites are
// (a) MULTIPLY's (a*b)>>8, where a*b < 2^53 and >>8 applies the int32 wrap,
// and (b) the 64-bit dequant, done with Math.floor(x/65536). All additions and
// subtractions in the IDCT stay below 2^31, so no |0 coercion is needed and the
// JIT keeps them as integers. Every >> and >>> matches the Go uint32/int32
// semantics bit-for-bit.
//
// Regenerate the tables: go test -run TestGenerateJSTables ./internal/kvm/codec

import {
    zigzag, dezigzag,
    stdDCLuminanceNrcodes, stdDCLuminanceValues,
    stdDCChrominanceNrcodes, stdDCChrominanceValues,
    stdACLuminanceNrcodes, stdACLuminanceValues,
    stdACChrominanceNrcodes, stdACChrominanceValues,
    dcLuminanceHuffmancode, dcChrominanceHuffmancode,
    acLuminanceHuffmancode, acChrominanceHuffmancode,
    tblY, tblUV, decodeKeys, aanScaleFactor,
} from "./aspeed-tables.js";

const virtAdd = 0;
const MAX_RESOLUTION = 1500;
const VIDEO_HEADER_SIZE = 86;

function roundUp(v, n) {
    return v % n !== 0 ? v + n - (v % n) : v;
}

function clamp255(v) {
    return v < 0 ? 0 : v > 255 ? 255 : v;
}

// huffmanTable mirrors com.ami.kvm.jviewer.soc.video.HuffmanTable.
export class HuffmanTable {
    constructor() {
        this.Length = new Int8Array(17);
        this.minorCode = new Int16Array(17);
        this.majorCode = new Int16Array(17);
        this.V = new Int16Array(65536);
        this.Len = new Uint8Array(65536);
    }
}

// wordHiLo ports Decoder.WORD_hi_lo: (getShort(hi)<<8) | getShort(lo).
function wordHiLo(hi, lo) {
    return ((hi & 0xFF) << 8) | (lo & 0xFF);
}

export function loadHuffmanTable(ht, nrcodes, values, huffcode) {
    for (let b = 1; b <= 16; b++) ht.Length[b] = nrcodes[b];
    let i = 0;
    for (let b4 = 1; b4 <= 16; b4++) {
        for (let b6 = 0; b6 < (ht.Length[b4] & 0xFF); b6++) {
            ht.V[wordHiLo(b4, b6)] = values[i];
            i++;
        }
    }
    let i2 = 0;
    for (let b8 = 1; b8 <= 16; b8++) {
        ht.minorCode[b8] = i2;
        for (let b10 = 1; b10 <= (ht.Length[b8] & 0xFF); b10++) i2++;
        ht.majorCode[b8] = i2 - 1;
        i2 *= 2;
        if ((ht.Length[b8] & 0xFF) === 0) {
            ht.minorCode[b8] = -1;
            ht.majorCode[b8] = 0;
        }
    }
    ht.Len[0] = 2;
    let i3 = 2;
    for (let i4 = 1; i4 < 65535; i4++) {
        if (i4 < huffcode[i3]) {
            ht.Len[i4] = huffcode[i3 + 1] & 255;
        } else {
            i3 += 2;
            ht.Len[i4] = huffcode[i3 + 1] & 255;
        }
    }
    return ht;
}

function initHuffmanTables() {
    const htDC = new Array(4);
    const htAC = new Array(4);
    for (let i = 0; i < 4; i++) {
        htDC[i] = new HuffmanTable();
        htAC[i] = new HuffmanTable();
    }
    htDC[0] = loadHuffmanTable(htDC[0], stdDCLuminanceNrcodes, stdDCLuminanceValues, dcLuminanceHuffmancode);
    htAC[0] = loadHuffmanTable(htAC[0], stdACLuminanceNrcodes, stdACLuminanceValues, acLuminanceHuffmancode);
    htDC[1] = loadHuffmanTable(htDC[1], stdDCChrominanceNrcodes, stdDCChrominanceValues, dcChrominanceHuffmancode);
    htAC[1] = loadHuffmanTable(htAC[1], stdACChrominanceNrcodes, stdACChrominanceValues, acChrominanceHuffmancode);
    return [htDC, htAC];
}

// keysExpansion repeats the 16-byte key over a fresh 256-byte buffer.
export function keysExpansion(key) {
    const out = new Uint8Array(256);
    const n = key.length;
    for (let i = 0; i < 256; i++) out[i] = key[i % n];
    return out;
}

// makeIntArray packs bytes little-endian into uint32 words, padded to 4 bytes.
export function makeIntArray(b) {
    const n = b.length;
    const pad = (4 - (n % 4)) % 4;
    const out = new Uint32Array((n + pad) / 4);
    for (let i = 0; i < out.length; i++) {
        const j = i * 4;
        let v = b[j + 0];
        if (j + 1 < n) v |= b[j + 1] << 8;
        if (j + 2 < n) v |= b[j + 2] << 16;
        if (j + 3 < n) v |= b[j + 3] << 24;
        out[i] = v >>> 0;
    }
    return out;
}

export class ASPEEDDecoder {
    constructor() {
        this.width = 0;
        this.height = 0;
        this.realWidth = 0;
        this.realH = 0;
        this.tmpWidthBy16 = 0;
        this.tmpHeightBy16 = 0;
        this.mode420 = 1;

        this.scaleFactor = 16;
        this.scaleFactorUV = 16;
        this.advanceScaleFactor = 16;
        this.advanceScaleFactorUV = 16;
        this.selector = 0;
        this.advanceSelector = 0;
        this.mapping = 0;

        this.qt = [new Float64Array(64), new Float64Array(64), new Float64Array(64), new Float64Array(64)];
        const [htDC, htAC] = initHuffmanTables();
        this.htDC = htDC;
        this.htAC = htAC;

        this.dcY = 0;
        this.dcCb = 0;
        this.dcCr = 0;
        this.yDCnr = 0;
        this.cbDCnr = 1;
        this.crDCnr = 1;
        this.yACnr = 0;
        this.cbACnr = 1;
        this.crACnr = 1;

        // Bit-reader state. recv is the packed stream; [0]/[1] are the working
        // registers and index points at the next refill word.
        this.recv = new Uint32Array(0);
        this.index = 0;
        this.newbits = 0;

        // Scratch buffers, allocated once.
        this.dctCoeff = new Int32Array(384);
        this.workspace = new Int32Array(64);
        this.yuvTile = new Int32Array(768);
        this.yTile420 = [new Int32Array(64), new Int32Array(64), new Int32Array(64), new Int32Array(64)];
        this.cbTile = new Int32Array(64);
        this.crTile = new Int32Array(64);
        this.yTile = new Int32Array(64);

        this.decodeBuf = new Uint8Array(0);
        this.bufStride = 0;
        this.bufAlloc = 0;
        this.prevYUV = new Int32Array(0);

        this.rangeLimitTable = new Uint8Array(1408);
        this.rangeLimitTableShort = new Int16Array(1408);
        this.calcRGBofY = new Int32Array(256);
        this.calcRGBofCrToR = new Int32Array(256);
        this.calcRGBofCbToB = new Int32Array(256);
        this.calcRGBofCrToG = new Int32Array(256);
        this.calcRGBofCbToG = new Int32Array(256);
        this.negPow2 = new Int16Array(17);

        this.rc4 = { x: 0, y: 0, m: new Int32Array(256) };
        this.rc4SetupDone = false;

        this.vq = { color: new Uint32Array(4), index: new Int32Array(4), bitmapBits: 0 };
        this.txb = 0;
        this.tyb = 0;
        this.signedWordvalue = 0;

        for (let i = 1; i < 17; i++) this.negPow2[i] = 1 - (1 << i);
        this.initColorTable();
        this.initRangeLimitTable();
    }

    initColorTable() {
        const half = 65536 >> 1;
        const fixG = v => Math.trunc(v * 65536.0 + 0.5);
        let cr = -128;
        for (let i = 0; i < 256; i++) {
            this.calcRGBofCrToR[i] = (fixG(1.597656) * cr + half) >> 16;
            this.calcRGBofCbToB[i] = (fixG(2.015625) * cr + half) >> 16;
            this.calcRGBofCrToG[i] = (-fixG(0.8125) * cr + half) >> 16;
            this.calcRGBofCbToG[i] = (-fixG(0.390625) * cr + half) >> 16;
            cr++;
        }
        let yv = -16;
        for (let i = 0; i < 256; i++) {
            this.calcRGBofY[i] = (fixG(1.164) * yv + half) >> 16;
            yv++;
        }
    }

    initRangeLimitTable() {
        for (let i = 0; i < 255; i++) this.rangeLimitTable[i] = 0;
        for (let s = 0; s < 256; s++) {
            this.rangeLimitTable[256 + s] = s;
            this.rangeLimitTableShort[256 + s] = s;
        }
        for (let i = 512; i < 895; i++) {
            this.rangeLimitTable[i] = 0xFF;
            this.rangeLimitTableShort[i] = 255;
        }
        for (let i = 896; i < 1279; i++) {
            this.rangeLimitTable[i] = 0;
            this.rangeLimitTableShort[i] = 0;
        }
        for (let s = 1280; s < 1408; s++) {
            this.rangeLimitTable[s] = s & 255;
            this.rangeLimitTableShort[s] = s & 255;
        }
    }

    // buildQuant folds setQuantizationTable + the zigzag write/read (which
    // cancel) + applyAANScale into one pass. tbl is a flat Int8Array and base
    // selects the [selector*64] entry; scale is SCALEFACTOR (always 16).
    buildQuant(qt, tbl, base, scale) {
        for (let i = 0; i < 64; i++) {
            let v = Math.trunc((tbl[base + i] * 16) / scale);
            if (v <= 0) v = 1;
            if (v > 255) v = 255;
            qt[i] = v;
        }
        let idx = 0;
        for (let r = 0; r < 8; r++) {
            for (let c = 0; c < 8; c++) {
                qt[idx] = Math.trunc(qt[idx] * aanScaleFactor[r] * aanScaleFactor[c]) * 65536;
                idx++;
            }
        }
    }

    loadLuminanceQuantizationTable(qt) { this.buildQuant(qt, tblY, this.selector * 64, this.scaleFactor); }
    loadChrominanceQuantizationTable(qt) { this.buildQuant(qt, this.mapping === 1 ? tblY : tblUV, this.selector * 64, this.scaleFactorUV); }
    loadPass2LuminanceQuantizationTable(qt) { this.buildQuant(qt, tblY, this.advanceSelector * 64, this.advanceScaleFactor); }
    loadPass2ChrominanceQuantizationTable(qt) { this.buildQuant(qt, this.mapping === 1 ? tblY : tblUV, this.advanceSelector * 64, this.advanceScaleFactorUV); }

    // --- bit reader -------------------------------------------------------

    lookKbits(b) { return this.recv[0] >>> (32 - b); }

    skipKbits(b) {
        if (this.newbits - b <= 0) {
            if (virtAdd + this.index > this.recv.length - 1) {
                this.index = (this.recv.length - 1) - virtAdd;
            }
            const r0 = this.recv[0];
            const r1 = this.recv[1];
            const refill = this.recv[virtAdd + this.index];
            this.recv[0] = (r0 << b) | (((r1 >>> 0) | (refill >>> this.newbits)) >>> (32 - b));
            this.recv[1] = refill << (b - this.newbits);
            this.newbits = (32 + this.newbits) - b;
            this.index++;
            return;
        }
        const r0 = this.recv[0];
        const r1 = this.recv[1];
        this.recv[0] = (r0 << b) | (r1 >>> (32 - b));
        this.recv[1] = r1 << b;
        this.newbits -= b;
    }

    updateReadBuf(i) {
        if (this.newbits - i <= 0) {
            const readbuf = this.recv[virtAdd + this.index];
            this.index++;
            const r0 = this.recv[0];
            const r1 = this.recv[1];
            this.recv[0] = (r0 << i) | (((r1 >>> 0) | (readbuf >>> this.newbits)) >>> (32 - i));
            this.recv[1] = readbuf << (i - this.newbits);
            this.newbits = (32 + this.newbits) - i;
            return;
        }
        const r0 = this.recv[0];
        const r1 = this.recv[1];
        this.recv[0] = (r0 << i) | (r1 >>> (32 - i));
        this.recv[1] = r1 << i;
        this.newbits -= i;
    }

    getKbits(b) {
        const raw = this.recv[0] >>> (32 - b);
        // b is the JPEG magnitude category (<=11): the sign bit is bit b-1, and
        // negPow2[b] = 1 - 2^b completes the two's-complement magnitude decode.
        let v = raw;
        if ((raw & (1 << (b - 1))) === 0) v += this.negPow2[b];
        this.skipKbits(b);
        return v;
    }

    // --- huffman / IDCT ----------------------------------------------------

    decodeHuffmanDataUnit(dcTbl, acTbl, dcPred, off) {
        this.dctCoeff.fill(0, off, off + 64);

        const htDC = this.htDC[dcTbl];
        const b3 = htDC.Len[(this.recv[0] >>> 16) & 0xFFFF];
        const look = this.lookKbits(b3);
        this.skipKbits(b3);
        const idx = wordHiLo(b3, (look - htDC.minorCode[b3]) & 0xFF);
        const b4 = htDC.V[idx];
        if (b4 === 0) {
            this.dctCoeff[off + 0] = dcPred;
        } else {
            this.dctCoeff[off] = dcPred + this.getKbits(b4);
            dcPred = (this.dctCoeff[off] << 16) >> 16;
        }

        const htAC = this.htAC[acTbl];
        let b5 = 1;
        for (;;) {
            const b6 = htAC.Len[(this.recv[0] >>> 16) & 0xFFFF];
            const look2 = this.lookKbits(b6);
            this.skipKbits(b6);
            const b7 = htAC.V[wordHiLo(b6, (look2 - htAC.minorCode[b6]) & 0xFF)];
            const b8 = b7 & 15;        // magnitude bits
            const b9 = (b7 >> 4) & 15; // zero run
            if (b8 === 0) {
                if (b9 === 15) b5 += 16;
                else return dcPred;
            } else {
                const b10 = b5 + b9;
                this.dctCoeff[off + dezigzag[b10]] = this.getKbits(b8);
                b5 = b10 + 1;
            }
            if (b5 >= 64) break;
        }
        return dcPred;
    }

    multiply(a, b) { return (a * b) >> 8; }

    inverseDCT(off, qtIdx) {
        const qt = this.qt[qtIdx];
        const c = this.dctCoeff;
        const ws = this.workspace;

        let i4 = off, i2 = 0, i3 = 0;
        for (let col = 8; col > 0; col--) {
            if ((c[i4 + 8] | c[i4 + 16] | c[i4 + 24] | c[i4 + 32] | c[i4 + 40] | c[i4 + 48] | c[i4 + 56]) === 0) {
                const dc = Math.floor((c[i4 + 0] * qt[i2 + 0]) / 65536);
                ws[i3 + 0] = dc; ws[i3 + 8] = dc; ws[i3 + 16] = dc; ws[i3 + 24] = dc;
                ws[i3 + 32] = dc; ws[i3 + 40] = dc; ws[i3 + 48] = dc; ws[i3 + 56] = dc;
                i4++; i2++; i3++;
                continue;
            }
            const t0 = Math.floor((c[i4 + 0] * qt[i2 + 0]) / 65536);
            const t1 = Math.floor((c[i4 + 16] * qt[i2 + 16]) / 65536);
            const t2 = Math.floor((c[i4 + 32] * qt[i2 + 32]) / 65536);
            const t3 = Math.floor((c[i4 + 48] * qt[i2 + 48]) / 65536);
            const tmp10 = t0 + t2;
            const tmp11 = t0 - t2;
            const tmp13 = t1 + t3;
            const tmp12 = this.multiply(t1 - t3, 362) - tmp13;
            const a0 = tmp10 + tmp13;
            const a3 = tmp10 - tmp13;
            const a1 = tmp11 + tmp12;
            const a2 = tmp11 - tmp12;

            const s0 = Math.floor((c[i4 + 8] * qt[i2 + 8]) / 65536);
            const s1 = Math.floor((c[i4 + 24] * qt[i2 + 24]) / 65536);
            const s2 = Math.floor((c[i4 + 40] * qt[i2 + 40]) / 65536);
            const s3 = Math.floor((c[i4 + 56] * qt[i2 + 56]) / 65536);
            const z13 = s2 + s1;
            const z10 = s2 - s1;
            const z11 = s0 + s3;
            const z12 = s0 - s3;
            const u7 = z11 + z13;
            const u11 = this.multiply(z11 - z13, 362);
            const z5 = this.multiply(z10 + z12, 473);
            const u10 = this.multiply(z12, 277) - z5;
            const u12 = (this.multiply(z10, -669) + z5) - u7;
            const v6 = u11 - u12;
            const v5 = u10 + v6;

            ws[i3 + 0] = a0 + u7;
            ws[i3 + 56] = a0 - u7;
            ws[i3 + 8] = a1 + u12;
            ws[i3 + 48] = a1 - u12;
            ws[i3 + 16] = a2 + v6;
            ws[i3 + 40] = a2 - v6;
            ws[i3 + 32] = a3 + v5;
            ws[i3 + 24] = a3 - v5;
            i4++; i2++; i3++;
        }

        let w = 0;
        for (let r = 0; r < 8; r++) {
            const base = off + r * 8;
            const tmp10 = ws[w + 0] + ws[w + 4];
            const tmp11 = ws[w + 0] - ws[w + 4];
            const tmp13 = ws[w + 2] + ws[w + 6];
            const tmp12 = this.multiply(ws[w + 2] - ws[w + 6], 362) - tmp13;
            const a0 = tmp10 + tmp13;
            const a3 = tmp10 - tmp13;
            const a1 = tmp11 + tmp12;
            const a2 = tmp11 - tmp12;

            const z13 = ws[w + 5] + ws[w + 3];
            const z10 = ws[w + 5] - ws[w + 3];
            const z11 = ws[w + 1] + ws[w + 7];
            const z12 = ws[w + 1] - ws[w + 7];
            const u7 = z11 + z13;
            const u11 = this.multiply(z11 - z13, 362);
            const z5 = this.multiply(z10 + z12, 473);
            const u10 = this.multiply(z12, 277) - z5;
            const u12 = (this.multiply(z10, -669) + z5) - u7;
            const v6 = u11 - u12;
            const v5 = u10 + v6;

            this.yuvTile[base + 0] = this.rangeLimitTableShort[128 + (((a0 + u7) >> 3) & 1023) + 256];
            this.yuvTile[base + 7] = this.rangeLimitTableShort[128 + (((a0 - u7) >> 3) & 1023) + 256];
            this.yuvTile[base + 1] = this.rangeLimitTableShort[128 + (((a1 + u12) >> 3) & 1023) + 256];
            this.yuvTile[base + 6] = this.rangeLimitTableShort[128 + (((a1 - u12) >> 3) & 1023) + 256];
            this.yuvTile[base + 2] = this.rangeLimitTableShort[128 + (((a2 + v6) >> 3) & 1023) + 256];
            this.yuvTile[base + 5] = this.rangeLimitTableShort[128 + (((a2 - v6) >> 3) & 1023) + 256];
            this.yuvTile[base + 4] = this.rangeLimitTableShort[128 + (((a3 + v5) >> 3) & 1023) + 256];
            this.yuvTile[base + 3] = this.rangeLimitTableShort[128 + (((a3 - v5) >> 3) & 1023) + 256];
            w += 8;
        }
    }

    // --- block decode -------------------------------------------------------

    decompressJPEG(tx, ty, b) {
        this.dcY = this.decodeHuffmanDataUnit(this.yDCnr, this.yACnr, this.dcY, 0);
        this.inverseDCT(0, b);
        if (this.mode420 === 1) {
            this.dcY = this.decodeHuffmanDataUnit(this.yDCnr, this.yACnr, this.dcY, 64);
            this.inverseDCT(64, b);
            this.dcY = this.decodeHuffmanDataUnit(this.yDCnr, this.yACnr, this.dcY, 128);
            this.inverseDCT(128, b);
            this.dcY = this.decodeHuffmanDataUnit(this.yDCnr, this.yACnr, this.dcY, 192);
            this.inverseDCT(192, b);
            this.dcCb = this.decodeHuffmanDataUnit(this.cbDCnr, this.cbACnr, this.dcCb, 256);
            this.inverseDCT(256, b + 1);
            this.dcCr = this.decodeHuffmanDataUnit(this.crDCnr, this.crACnr, this.dcCr, 320);
            this.inverseDCT(320, b + 1);
        } else {
            this.dcCb = this.decodeHuffmanDataUnit(this.cbDCnr, this.cbACnr, this.dcCb, 64);
            this.inverseDCT(64, b + 1);
            this.dcCr = this.decodeHuffmanDataUnit(this.crDCnr, this.crACnr, this.dcCr, 128);
            this.inverseDCT(128, b + 1);
        }
        this.convertYUVtoRGB(tx, ty);
    }

    decompressJPEGPass2(tx, ty, b) {
        this.dcY = this.decodeHuffmanDataUnit(this.yDCnr, this.yACnr, this.dcY, 0);
        this.inverseDCT(0, b);
        this.dcCb = this.decodeHuffmanDataUnit(this.cbDCnr, this.cbACnr, this.dcCb, 64);
        this.inverseDCT(64, b + 1);
        this.dcCr = this.decodeHuffmanDataUnit(this.crDCnr, this.crACnr, this.dcCr, 128);
        this.inverseDCT(128, b + 1);
        this.convertYUVToRGBPass2(tx, ty);
    }

    decompressVQ(tx, ty) {
        let idx = 0;
        if (this.vq.bitmapBits === 0) {
            const color = this.vq.color[this.vq.index[0]];
            const yv = (color & 0x00FF0000) >>> 16;
            const cb = (color & 0x0000FF00) >>> 8;
            const cr = color & 0x000000FF;
            for (let i = 0; i < 64; i++) {
                this.yuvTile[idx + 0] = yv;
                this.yuvTile[idx + 64] = cb;
                this.yuvTile[idx + 128] = cr;
                idx++;
            }
        } else {
            const bits = this.vq.bitmapBits;
            for (let i = 0; i < 64; i++) {
                const sel = this.lookKbits(bits);
                const color = this.vq.color[this.vq.index[sel]];
                this.yuvTile[idx + 0] = (color & 0x00FF0000) >>> 16;
                this.yuvTile[idx + 64] = (color & 0x0000FF00) >>> 8;
                this.yuvTile[idx + 128] = color & 0x000000FF;
                idx++;
                this.skipKbits(bits);
            }
        }
        this.convertYUVtoRGB(tx, ty);
    }

    readVQHeader(bits, count) {
        this.vq.bitmapBits = bits;
        for (let i = 0; i < count; i++) {
            this.vq.index[i] = (this.recv[0] >>> 29) & 3;
            if (((this.recv[0] >>> 31) & 1) === 0) {
                this.updateReadBuf(3);
            } else {
                this.vq.color[this.vq.index[i]] = (this.recv[0] >>> 5) & 0x00FFFFFF;
                this.updateReadBuf(27);
            }
        }
    }

    readSkipPosition() {
        this.txb = (this.recv[0] & 0x0FF00000) >>> 20;
        this.tyb = (this.recv[0] & 0x000FF000) >>> 12;
    }

    moveBlockIndex() {
        this.txb++;
        if (this.mode420 === 0) {
            if (this.txb >= Math.floor(this.tmpWidthBy16 / 8)) {
                this.tyb++;
                if (this.tyb >= Math.floor(this.tmpHeightBy16 / 8)) this.tyb = 0;
                this.txb = 0;
            }
        } else {
            if (this.txb >= Math.floor(this.tmpWidthBy16 / 16)) {
                this.tyb++;
                if (this.tyb >= Math.floor(this.tmpHeightBy16 / 16)) this.tyb = 0;
                this.txb = 0;
            }
        }
    }

    // --- YUV → RGB ----------------------------------------------------------

    clampRange(v) { return v >= 0 ? this.rangeLimitTable[v + 256] : 0; }

    convertYUVtoRGB(tx, ty) {
        if (this.mode420 === 0) {
            this.yTile.set(this.yuvTile.subarray(0, 64));
            for (let i = 0; i < 64; i++) {
                this.cbTile[i] = this.yuvTile[64 + i];
                this.crTile[i] = this.yuvTile[128 + i];
            }
            const x0 = tx * 8, y0 = ty * 8;
            let off = y0 * this.realWidth + x0;
            let limit = this.realWidth - x0;
            if (limit === 0 || limit > 8) limit = 8;
            for (let r = 0; r < 8; r++) {
                for (let c = 0; c < limit; c++) {
                    const idx = (r << 3) + c;
                    const pi = (off + c) * 3;
                    const yv = this.yTile[idx], cb = this.cbTile[idx], cr = this.crTile[idx];
                    this.prevYUV[pi] = yv;
                    this.prevYUV[pi + 1] = cb;
                    this.prevYUV[pi + 2] = cr;
                    const blue = this.calcRGBofY[yv] + this.calcRGBofCbToB[cb];
                    const green = this.calcRGBofY[yv] + this.calcRGBofCbToG[cb] + this.calcRGBofCrToG[cr];
                    const red = this.calcRGBofY[yv] + this.calcRGBofCrToR[cr];
                    if (pi < this.realWidth * this.realH * 3) {
                        this.decodeBuf[pi] = this.clampRange(blue);
                        this.decodeBuf[pi + 1] = this.clampRange(green);
                        this.decodeBuf[pi + 2] = this.clampRange(red);
                    }
                }
                off += this.realWidth;
            }
            return;
        }

        let p = 0;
        for (let blk = 0; blk < 4; blk++) {
            for (let i = 0; i < 64; i++) {
                this.yTile420[blk][i] = this.yuvTile[p];
                p++;
            }
        }
        for (let i = 0; i < 64; i++) {
            this.cbTile[i] = this.yuvTile[p];
            this.crTile[i] = this.yuvTile[p + 64];
            p++;
        }
        const x0 = tx * 16, y0 = ty * 16;
        let off = y0 * this.width + x0;
        const ic = [0, 0, 0, 0];
        let rows = 16;
        if (this.height === 608 && ty === 37) rows = 8;
        for (let r = 0; r < rows; r++) {
            const blkRow = (r >> 3) * 2;
            const yRow = (r >> 1) << 3;
            for (let c = 0; c < 16; c++) {
                const blk = blkRow + (c >> 3);
                const pos = ic[blk];
                ic[blk]++;
                const pi = (off + c) * 3;
                const chroma = yRow + (c >> 1);
                const yv = this.yTile420[blk][pos];
                const cb = this.cbTile[chroma];
                const cr = this.crTile[chroma];
                const blue = this.calcRGBofY[yv] + this.calcRGBofCbToB[cb];
                const green = this.calcRGBofY[yv] + this.calcRGBofCbToG[cb] + this.calcRGBofCrToG[cr];
                const red = this.calcRGBofY[yv] + this.calcRGBofCrToR[cr];
                if (blue >= 0) this.decodeBuf[pi] = this.rangeLimitTable[blue + 256];
                else this.decodeBuf[pi] = 0;
                if (green >= 0) this.decodeBuf[pi + 1] = this.rangeLimitTable[green + 256];
                else this.decodeBuf[pi + 1] = 0;
                if (red >= 0) this.decodeBuf[pi + 2] = this.rangeLimitTable[red + 256];
                else this.decodeBuf[pi + 2] = 0;
            }
            off += this.realWidth;
        }
    }

    convertYUVToRGBPass2(tx, ty) {
        if (this.mode420 !== 0) return;
        this.yTile.set(this.yuvTile.subarray(0, 64));
        for (let i = 0; i < 64; i++) {
            this.cbTile[i] = this.yuvTile[64 + i];
            this.crTile[i] = this.yuvTile[128 + i];
        }
        const x0 = tx * 8, y0 = ty * 8;
        let off = y0 * this.realWidth + x0;
        let limit = this.realWidth - x0;
        if (limit === 0 || limit > 8) limit = 8;
        for (let r = 0; r < 8; r++) {
            for (let c = 0; c < limit; c++) {
                const idx = (r << 3) + c;
                const pi = (off + c) * 3;
                let yv = this.prevYUV[pi] + (this.yTile[idx] - 128);
                let cb = this.prevYUV[pi + 1] + (this.cbTile[idx] - 128);
                let cr = this.prevYUV[pi + 2] + (this.crTile[idx] - 128);
                yv = clamp255(yv);
                cb = clamp255(cb);
                cr = clamp255(cr);
                const blue = this.calcRGBofY[yv] + this.calcRGBofCbToB[cb];
                const green = this.calcRGBofY[yv] + this.calcRGBofCbToG[cb] + this.calcRGBofCrToG[cr];
                const red = this.calcRGBofY[yv] + this.calcRGBofCrToR[cr];
                if (pi < this.realWidth * this.realH * 3) {
                    this.decodeBuf[pi] = this.clampRange(blue);
                    this.decodeBuf[pi + 1] = this.clampRange(green);
                    this.decodeBuf[pi + 2] = this.clampRange(red);
                }
            }
            off += this.realWidth;
        }
    }

    // --- RC4 -----------------------------------------------------------------

    decodeRC4Setup(expandedKey) {
        this.rc4.x = 0;
        this.rc4.y = 0;
        const m = this.rc4.m;
        for (let i = 0; i < 256; i++) m[i] = i;
        let j = 0, keyIdx = 0;
        for (let i = 0; i < 256; i++) {
            const v = m[i];
            j = (j + v + ((expandedKey[keyIdx] << 24) >> 24)) & 0xFF;
            m[i] = m[j];
            m[j] = v;
            keyIdx++;
        }
    }

    rc4Crypt(buf, n) {
        let x = this.rc4.x, y = this.rc4.y;
        const m = this.rc4.m;
        for (let i = 0; i < n; i++) {
            x = (x + 1) & 0xFF;
            const a = m[x];
            y = (y + a) & 0xFF;
            const b = m[y];
            m[x] = b;
            m[y] = a;
            buf[virtAdd + i] ^= m[(a + b) & 0xFF];
        }
        this.rc4.x = x;
        this.rc4.y = y;
    }

    // --- frame header + main dispatch ----------------------------------------

    ensureBuffers() {
        if (this.mode420 === 0) this.bufStride = this.realWidth;
        else this.bufStride = this.width;
        const need = this.width * this.height * 3;
        if (need > this.bufAlloc) {
            this.decodeBuf = new Uint8Array(need);
            this.prevYUV = new Int32Array(need);
            this.bufAlloc = need;
        }
    }

    decode(h, recv) {
        for (let i = 0; i < 4; i++) this.vq.index[i] = i;
        this.vq.color[0] = 0x00008080;
        this.vq.color[1] = 0x00FF8080;
        this.vq.color[2] = 0x00808080;
        this.vq.color[3] = 0x00C08080;

        this.width = h.destX;
        this.height = h.destY;
        this.realWidth = h.destX;
        this.realH = h.destY;
        this.mode420 = h.mode420;

        if (this.mode420 === 1) {
            this.width = roundUp(this.width, 16);
            this.height = roundUp(this.height, 16);
        } else {
            this.width = roundUp(this.width, 8);
            this.height = roundUp(this.height, 8);
        }
        this.tmpWidthBy16 = h.destX;
        this.tmpHeightBy16 = h.destY;
        if (this.mode420 === 1) {
            this.tmpWidthBy16 = roundUp(this.tmpWidthBy16, 16);
            this.tmpHeightBy16 = roundUp(this.tmpHeightBy16, 16);
        } else {
            this.tmpWidthBy16 = roundUp(this.tmpWidthBy16, 8);
            this.tmpHeightBy16 = roundUp(this.tmpHeightBy16, 8);
        }

        this.ensureBuffers();

        const compressWords = Math.trunc(h.compressSize / 4);

        if (h.rc4Enable === 1) {
            if (!this.rc4SetupDone) {
                this.decodeRC4Setup(keysExpansion(decodeKeys));
                this.rc4SetupDone = true;
            }
            let n = compressWords * 4;
            if (n > recv.length - virtAdd) n = recv.length - virtAdd;
            this.rc4Crypt(recv, n);
        }

        this.scaleFactor = 16;
        this.scaleFactorUV = 16;
        this.advanceScaleFactor = 16;
        this.advanceScaleFactorUV = 16;
        this.selector = h.jpegTableSelector;
        this.advanceSelector = h.advanceTableSelector;
        this.mapping = h.jpegYUVTableMapping;

        this.loadLuminanceQuantizationTable(this.qt[0]);
        this.loadChrominanceQuantizationTable(this.qt[1]);
        this.loadPass2LuminanceQuantizationTable(this.qt[2]);
        this.loadPass2ChrominanceQuantizationTable(this.qt[3]);

        this.recv = recv;
        this.index = 2;
        this.tyb = 0;
        this.txb = 0;
        this.newbits = 32;
        this.dcY = 0;
        this.dcCb = 0;
        this.dcCr = 0;

        if (recv.length < 2) return;

        for (;;) {
            const code = (this.recv[0] >>> 28) & 15;
            switch (code) {
                case 0: this.updateReadBuf(4); this.decompressJPEG(this.txb, this.tyb, 0); this.moveBlockIndex(); break;
                case 8: this.readSkipPosition(); this.updateReadBuf(20); this.decompressJPEG(this.txb, this.tyb, 0); this.moveBlockIndex(); break;
                case 2: this.updateReadBuf(4); this.decompressJPEGPass2(this.txb, this.tyb, 2); this.moveBlockIndex(); break;
                case 10: this.readSkipPosition(); this.updateReadBuf(20); this.decompressJPEGPass2(this.txb, this.tyb, 2); this.moveBlockIndex(); break;
                case 5: this.updateReadBuf(4); this.readVQHeader(0, 1); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 13: this.readSkipPosition(); this.updateReadBuf(20); this.readVQHeader(0, 1); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 6: this.updateReadBuf(4); this.readVQHeader(1, 2); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 14: this.readSkipPosition(); this.updateReadBuf(20); this.readVQHeader(1, 2); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 7: this.updateReadBuf(4); this.readVQHeader(2, 4); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 15: this.readSkipPosition(); this.updateReadBuf(20); this.readVQHeader(2, 4); this.decompressVQ(this.txb, this.tyb); this.moveBlockIndex(); break;
                case 4: this.updateReadBuf(4); this.decompressJPEG(this.txb, this.tyb, 2); this.moveBlockIndex(); break;
                case 12: this.readSkipPosition(); this.updateReadBuf(20); this.decompressJPEG(this.txb, this.tyb, 2); this.moveBlockIndex(); break;
                case 9: return;
                default: this.updateReadBuf(3); this.moveBlockIndex();
            }
            if (this.index >= compressWords) return;
        }
    }

    // parseFrameHeader ports VideoHeader.set() + SOCFrameHdr.getFrameVariables().
    static parseFrameHeader(frame) {
        if (frame.length < VIDEO_HEADER_SIZE) {
            throw new Error("kvm/aspeed: frame too short: " + frame.length + " < " + VIDEO_HEADER_SIZE);
        }
        const dv = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
        const h = {
            sourceX: dv.getUint16(4, true),
            sourceY: dv.getUint16(6, true),
            destX: dv.getUint16(13, true),
            destY: dv.getUint16(15, true),
            compressionMode: dv.getUint8(42),
            jpegScaleFactor: dv.getUint8(43),
            jpegTableSelector: dv.getUint8(44),
            jpegYUVTableMapping: dv.getUint8(45),
            sharpModeSelection: dv.getUint8(46),
            advanceTableSelector: dv.getUint8(47),
            advanceScaleFactor: dv.getUint8(48),
            numberOfMB: dv.getInt32(49, true),
            rc4Enable: dv.getUint8(53),
            rc4Reset: dv.getUint8(54),
            mode420: dv.getUint8(55),
            compressSize: dv.getInt32(69, true),
        };
        return { h, compressed: frame.subarray(VIDEO_HEADER_SIZE) };
    }

    checkResolution(h) {
        if (h.destX <= 0 || h.destY <= 0 || h.destX > MAX_RESOLUTION || h.destY > MAX_RESOLUTION) {
            throw new Error("kvm/aspeed: bad resolution " + h.destX + "x" + h.destY);
        }
    }

    // apply advances decoder state without copying the framebuffer out.
    apply(frame) {
        const { h, compressed } = ASPEEDDecoder.parseFrameHeader(frame);
        this.checkResolution(h);
        this.decode(h, makeIntArray(compressed));
    }

    // decodeRGBA decodes one frame and returns { width, height, pixels } where
    // pixels is an RGBA Uint8Array (opaque), matching the Go DecodeRGBA path.
    decodeRGBA(frame) {
        this.apply(frame);
        const out = new Uint8Array(this.realWidth * this.realH * 4);
        const src = this.decodeBuf;
        let di = 0;
        for (let y = 0; y < this.realH; y++) {
            const row = y * this.bufStride * 3;
            for (let x = 0; x < this.realWidth; x++) {
                const si = row + x * 3;
                out[di + 0] = src[si + 2]; // R
                out[di + 1] = src[si + 1]; // G
                out[di + 2] = src[si + 0]; // B
                out[di + 3] = 255;         // A
                di += 4;
            }
        }
        return { width: this.realWidth, height: this.realH, pixels: out };
    }
}

// decodeBatch mirrors cmd/aspeed-wasm/main.go's decodeBatch: a big-endian
// [u32 len][frame bytes]* sequence, applying every frame except the last and
// decoding the last to RGBA. reset forces a fresh decoder.
export function decodeBatch(decoder, batch, reset) {
    if (reset || !decoder) decoder = new ASPEEDDecoder();
    let pos = 0;
    const dv = new DataView(batch.buffer, batch.byteOffset, batch.byteLength);
    for (;;) {
        if (pos + 4 > batch.length) break;
        const size = dv.getUint32(pos);
        pos += 4;
        if (size <= 0 || size > batch.length - pos) break;
        const frame = batch.subarray(pos, pos + size);
        pos += size;
        if (pos >= batch.length) {
            return { decoder, ...decoder.decodeRGBA(frame) };
        }
        decoder.apply(frame);
    }
    throw new Error("invalid ASPEED frame length");
}
