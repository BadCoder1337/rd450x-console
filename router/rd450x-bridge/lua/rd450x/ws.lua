-- ws.lua — WebSocket (RFC6455) framing for the noVNC "binary" subprotocol.
-- Server frames are never masked; client frames must be masked.
local M = {}

M.opText   = 0x1
M.opBinary = 0x2
M.opClose  = 0x8
M.opPing   = 0x9
M.opPong   = 0xA

local function pu16(v) return string.char(math.floor(v / 256) % 256, v % 256) end
local function pu64(v)
  return string.char(0, 0, 0, 0,
    math.floor(v / 16777216) % 256, math.floor(v / 65536) % 256,
    math.floor(v / 256) % 256, v % 256)
end

-- nibble xor table: nib[h*16+l] = h xor l (h,l in 0..15)
local nib = {}
for h = 0, 15 do
  for l = 0, 15 do
    local x = 0
    for bit = 0, 3 do
      local mask = 2 ^ bit
      if (h % (mask * 2) >= mask) ~= (l % (mask * 2) >= mask) then
        x = x + mask
      end
    end
    nib[h * 16 + l] = x
  end
end

local function bxor(a, b)
  return nib[math.floor(a / 16) * 16 + math.floor(b / 16)] * 16
    + nib[(a % 16) * 16 + (b % 16)]
end

-- encode builds one server→client frame (FIN=1, unmasked).
function M.encode(data, opcode)
  opcode = opcode or M.opBinary
  local hdr = string.char(0x80 + opcode)
  local n = #data
  if n < 126 then
    hdr = hdr .. string.char(n)
  elseif n < 65536 then
    hdr = hdr .. string.char(126) .. pu16(n)
  else
    hdr = hdr .. string.char(127) .. pu64(n)
  end
  return hdr .. data
end

-- decode parses one client→server frame from s. Returns:
--   nil                  — need more bytes
--   consumed, opcode, payload
--   false, err           — protocol error
function M.decode(s)
  if #s < 2 then return nil end
  local b0 = string.byte(s, 1)
  local b1 = string.byte(s, 2)
  local opcode = b0 % 16
  local masked = b1 >= 128
  local len = b1 % 128
  local off = 3
  if len == 126 then
    if #s < 4 then return nil end
    len = string.byte(s, 3) * 256 + string.byte(s, 4)
    off = 5
  elseif len == 127 then
    if #s < 10 then return nil end
    if string.byte(s, 3) ~= 0 or string.byte(s, 4) ~= 0 then
      return false, "frame too large"
    end
    len = string.byte(s, 5) * 16777216 + string.byte(s, 6) * 65536
      + string.byte(s, 7) * 256 + string.byte(s, 8)
    off = 11
  end
  if not masked then return false, "client frame not masked" end
  if #s < off + 4 then return nil end
  local k1, k2, k3, k4 = string.byte(s, off), string.byte(s, off + 1),
    string.byte(s, off + 2), string.byte(s, off + 3)
  off = off + 4
  if #s < off + len - 1 then return nil end
  local payload = s:sub(off, off + len - 1)
  if masked and len > 0 then
    local out = {}
    local keys = { k1, k2, k3, k4 }
    for i = 1, len do
      out[i] = string.char(bxor(string.byte(payload, i), keys[(i - 1) % 4 + 1]))
    end
    payload = table.concat(out)
  end
  return off + len - 1, opcode, payload
end

-- encodeClient builds a client→server frame (masked — RFC6455 requires client
-- frames be masked). Used by the test client.
function M.encodeClient(data, opcode, maskKey)
  opcode = opcode or M.opBinary
  local n = #data
  local hdr = string.char(0x80 + opcode)
  if n < 126 then
    hdr = hdr .. string.char(0x80 + n)
  elseif n < 65536 then
    hdr = hdr .. string.char(0x80 + 126) .. pu16(n)
  else
    hdr = hdr .. string.char(0x80 + 127) .. pu64(n)
  end
  maskKey = maskKey or { 0x11, 0x22, 0x33, 0x44 }
  local masked = {}
  for i = 1, n do
    masked[i] = string.char(bxor(string.byte(data, i), maskKey[(i - 1) % 4 + 1]))
  end
  return hdr .. string.char(maskKey[1], maskKey[2], maskKey[3], maskKey[4])
    .. table.concat(masked)
end

-- decodeServer parses a server→client frame (unmasked). Returns
-- consumed, opcode, payload (or nil if incomplete, false+err on protocol error).
function M.decodeServer(s)
  if #s < 2 then return nil end
  local b0, b1 = string.byte(s, 1), string.byte(s, 2)
  local opcode, masked = b0 % 16, b1 >= 128
  local len, off = b1 % 128, 3
  if len == 126 then
    if #s < 4 then return nil end
    len = string.byte(s, 3) * 256 + string.byte(s, 4); off = 5
  elseif len == 127 then
    if #s < 10 then return nil end
    len = string.byte(s, 5) * 16777216 + string.byte(s, 6) * 65536
      + string.byte(s, 7) * 256 + string.byte(s, 8); off = 11
  end
  if masked then return false, "server frame masked" end
  if #s < off + len - 1 then return nil end
  return off + len - 1, opcode, s:sub(off, off + len - 1)
end

-- handshakeAccept computes the Sec-WebSocket-Accept value for a client key.
-- Uses the pure-Lua SHA-1 (rd450x.sha1) and luasocket's mime for base64.
function M.handshakeAccept(key)
  local sha1 = require "rd450x.sha1"
  local okMime, mime = pcall(require, "mime")
  if not okMime then
    return nil, "mime unavailable for WebSocket handshake"
  end
  local digest = sha1.binary(key .. "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
  return (mime.b64(digest):gsub("%s+", ""))
end

return M
