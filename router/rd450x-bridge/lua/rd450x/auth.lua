-- auth.lua — signed launch tickets and session cookies for the console.
--
-- LuCI mints a short-lived, single-use HMAC-SHA1 ticket (bound to the console
-- port) in the launch URL; the bridge validates it once, then drops an HttpOnly
-- session cookie that the WebSocket upgrade checks. Both tokens are signed with
-- a per-router secret under /etc/rd450x/auth.secret, generated on first use.
--
-- This closes the hole where the bridge bound 0.0.0.0:$web_port and served the
-- KVM stream (video + HID) to anyone who reached the port: without a valid
-- ticket/cookie, /vnc.html and the /websockify|/control upgrades now 403.
--
-- HMAC-SHA1 (not SHA-256) is used deliberately: it is the only pure-Lua digest
-- this router has (rd450x.sha1), and the tokens live seconds, so 160-bit MACs
-- are far beyond brute force.
local M = {}

local sha1 = require "rd450x.sha1"

local DEFAULT_SECRET = "/etc/rd450x/auth.secret"
local TICKET_TTL = 30 -- seconds a launch URL stays redeemable

local function hexEncode(s)
  return (s:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end

local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local d = f:read("*a")
  f:close()
  return d
end

-- randHex returns nbytes of /dev/urandom as lowercase hex (2*nbytes chars).
local function randHex(nbytes)
  local f = io.open("/dev/urandom", "rb")
  if not f then return nil end
  local b = f:read(nbytes)
  f:close()
  if not b or #b ~= nbytes then return nil end
  return hexEncode(b)
end

-- secret loads the shared signing key, generating it atomically on first use.
-- It always returns the on-disk value, so concurrent first-time generators
-- converge on whichever file won the rename.
function M.secret(path)
  path = path or DEFAULT_SECRET
  local function read()
    local d = readFile(path)
    d = d and d:gsub("%s+", "") or ""
    if #d >= 32 and d:match("^%x+$") then return d end
    return nil
  end

  local s = read()
  if s then return s end

  local hex = randHex(32)
  if hex then
    local tmp = path .. ".tmp." .. tostring(os.time()) .. tostring(math.random(1000000000))
    local w = io.open(tmp, "w")
    if w then
      w:write(hex .. "\n")
      w:close()
      local okP, posix = pcall(require, "posix")
      if okP and posix.chmod then pcall(posix.chmod, tmp, "rw-------") end
      os.rename(tmp, path) -- atomic on the same filesystem
    end
  end

  return read()
end

-- constant-time-ish equality over two equal-length byte strings.
local function eq(a, b)
  if #a ~= #b then return false end
  local diff = 0
  for i = 1, #a do
    if string.byte(a, i) ~= string.byte(b, i) then diff = diff + 1 end
  end
  return diff == 0
end

-- mac returns the 40-hex-char HMAC-SHA1 of msg under the (hex) secret.
local function mac(secret, msg)
  return hexEncode(sha1.hmac(msg, secret))
end

-- sign mints a one-time launch ticket bound to the console port.
-- Returns "nonce.expiry.mac" (mac over "nonce.expiry.port"), or nil.
function M.sign(secret, port)
  local nonce = randHex(8)
  if not nonce then return nil end
  local expiry = tostring(os.time() + TICKET_TTL)
  return nonce .. "." .. expiry .. "." .. mac(secret, nonce .. "." .. expiry .. "." .. tostring(port))
end

-- verify checks a launch ticket: mac, expiry, and port binding.
function M.verify(secret, port, ticket, now)
  if not secret or not ticket then return false end
  local nonce, expiry, m = ticket:match("^(%x+)%.(%d+)%.(%x+)$")
  if not nonce or not expiry or not m then return false end
  local exp = tonumber(expiry)
  if not exp or exp < (now or os.time()) then return false end
  return eq(m, mac(secret, nonce .. "." .. expiry .. "." .. tostring(port)))
end

-- signSession mints the HttpOnly session cookie value "nonce.mac" (mac over
-- "nonce.port"). No expiry: it lives for the browser session and survives page
-- reloads; it is not single-use, so noVNC may reconnect at will.
function M.signSession(secret, port)
  local nonce = randHex(8)
  if not nonce then return nil end
  return nonce .. "." .. mac(secret, nonce .. "." .. tostring(port))
end

-- verifySession checks a session cookie value.
function M.verifySession(secret, port, session)
  if not secret or not session then return false end
  local nonce, m = session:match("^(%x+)%.(%x+)$")
  if not nonce or not m then return false end
  return eq(m, mac(secret, nonce .. "." .. tostring(port)))
end

return M
