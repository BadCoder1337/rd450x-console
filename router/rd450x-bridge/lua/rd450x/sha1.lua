-- sha1.lua — pure-Lua SHA-1 (Lua 5.1, no bitops). Needed for the WebSocket
-- handshake (Sec-WebSocket-Accept). No SHA-1 module ships on this router
-- (luasec is built without digest; nixio has no crypto), and shelling out to
-- `openssl dgst` would need temp files/escaping — more fragile than this small,
-- self-contained, testable implementation. Runs once per browser connection.
local M = {}

local MOD = 0x100000000 -- 2^32

-- 32-bit bitops over exact integers (< 2^53)
local function band(a, b)
  local r, v = 0, 1
  while a > 0 and b > 0 do
    if a % 2 == 1 and b % 2 == 1 then r = r + v end
    v = v * 2; a = math.floor(a / 2); b = math.floor(b / 2)
  end
  return r
end
local function bor(a, b)
  local r, v = 0, 1
  while a > 0 or b > 0 do
    if a % 2 == 1 or b % 2 == 1 then r = r + v end
    v = v * 2; a = math.floor(a / 2); b = math.floor(b / 2)
  end
  return r
end
local function bxor(a, b)
  local r, v = 0, 1
  while a > 0 or b > 0 do
    if (a % 2 == 1) ~= (b % 2 == 1) then r = r + v end
    v = v * 2; a = math.floor(a / 2); b = math.floor(b / 2)
  end
  return r
end
local function bnot(a) return 0xFFFFFFFF - a end

-- left shift mod 2^32, exact: only the low (32-n) bits survive, so the product
-- (a % 2^(32-n)) * 2^n < 2^32 stays exact in a double.
local function lshift(a, n)
  if n == 0 then return a end
  return (a % (2 ^ (32 - n))) * (2 ^ n)
end
local function rshift(a, n) return math.floor(a / (2 ^ n)) end
local function rol(a, n) return bor(lshift(a, n), rshift(a, 32 - n)) end

-- hex digest (lowercase) for testing/debugging
function M.hex(data)
  local d = M.binary(data)
  local out = {}
  for i = 1, #d do out[i] = string.format("%02x", string.byte(d, i)) end
  return table.concat(out)
end

-- binary returns the 20-byte digest
function M.binary(data)
  local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0

  -- preprocess: 0x80 pad, zero pad to 56 (mod 64), 64-bit big-endian bit length
  local ml = #data * 8
  data = data .. "\128"
  data = data .. string.rep("\0", (56 - #data % 64) % 64)
  data = data .. string.char(math.floor(ml / 2^56) % 256, math.floor(ml / 2^48) % 256,
    math.floor(ml / 2^40) % 256, math.floor(ml / 2^32) % 256,
    math.floor(ml / 2^24) % 256, math.floor(ml / 2^16) % 256,
    math.floor(ml / 2^8) % 256, ml % 256)

  local w = {}
  for off = 1, #data, 64 do
    local chunk = data:sub(off, off + 63)
    for i = 1, 16 do
      local o = (i - 1) * 4 + 1
      w[i] = string.byte(chunk, o) * 16777216 + string.byte(chunk, o + 1) * 65536
        + string.byte(chunk, o + 2) * 256 + string.byte(chunk, o + 3)
    end
    for i = 17, 80 do
      w[i] = rol(bxor(bxor(bxor(w[i - 3], w[i - 8]), w[i - 14]), w[i - 16]), 1)
    end

    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 1, 80 do
      local f, k
      if i <= 20 then
        f = bor(band(b, c), band(bnot(b), d)); k = 0x5A827999
      elseif i <= 40 then
        f = bxor(bxor(b, c), d); k = 0x6ED9EBA1
      elseif i <= 60 then
        f = bor(band(b, c), bor(band(b, d), band(c, d))); k = 0x8F1BBCDC
      else
        f = bxor(bxor(b, c), d); k = 0xCA62C1D6
      end
      local tmp = (rol(a, 5) + f + e + k + w[i]) % MOD
      e = d; d = c; c = rol(b, 30); b = a; a = tmp
    end
    h0 = (h0 + a) % MOD; h1 = (h1 + b) % MOD; h2 = (h2 + c) % MOD
    h3 = (h3 + d) % MOD; h4 = (h4 + e) % MOD
  end

  local function be32(v)
    return string.char(math.floor(v / 2^24) % 256, math.floor(v / 2^16) % 256,
      math.floor(v / 2^8) % 256, v % 256)
  end
  return be32(h0) .. be32(h1) .. be32(h2) .. be32(h3) .. be32(h4)
end

-- hmac returns the HMAC-SHA1 (20-byte binary) of data under key (RFC 2104).
function M.hmac(data, key)
  if #key > 64 then key = M.binary(key) end
  if #key < 64 then key = key .. string.rep("\0", 64 - #key) end
  local function pad(p)
    local out = {}
    for i = 1, 64 do out[i] = string.char(bxor(string.byte(key, i), p)) end
    return table.concat(out)
  end
  local inner = M.binary(pad(0x36) .. data)
  return M.binary(pad(0x5c) .. inner)
end

-- hmac96 returns the first 12 bytes (96 bits) of the HMAC-SHA1, as used by the
-- IPMI HMAC-SHA1-96 integrity algorithm.
function M.hmac96(data, key) return M.hmac(data, key):sub(1, 12) end

return M
