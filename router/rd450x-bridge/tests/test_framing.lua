-- test_framing.lua — deterministic tests for the pure-Lua framing modules
-- (ivtp, hid, rfb, ws), validating byte layout against the Go reference.
--
-- Run (on the router, Lua 5.1):  lua tests/test_framing.lua
local failures = 0
local function check(name, cond, detail)
  if cond then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (" — " .. detail) or ""))
  end
end
local function eq(name, got, want)
  check(name, got == want, string.format("got=%s want=%s", tostring(got), tostring(want)))
end

package.path = "./lua/?.lua;" .. package.path
local ivtp = require "rd450x.ivtp"
local hid  = require "rd450x.hid"
local rfb  = require "rd450x.rfb"
local ws   = require "rd450x.ws"

local function byte(s, i) return string.byte(s, i) end

-- ---------------------------------------------------------------- IVTP
do
  local h = ivtp.marshal(1, 41, 0)
  eq("ivtp.marshal type=1 size=41", h, string.char(1, 0, 41, 0, 0, 0, 0, 0))
  local t, s, st = ivtp.parseHeader(h)
  eq("ivtp.parseHeader type", t, 1)
  eq("ivtp.parseHeader size", s, 41)
  eq("ivtp.parseHeader status", st, 0)

  local pkt = ivtp.buildValidatePacket("TOKEN", "1.2.3.4", "albert", "aa-bb-cc")
  eq("validate packet length", #pkt, 8 + ivtp.VideoPacketSize)
  local t2, s2 = ivtp.parseHeader(pkt)
  eq("validate type", t2, ivtp.opValidateVideo)
  eq("validate size", s2, ivtp.VideoPacketSize)
  eq("validate body[0] token-type", byte(pkt, 9), 0)
  eq("validate token field", pkt:sub(10, 10 + 4), "TOKEN")
  eq("validate ip field", pkt:sub(139, 139 + 6), "1.2.3.4")
  eq("validate user field", pkt:sub(204, 204 + 5), "albert")
  eq("validate mac field", pkt:sub(333, 333 + 7), "aa-bb-cc")
end

-- ----------------------------------------------------------------- HID
do
  local function checksumOK(name, pkt, payloadLen)
    -- checksum invariant: sum over payload bytes 1..32 (IUSB header, not dataLen) == 0
    local sum = 0
    for i = 9, 9 + 31 do sum = (sum + byte(pkt, i)) % 256 end
    check(name .. " checksum", sum == 0, "sum=" .. sum)
    local t, s = ivtp.parseHeader(pkt)
    eq(name .. " type", t, ivtp.opHIDPkt)
    eq(name .. " size", s, payloadLen)
  end

  local k = hid.keyboardReport({ 0, 0, 0x04, 0, 0, 0, 0, 0 })
  eq("keyboard packet length", #k, 49)
  eq("keyboard signature", k:sub(9, 16), "IUSB    ")
  eq("keyboard major", byte(k, 17), 1)
  eq("keyboard hdrsize", byte(k, 19), 32)
  eq("keyboard reportField", byte(k, 21), 9)
  eq("keyboard device", byte(k, 26), 48)
  eq("keyboard proto", byte(k, 27), 16)
  eq("keyboard direction", byte(k, 28), 0x80)
  eq("keyboard ifnum", byte(k, 30), 0)
  eq("keyboard dataLen", byte(k, 41), 8)
  eq("keyboard report[3] usage", byte(k, 44), 0x04) -- 'a'
  checksumOK("keyboard", k, 41)

  local m = hid.mouseAbsReport(1, 1000, 2000, 0)
  eq("mouse packet length", #m, 47)
  eq("mouse reportField", byte(m, 21), 7)
  eq("mouse device", byte(m, 26), 49)
  eq("mouse proto", byte(m, 27), 32)
  eq("mouse ifnum", byte(m, 30), 1)
  eq("mouse dataLen", byte(m, 41), 6)
  eq("mouse btn", byte(m, 42), 1)
  eq("mouse x lo", byte(m, 43), 1000 % 256)
  eq("mouse x hi", byte(m, 44), math.floor(1000 / 256))
  eq("mouse y lo", byte(m, 45), 2000 % 256)
  eq("mouse y hi", byte(m, 46), math.floor(2000 / 256))
  checksumOK("mouse", m, 39)

  -- seq increments across reports (keyboard and mouse share one counter)
  local k2 = hid.keyboardReport({ 0, 0, 0x04, 0, 0, 0, 0, 0 })
  eq("seq k", byte(k, 33), 0)
  eq("seq m", byte(m, 33), 1)
  eq("seq k2", byte(k2, 33), 2)
end

-- ----------------------------------------------------------------- RFB
do
  local si = rfb.serverInit(1024, 768, "RD450X KVM")
  eq("serverInit length", #si, 24 + 10)
  eq("serverInit width", string.byte(si, 1) * 256 + string.byte(si, 2), 1024)
  eq("serverInit height", string.byte(si, 3) * 256 + string.byte(si, 4), 768)
  eq("serverInit bpp", byte(si, 5), 32)
  eq("serverInit depth", byte(si, 6), 24)
  eq("serverInit endian", byte(si, 7), 0)
  eq("serverInit truecolor", byte(si, 8), 1)
  eq("serverInit name", si:sub(25), "RD450X KVM")

  local ru = rfb.rawUpdate(1, 1, "\1\2\3\4")
  eq("rawUpdate length", #ru, 16 + 4)
  eq("rawUpdate type", byte(ru, 1), 0)
  eq("rawUpdate numrects", byte(ru, 4), 1)
  eq("rawUpdate pix", ru:sub(17), "\1\2\3\4")

  local fr = "\5\6\7\8"
  local au = rfb.aspeedUpdate(1024, 768, { fr }, true)
  eq("aspeedUpdate length", #au, 24 + 4 + 4)
  eq("aspeedUpdate numrects", byte(au, 4), 1)
  eq("aspeedUpdate w", byte(au, 9) * 256 + byte(au, 10), 1024)
  eq("aspeedUpdate h", byte(au, 11) * 256 + byte(au, 12), 768)
  eq("aspeedUpdate enc", byte(au, 13) * 16777216 + byte(au, 14) * 65536
    + byte(au, 15) * 256 + byte(au, 16), rfb.encASPEED)
  eq("aspeedUpdate reset", byte(au, 24), 1)
  eq("aspeedUpdate frame", au:sub(29), fr)

  -- parse roundtrip: KeyEvent (type 4, down, keysym 0x61)
  local ke = string.char(4, 1, 0, 0) .. string.char(0, 0, 0, 0x61)
  local n, msg = rfb.parseMessage(ke)
  eq("parse keyevent", n and msg.keysym, 0x61)

  -- SetEncodings (type 2, 2 encodings: -223, 0x52443458)
  local se = string.char(2, 0, 0, 2)
    .. string.char(0xff, 0xff, 0xff, 0x21)
    .. string.char(0x52, 0x44, 0x34, 0x58)
  local n2, m2 = rfb.parseMessage(se)
  eq("parse setencodings n", n2 and #m2.encodings, 2)
  eq("parse setencodings[1]", m2 and m2.encodings[1], -223)
  eq("parse setencodings[2]", m2 and m2.encodings[2], rfb.encASPEED)
end

-- ----------------------------------------------------------------- WS
do
  local f = ws.encode("hello", ws.opText)
  eq("ws.encode text", f, string.char(0x81, 5) .. "hello")

  -- roundtrip: decode a masked frame with zero mask (identity)
  local mf = string.char(0x81, 0x80 + 5) .. string.char(0, 0, 0, 0) .. "hello"
  local n, op, payload = ws.decode(mf)
  eq("ws.decode masked", payload, "hello")
  eq("ws.decode opcode", op, ws.opText)
  eq("ws.decode consumed", n, #mf)

  -- non-zero mask: "hi" ^ {1,2,3,4}
  local mf2 = string.char(0x81, 0x82) .. string.char(1, 2, 3, 4)
    .. string.char(0x69, 0x6B)
  local n2, op2, p2 = ws.decode(mf2)
  eq("ws.decode nonzero mask", p2, "hi")

  -- unmasked client frame must be rejected
  local bad = string.char(0x81, 5) .. "hello"
  local ok, err = ws.decode(bad)
  check("ws.decode rejects unmasked", ok == false, tostring(err))
end

-- ----------------------------------------------------------------- SHA-1 + handshake
do
  local sha1 = require "rd450x.sha1"
  local function hex(s)
    return (s:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
  end
  eq("sha1 empty", sha1.hex(""), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
  eq("sha1 abc", sha1.hex("abc"), "a9993e364706816aba3e25717850c26c9cd0d89d")
  eq("sha1 rfc6455", ws.handshakeAccept("dGhlIHNhbXBsZSBub25jZQ=="),
    "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  -- HMAC-SHA1, RFC 2202 test vectors
  eq("hmac rfc2202 #1", hex(sha1.hmac("Hi There", string.rep("\11", 20))),
    "b617318655057264e28bc0b6fb378c8ef146be00")
  eq("hmac rfc2202 #2", hex(sha1.hmac("what do ya want for nothing?", "Jefe")),
    "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79")
end

-- ----------------------------------------------------------------- summary
if failures == 0 then
  print("\nALL PASS")
else
  print(string.format("\n%d FAILURE(S)", failures))
  os.exit(1)
end
