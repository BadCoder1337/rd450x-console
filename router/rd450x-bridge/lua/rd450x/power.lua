-- power.lua — chassis power control over IPMI 2.0 RMCP+ (UDP 623).
--
-- Clean-room port of the go-ipmi RMCP+ session-activation flow used by the Go
-- binary (github.com/bougou/go-ipmi), restricted to what the toolbar needs:
-- Get Channel Authentication Capabilities → Open Session → RAKP 1–4 →
-- Set Session Privilege Level → Chassis Control / Get Chassis Status.
--
-- Uses cipher suite 2 (RAKP-HMAC-SHA1 + HMAC-SHA1-96 integrity + NO
-- confidentiality) so no AES is needed — the payload is integrity-protected but
-- sent in the clear. A fresh one-shot session is opened per command (mirrors the
-- Go Controller, which holds no session).
local M = {}

local socket = require "socket"
local sha1   = require "rd450x.sha1"

-- ---- constants -----------------------------------------------------------
local RMCP_VER        = 0x06
local AUTH_RMCPPLUS   = 0x06
local PT_IPMI            = 0x00
local PT_OPEN_SESSION    = 0x10
local PT_OPEN_SESSION_RESP = 0x11
local PT_RAKP1           = 0x12
local PT_RAKP2        = 0x13
local PT_RAKP3        = 0x14
local PT_RAKP4        = 0x15

-- cipher suite 2
local AUTH_HMAC_SHA1      = 0x01
local INTEG_HMAC_SHA1_96  = 0x01
local CRYPT_NONE          = 0x00

local NETFN_CHASSIS_REQ = 0x00
local NETFN_APP_REQ     = 0x06
local CMD_GET_CHANNEL_AUTH = 0x38
local CMD_SET_PRIVILEGE    = 0x3b
local CMD_GET_CHASSIS_STATUS = 0x01
local CMD_CHASSIS_CONTROL    = 0x02

local PRIV_ADMIN  = 0x04
local CHANNEL_SELF = 0x0e
local BMC_SA  = 0x20
local RC_SWID = 0x81

-- chassis control actions (IPMI 28.3)
M.control = {
  off    = 0x00, -- PowerDown
  on     = 0x01, -- PowerUp
  cycle  = 0x02, -- PowerCycle
  reset  = 0x03, -- HardReset
  acpi   = 0x05, -- SoftShutdown
}

