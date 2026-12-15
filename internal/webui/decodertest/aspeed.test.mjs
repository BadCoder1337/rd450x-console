// aspeed.test.mjs — ports of the Go codec unit tests (internal/kvm/codec/codec_test.go)
// to validate the JS ASPEED decoder's primitives. Run:
//   node --test internal/webui/decodertest/aspeed.test.mjs
import test from "node:test";
import assert from "node:assert/strict";

import {
    zigzag, dezigzag, decodeKeys,
    stdDCLuminanceNrcodes, stdDCLuminanceValues, dcLuminanceHuffmancode,
} from "../assets/js/aspeed-tables.js";
import {
    ASPEEDDecoder, makeIntArray, keysExpansion, loadHuffmanTable, HuffmanTable,
} from "../assets/js/aspeed.js";

test("zigzag / dezigzag are permutations of 0..63", () => {
    const seen = new Array(64).fill(false);
    for (const v of zigzag) {
        assert.ok(v < 64, `zigzag value ${v} out of range`);
        assert.ok(!seen[v], `zigzag value ${v} repeated`);
        seen[v] = true;
    }
    assert.equal(zigzag[0], 0);
    assert.equal(zigzag[1], 1);
    assert.equal(zigzag[2], 5);
    const seen2 = new Array(64).fill(false);
    for (let i = 0; i < 64; i++) {
        const v = dezigzag[i];
        assert.ok(v < 64, `dezigzag[${i}]=${v} out of range`);
        seen2[v] = true;
    }
    for (let i = 0; i < 64; i++) assert.ok(seen2[i], `dezigzag missing ${i}`);
});

test("keysExpansion repeats the 16-byte key", () => {
    const exp = keysExpansion(decodeKeys);
    assert.equal(exp.length, 256);
    for (let i = 0; i < 256; i++) assert.equal(exp[i], decodeKeys[i % decodeKeys.length]);
});

test("RC4 key schedule matches the reference KSA", () => {
    const d = new ASPEEDDecoder();
    d.decodeRC4Setup(keysExpansion(decodeKeys));
    const exp = keysExpansion(decodeKeys);
    const m = new Array(256);
    for (let i = 0; i < 256; i++) m[i] = i;
    let j = 0;
    for (let i = 0; i < 256; i++) {
        j = (j + m[i] + ((exp[i] << 24) >> 24)) & 0xFF;
        const t = m[i]; m[i] = m[j]; m[j] = t;
    }
    for (let i = 0; i < 256; i++) assert.equal(d.rc4.m[i], m[i], `S-box mismatch at ${i}`);
    assert.equal(d.rc4.x, 0);
    assert.equal(d.rc4.y, 0);
});

test("RC4 crypt is involutive and changes data", () => {
    const orig = [0xDEADBEEF, 0x01020304, 0xFFFFFFFF, 0x00000000, 0x12345678];
    const buf = new Uint32Array(orig);
    const d1 = new ASPEEDDecoder();
    d1.decodeRC4Setup(keysExpansion(decodeKeys));
    d1.rc4Crypt(buf, buf.length);
    const enc = new Uint32Array(buf);
    const d2 = new ASPEEDDecoder();
    d2.decodeRC4Setup(keysExpansion(decodeKeys));
    d2.rc4Crypt(buf, buf.length);
    for (let i = 0; i < orig.length; i++) assert.equal(buf[i], orig[i], `round-trip mismatch at ${i}`);
    let same = true;
    for (let i = 0; i < orig.length; i++) if (enc[i] !== orig[i]) same = false;
    assert.ok(!same, "RC4 produced no change");
});

test("Huffman table construction matches the canonical JPEG codes", () => {
    const ht = loadHuffmanTable(new HuffmanTable(), stdDCLuminanceNrcodes, stdDCLuminanceValues, dcLuminanceHuffmancode);
    assert.equal(ht.Length[2], 1);
    assert.equal(ht.Length[3], 5);
    assert.equal(ht.Len[0], 2);
    for (let code = 0; code < 65535; code++) {
        const l = ht.Len[code];
        assert.ok(l >= 1 && l <= 16, `Len[${code}]=${l} out of [1,16]`);
    }
});

test("color tables match the closed-form anchors", () => {
    const d = new ASPEEDDecoder();
    const half = 65536 >> 1;
    const fixG = v => Math.trunc(v * 65536 + 0.5);
    assert.equal(d.calcRGBofCrToR[128], (fixG(1.597656) * 0 + half) >> 16);
    assert.equal(d.calcRGBofY[16], (fixG(1.164) * 0 + half) >> 16);
});

test("range limit table: identity middle, saturating overflow", () => {
    const d = new ASPEEDDecoder();
    for (let s = 0; s < 256; s++) assert.equal(d.rangeLimitTable[256 + s], s);
    assert.equal(d.rangeLimitTable[512], 0xFF);
    assert.equal(d.rangeLimitTable[894], 0xFF);
});

test("IDCT of a DC-only block is flat", () => {
    const d = new ASPEEDDecoder();
    for (let i = 0; i < 64; i++) d.qt[0][i] = 65536;
    d.dctCoeff.fill(0);
    d.dctCoeff[0] = 64;
    d.inverseDCT(0, 0);
    const first = d.yuvTile[0];
    for (let i = 1; i < 64; i++) assert.equal(d.yuvTile[i], first, `yuvTile[${i}]=${d.yuvTile[i]} != ${first}`);
});

test("makeIntArray packs little-endian and pads", () => {
    const out = makeIntArray(new Uint8Array([0x01, 0x02, 0x03, 0x04, 0xAA, 0xBB]));
    assert.equal(out.length, 2);
    assert.equal(out[0], 0x04030201);
    assert.equal(out[1], 0x0000BBAA);
});
