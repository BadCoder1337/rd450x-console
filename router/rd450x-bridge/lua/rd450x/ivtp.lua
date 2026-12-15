-- ivtp.lua — IVTP packet framing (clean-room port of internal/kvm/ivtp.go and
-- the validate-packet builder in internal/kvm/session.go).
--
-- Wire format (little-endian), 8-byte fixed header:
--   type   uint16  (offset 0)
--   size   uint32  (offset 2) — payload bytes following the header
--   status uint16  (offset 6)
local M = {}

M.HeaderSize = 8

-- IVTP opcodes (the subset the client uses). See docs/kvm-protocol.md.
M.opHIDPkt             = 1
M.opSetBandwidth       = 2
M.opSetFPS             = 3
M.opPauseRedirection   = 4
M.opRefreshVideo       = 5
M.opResumeRedirection  = 6
M.opSetCompression     = 7
M.opStopSession        = 8
M.opBlankScreen        = 9
M.opEnableEncryption   = 12
M.opDisableEncryption  = 13
M.opEncryptionStatus   = 14
M.opInitialEncryption  = 15
M.opValidateVideo      = 18
M.opValidateVideoResp  = 19
M.opGetKeybdLED        = 20
M.opSessionAccepted    = 23
M.opMediaState         = 24
M.opVideoFragment      = 25
M.opSetMouseMode       = 28
M.opPowerStatus        = 34
M.opPowerControl       = 35
M.opGetUserMacro       = 40
M.opKeepAlive          = 57
M.opConnectionComplete = 58

-- Fixed body length of a VALIDATE_VIDEO_SESSION packet.
M.VideoPacketSize = 373

-- little-endian readers (s is a string, off is 1-based)
local function u16(s, off)
  return string.byte(s, off) + string.byte(s, off + 1) * 256
end
local function u32(s, off)
  return string.byte(s, off)
    + string.byte(s, off + 1) * 256
    + string.byte(s, off + 2) * 65536
    + string.byte(s, off + 3) * 16777216
end

-- little-endian writers
local function pu16(v)
  return string.char(v % 256, math.floor(v / 256) % 256)
end
local function pu32(v)
  return string.char(v % 256,
    math.floor(v / 256) % 256,
    math.floor(v / 65536) % 256,
    math.floor(v / 16777216) % 256)
end

-- marshal builds an 8-byte IVTP header.
function M.marshal(typ, size, status)
  return pu16(typ) .. pu32(size) .. pu16(status)
end

-- parseHeader reads type/size/status from the first 8 bytes of s.
-- Returns nil plus an error if s is shorter than 8 bytes.
function M.parseHeader(s)
  if #s < M.HeaderSize then
    return nil, "short header"
  end
  return u16(s, 1), u32(s, 3), u16(s, 7)
end

-- putFixed writes s into dst as a fixed-width, zero-padded ASCII field,
-- truncating or zero-filling to exactly #dst bytes.
function M.putFixed(dst, s)
  local n = math.min(#s, #dst)
  local out = s:sub(1, n)
  if n < #dst then
    out = out .. string.rep("\0", #dst - n)
  end
  return out
end

-- buildValidatePacket assembles the IVTP type=18 VALIDATE_VIDEO_SESSION packet:
-- an 8-byte header followed by a 373-byte body of zero-padded fixed-width fields.
--
--   [0]        token type (0 = web session token)
--   [1..129]   session token
--   [130..194] client IP
--   [195..323] client username
--   [324..372] client MAC (aa-bb-cc-...)
function M.buildValidatePacket(token, clientIP, username, mac)
  local tokenField = 130 -- type byte + token
  local ipField    = 65
  local userField  = 129
  local macField   = 49

  local body = string.char(0) -- WEB_SESSION_TOKEN
  body = body .. M.putFixed(string.rep(" ", tokenField - 1), token)
  body = body .. M.putFixed(string.rep(" ", ipField), clientIP)
  body = body .. M.putFixed(string.rep(" ", userField), username)
  body = body .. M.putFixed(string.rep(" ", macField), mac)

  assert(#body == M.VideoPacketSize, "validate body length mismatch: " .. #body)
  return M.marshal(M.opValidateVideo, #body, 0) .. body
end

return M