-- ---- byte helpers --------------------------------------------------------
local function u8(v) return string.char(v % 256) end
local function u16le(v) return string.char(v % 256, math.floor(v / 256) % 256) end
local function u32le(v)
  return string.char(v % 256, math.floor(v / 256) % 256,
    math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end
local function rd_u8(s, o) return string.byte(s, o) end
local function rd_u16le(s, o) return string.byte(s, o) + string.byte(s, o + 1) * 256 end
local function rd_u32le(s, o)
  return string.byte(s, o) + string.byte(s, o + 1) * 256
    + string.byte(s, o + 2) * 65536 + string.byte(s, o + 3) * 16777216
end
local function padBytes(s, n)
  if #s >= n then return s:sub(1, n) end
  return s .. string.rep("\0", n - #s)
end

local function rand16()
  local f = io.open("/dev/urandom", "rb")
  if not f then return string.rep("\0", 16) end
  local b = f:read(16)
  f:close()
  return b
end

-- ---- IPMI message framing -------------------------------------------------
-- ipmiRequest builds an IPMI request payload (with the two 8-bit checksums).
local function ipmiRequest(netfn, cmd, data, seq)
  data = data or ""
  local respAddr = BMC_SA
  local netfnByte = (netfn * 4) % 256 -- netFn<<2 | rsLUN(0)
  local reqAddr = RC_SWID
  local seqByte = (seq * 4) % 256    -- rqSeq<<2 | rqLUN(0)

  local cs1 = (256 - (respAddr + netfnByte) % 256) % 256
  local sum = (reqAddr + seqByte + cmd) % 256
  for i = 1, #data do sum = (sum + string.byte(data, i)) % 256 end
  local cs2 = (256 - sum) % 256

  return u8(respAddr) .. u8(netfnByte) .. u8(cs1)
    .. u8(reqAddr) .. u8(seqByte) .. u8(cmd) .. data .. u8(cs2)
end

-- parseIPMIResponse splits a response payload; returns completionCode, data
-- (or nil plus an error on malformed input).
local function parseIPMIResponse(p)
  if #p < 7 then return nil, nil, "short ipmi response" end
  local cc = string.byte(p, 7)
  if #p == 7 then return cc, "" end
  return cc, p:sub(8, -2) -- drop trailing checksum2
end

-- ---- RMCP+ session framing ------------------------------------------------
-- session20 wraps a payload in the 12-byte RMCP+ session header, appending the
-- integrity trailer (HMAC-SHA1-96) when authenticated. For cipher suite 2 the
-- payload is never encrypted (confidentiality = NONE).
local function session20(typ, payload, sessionID, seq, authenticated, k1)
  local ptByte = typ
  if authenticated then ptByte = ptByte + 0x40 end
  local hdr = u8(AUTH_RMCPPLUS) .. u8(ptByte) .. u32le(sessionID) .. u32le(seq) .. u16le(#payload)
  if not authenticated then return hdr .. payload end

  local padLen = (4 - (#hdr + #payload + 2) % 4) % 4
  local pad = string.rep(string.char(0xff), padLen)
  local input = hdr .. payload .. pad .. u8(padLen) .. u8(0x07)
  return input .. sha1.hmac96(input, k1)
end

local function rmcpPacket(typ, payload, sessionID, seq, authenticated, k1)
  local s20 = session20(typ, payload, sessionID, seq, authenticated, k1)
  return u8(RMCP_VER) .. u8(0) .. u8(0xff) .. u8(0x07) .. s20
end

-- parseSession20 splits an RMCP+ packet into its session header and payload.
-- Returns payloadType, sessionID, sequence, payload (or nil + err).
local function parseSession20(msg)
  if #msg < 16 then return nil, "short rmcp packet" end
  local authType = rd_u8(msg, 5)
  if authType ~= AUTH_RMCPPLUS then return nil, "not RMCP+ (auth " .. authType .. ")" end
  local ptByte = rd_u8(msg, 6)
  local pt = ptByte % 0x40
  local sessionID = rd_u32le(msg, 7)
  local seq = rd_u32le(msg, 11)
  local plen = rd_u16le(msg, 15)
  if #msg < 16 + plen then return nil, "truncated payload" end
  return pt, sessionID, seq, msg:sub(17, 16 + plen)
end

-- ---- key derivation (IPMI 13.31 / 13.32) ----------------------------------
local CONST_1 = string.rep("\1", 20)
local CONST_2 = string.rep("\2", 20)

-- computeSIK derives the session integrity key from the RAKP exchange.
local function computeSIK(password, consoleRand, bmcRand, role, username)
  local key = padBytes(password, 20)
  local input = consoleRand .. bmcRand .. u8(role) .. u8(#username) .. username
  return sha1.hmac(input, key)
end

-- rakp2AuthCode verifies the BMC's RAKP Message 2 key-exchange auth code.
local function rakp2AuthCode(password, consoleSID, bmcSID, consoleRand, bmcRand, bmcGUID, role, username)
  local input = u32le(consoleSID) .. u32le(bmcSID) .. consoleRand .. bmcRand .. bmcGUID
    .. u8(role) .. u8(#username) .. username
  return sha1.hmac(input, padBytes(password, 20)):sub(1, 20)
end

-- rakp3AuthCode builds the RAKP Message 3 key-exchange auth code.
local function rakp3AuthCode(password, bmcRand, consoleSID, role, username)
  local input = bmcRand .. u32le(consoleSID) .. u8(role) .. u8(#username) .. username
  return sha1.hmac(input, padBytes(password, 20)):sub(1, 20)
end

-- rakp4Integrity verifies the RAKP Message 4 integrity check value.
local function rakp4Integrity(sik, consoleRand, bmcSID, bmcGUID)
  local input = consoleRand .. u32le(bmcSID) .. bmcGUID
  return sha1.hmac(input, sik):sub(1, 12)
end

-- ---- session client -------------------------------------------------------
local Session = {}
Session.__index = Session

local function exchange(udp, packet)
  udp:send(packet)
  local resp, err = udp:receive()
  if not resp then return nil, "udp receive: " .. tostring(err) end
  return resp
end

-- connect performs the full RMCP+ session activation and returns a Session, or
-- nil plus an error. The session holds the negotiated keys for authenticated
-- commands.
function M.connect(host, port, user, password)
  port = port or 623
  local udp = socket.udp()
  udp:settimeout(5)
  local ok, err = udp:setpeername(host, port)
  if not ok then return nil, "udp setpeername: " .. tostring(err) end

  -- 1. Get Channel Authentication Capabilities (unauthenticated IPMI)
  local s = { udp = udp, user = user, password = password, ipmiSeq = 1, sessionSeq = 0 }
  setmetatable(s, Session)

  local req = ipmiRequest(NETFN_APP_REQ, CMD_GET_CHANNEL_AUTH,
    u8(CHANNEL_SELF + 0x80) .. u8(PRIV_ADMIN), s.ipmiSeq)
  s.ipmiSeq = s.ipmiSeq + 1
  local pkt = rmcpPacket(PT_IPMI, req, 0, 0, false)
  local resp = exchange(udp, pkt)
  if not resp then return nil, err end
  local pt, sid, seq, payload = parseSession20(resp)
  if pt ~= PT_IPMI then
    local hex = (resp:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
    return nil, "get channel auth: not IPMI (pt " .. tostring(pt) .. ") len=" .. #resp .. " hex=" .. hex
  end
  local cc, data = parseIPMIResponse(payload)
  if cc ~= 0 then return nil, "get channel auth: completion " .. cc end
  -- extended capabilities = data[4] (1-based); bit1 = IPMI v2.0 supported
  if #data < 4 or (string.byte(data, 4) % 4) < 2 then
    return nil, "BMC does not support IPMI v2.0/RMCP+"
  end

  -- 2. Open Session (cipher suite 2)
  local consoleSID = 0xa0a1a2a3
  local function algPayload(typ, alg)
    return u8(typ) .. u8(0) .. u8(0) .. u8(8) .. u8(alg) .. u8(0) .. u8(0) .. u8(0)
  end
  local openReq = u8(0) .. u8(0) .. u8(0) .. u8(0) .. u32le(consoleSID)
    .. algPayload(0x00, AUTH_HMAC_SHA1)
    .. algPayload(0x01, INTEG_HMAC_SHA1_96)
    .. algPayload(0x02, CRYPT_NONE)
  pkt = rmcpPacket(PT_OPEN_SESSION, openReq, 0, 0, false)
  resp = exchange(udp, pkt)
  if not resp then return nil, "open session: " .. tostring(err) end
  pt, sid, seq, payload = parseSession20(resp)
  if pt ~= PT_OPEN_SESSION_RESP then return nil, "open session: unexpected payload type " .. tostring(pt) end
  local status = rd_u8(payload, 2)
  if status ~= 0 then return nil, "open session: RMCP status " .. status end
  local bmcSID = rd_u32le(payload, 9)

  -- 3. RAKP Message 1
  local consoleRand = rand16()
  local role = PRIV_ADMIN + 0x10 -- Administrator + NameOnlyLookup
  local rakp1 = u8(0) .. u8(0) .. u8(0) .. u8(0) .. u32le(bmcSID)
    .. consoleRand .. u8(role) .. u8(0) .. u8(0) .. u8(#user) .. user
  pkt = rmcpPacket(PT_RAKP1, rakp1, 0, 0, false)
  resp = exchange(udp, pkt)
  if not resp then return nil, "rakp1: " .. tostring(err) end
  pt, sid, seq, payload = parseSession20(resp)
  if pt ~= PT_RAKP2 then return nil, "rakp1: expected RAKP2, got " .. tostring(pt) end
  status = rd_u8(payload, 2)
  if status ~= 0 then return nil, "rakp2: RMCP status " .. status end
  local bmcRand = payload:sub(9, 24)
  local bmcGUID = payload:sub(25, 40)
  local rakp2code = payload:sub(41, 60)

  local expect2 = rakp2AuthCode(password, consoleSID, bmcSID, consoleRand, bmcRand, bmcGUID, role, user)
  if rakp2code ~= expect2 then
    return nil, "rakp2 auth code mismatch (wrong password?)"
  end

  -- 4. Derive keys, send RAKP Message 3
  local sik = computeSIK(password, consoleRand, bmcRand, role, user)
  local k1 = sha1.hmac(CONST_1, sik)
  local k2 = sha1.hmac(CONST_2, sik)

  local rakp3code = rakp3AuthCode(password, bmcRand, consoleSID, role, user)
  local rakp3 = u8(0) .. u8(0) .. u8(0) .. u8(0) .. u32le(bmcSID) .. rakp3code
  pkt = rmcpPacket(PT_RAKP3, rakp3, 0, 0, false)
  resp = exchange(udp, pkt)
  if not resp then return nil, "rakp3: " .. tostring(err) end
  pt, sid, seq, payload = parseSession20(resp)
  if pt ~= PT_RAKP4 then return nil, "rakp3: expected RAKP4, got " .. tostring(pt) end
  status = rd_u8(payload, 2)
  if status ~= 0 then return nil, "rakp4: RMCP status " .. status end
  local icv = payload:sub(9, 20)
  local expect4 = rakp4Integrity(sik, consoleRand, bmcSID, bmcGUID)
  if icv ~= expect4 then return nil, "rakp4 integrity check failed" end

  s.bmcSID = bmcSID
  s.sik, s.k1, s.k2 = sik, k1, k2

  -- 5. Set Session Privilege Level (first authenticated command)
  local ok5, err5 = s:sendIPMI(NETFN_APP_REQ, CMD_SET_PRIVILEGE, u8(PRIV_ADMIN))
  if not ok5 then return nil, "set privilege: " .. tostring(err5) end

  return s, nil
end

-- sendIPMI sends one authenticated IPMI command and returns its completion
-- code + data, or nil + error.
function Session:sendIPMI(netfn, cmd, data)
  local req = ipmiRequest(netfn, cmd, data, self.ipmiSeq)
  self.ipmiSeq = self.ipmiSeq + 1
  self.sessionSeq = self.sessionSeq + 1
  local pkt = rmcpPacket(PT_IPMI, req, self.bmcSID, self.sessionSeq, true, self.k1)
  local resp, err = exchange(self.udp, pkt)
  if not resp then return nil, err end
  local pt, sid, seq, payload = parseSession20(resp)
  if pt ~= PT_IPMI then return nil, "not an IPMI response" end
  local cc, data2 = parseIPMIResponse(payload)
  if cc ~= 0 then return nil, "IPMI completion code " .. cc end
  return cc, data2
end

function Session:close()
  pcall(function() self.udp:close() end)
end

-- ---- public API -----------------------------------------------------------
-- perform executes one power action, opening a fresh session.
function M.perform(host, port, user, password, action)
  local ctrl = M.control[action]
  if not ctrl then return nil, "unknown power action " .. tostring(action) end
  local s, err = M.connect(host, port, user, password)
  if not s then return nil, err end
  local ok, e2 = s:sendIPMI(NETFN_CHASSIS_REQ, CMD_CHASSIS_CONTROL, u8(ctrl))
  s:close()
  if not ok then return nil, e2 end
  return true
end

-- status reports whether the host is currently powered on.
function M.status(host, port, user, password)
  local s, err = M.connect(host, port, user, password)
  if not s then return nil, err end
  local cc, data = s:sendIPMI(NETFN_CHASSIS_REQ, CMD_GET_CHASSIS_STATUS, "")
  s:close()
  if cc == nil then return nil, data end
  if #data < 1 then return nil, "short chassis status" end
  return (string.byte(data, 1) % 2) == 1 -- bit0 = PowerIsOn
end

return M
