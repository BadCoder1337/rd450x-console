-- rfb.lua — minimal RFB 3.8 server framing (clean-room port of internal/rfb/).
-- Only what the console needs: security None, fixed 32-bpp RGBX, Raw or
-- negotiated ASPEED full-frame updates. RFB uses big-endian integers.
local M = {}

-- client→server message types
M.msgSetPixelFormat           = 0
M.msgSetEncodings             = 2
M.msgFramebufferUpdateRequest = 3
M.msgKeyEvent                 = 4
M.msgPointerEvent             = 5
M.msgClientCutText            = 6

-- encDesktopSize pseudo-encoding
M.encDesktopSize = -223

-- Private RD450X encoding ("RD4X"), negotiated through SetEncodings.
M.encASPEED = 0x52443458

-- big-endian helpers
local function pu16(v) return string.char(math.floor(v / 256) % 256, v % 256) end
local function pu32(v)
  return string.char(math.floor(v / 16777216) % 256,
    math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256)
end

-- serverInit returns the ServerInit message: 24-byte header + name.
-- Pixel format: 32 bpp, depth 24, little-endian, true-colour, R=0 G=8 B=16
-- (in-memory bytes [R,G,B,X], matching noVNC's raw decoder expectations).
function M.serverInit(width, height, name)
  local b = pu16(width) .. pu16(height)
    .. string.char(32, 24, 0, 1)      -- bpp, depth, big-endian=0, true-colour=1
    .. pu16(255) .. pu16(255) .. pu16(255)  -- red/green/blue max
    .. string.char(0, 8, 16)          -- red/green/blue shift
    .. string.char(0, 0, 0)           -- padding
    .. pu32(#name)
  return b .. name
end

-- rawUpdate returns one FramebufferUpdate carrying the whole frame as a single
-- Raw-encoded rectangle (pix must be len == w*h*4).
function M.rawUpdate(w, h, pix)
  local hdr = string.char(0, 0)      -- type=0 (FramebufferUpdate) + padding
    .. pu16(1)                        -- number-of-rectangles
    .. pu16(0) .. pu16(0)             -- x, y
    .. pu16(w) .. pu16(h)
    .. pu32(0)                        -- encoding = Raw
  return hdr .. pix
end

-- aspeedUpdate returns one FramebufferUpdate carrying a private-encoding batch
-- of ASPEED frames: 24-byte rect header, then per-frame u32 length + bytes.
function M.aspeedUpdate(w, h, frames, reset)
  local size = 0
  for _, f in ipairs(frames) do size = size + 4 + #f end
  local hdr = string.char(0, 0)      -- type + padding
    .. pu16(1)                        -- number-of-rectangles
    .. pu16(0) .. pu16(0)             -- x, y
    .. pu16(w) .. pu16(h)
    .. pu32(M.encASPEED)
    .. pu32(size)
    .. pu32(reset and 1 or 0)
  local out = { hdr }
  for _, f in ipairs(frames) do
    out[#out + 1] = pu32(#f) .. f
  end
  return table.concat(out)
end

-- desktopSizeUpdate returns a FramebufferUpdate carrying a single DesktopSize
-- pseudo-encoding rect (encoding -223) and no pixel data.
function M.desktopSizeUpdate(w, h)
  return string.char(0, 0) .. pu16(1) .. pu16(0) .. pu16(0) .. pu16(w) .. pu16(h)
    .. pu32(M.encDesktopSize)
end

-- big-endian readers
local function ru16(s, off) return string.byte(s, off) * 256 + string.byte(s, off + 1) end
local function ru32(s, off)
  return string.byte(s, off) * 16777216 + string.byte(s, off + 1) * 65536
    + string.byte(s, off + 2) * 256 + string.byte(s, off + 3)
end

-- parseMessage consumes one complete client message from s (a string buffer).
-- Returns nil when more bytes are needed, or (consumed, msg, args) on success,
-- or (false, err) on a malformed/unknown message.
--   args = { keysym=…, down=… } / { x=…, y=…, buttons=… } / { incremental=… } /
--          { encodings={…} } / { text=… }
function M.parseMessage(s)
  if #s < 1 then return nil end
  local typ = string.byte(s, 1)
  if typ == M.msgSetPixelFormat then
    -- SetPixelFormat = 1 type + 3 padding + 16 pixel-format = 20 bytes. The
    -- server's format is fixed (32bpp RGBX), so the body is ignored but must
    -- still be consumed in full.
    if #s < 20 then return nil end
    return 20, { type = typ }, nil
  elseif typ == M.msgSetEncodings then
    if #s < 4 then return nil end
    local n = ru16(s, 3)
    if #s < 4 + n * 4 then return nil end
    local encs = {}
    for i = 0, n - 1 do
      local v = ru32(s, 5 + i * 4)
      if v >= 0x80000000 then v = v - 0x100000000 end -- int32 (e.g. -223 DesktopSize)
      encs[i + 1] = v
    end
    return 4 + n * 4, { type = typ, encodings = encs }, nil
  elseif typ == M.msgFramebufferUpdateRequest then
    if #s < 10 then return nil end
    return 10, { type = typ, incremental = string.byte(s, 2) ~= 0 }, nil
  elseif typ == M.msgKeyEvent then
    if #s < 8 then return nil end
    return 8, { type = typ, down = string.byte(s, 2) ~= 0, keysym = ru32(s, 5) }, nil
  elseif typ == M.msgPointerEvent then
    if #s < 6 then return nil end
    return 6, { type = typ, buttons = string.byte(s, 2), x = ru16(s, 3), y = ru16(s, 5) }, nil
  elseif typ == M.msgClientCutText then
    if #s < 8 then return nil end
    local n = ru32(s, 5)
    if n > 1048576 then return false, "cut-text too long" end
    if #s < 8 + n then return nil end
    return 8 + n, { type = typ, text = s:sub(9, 8 + n) }, nil
  else
    return false, "unknown client message type " .. typ
  end
end

return M
