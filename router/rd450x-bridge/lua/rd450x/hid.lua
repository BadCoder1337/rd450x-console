-- hid.lua — USB HID keyboard/mouse encoding (clean-room port of
-- internal/kvm/usbhid.go and internal/kvm/hid.go).
--
-- noVNC delivers X11 keysyms; this maps them to USB HID usage codes and emits
-- IVTP type=1 (HID_PKT) packets whose payload is an "IUSB" header followed by
-- the raw USB HID report.
local M = {}

local ivtp = require "rd450x.ivtp"

-- Modifier bitmask layout (matches KeyProcessor.java):
--   MOD_LEFT_CTRL=1  MOD_LEFT_SHIFT=2  MOD_LEFT_ALT=4  MOD_LEFT_WIN=8
--   MOD_RIGHT_CTRL=16 MOD_RIGHT_SHIFT=32 MOD_RIGHT_ALT=64 MOD_RIGHT_WIN=128
local modLeftCtrl   = 0x01
local modLeftShift  = 0x02
local modLeftAlt    = 0x04
local modLeftGUI    = 0x08
local modRightCtrl  = 0x10
local modRightShift = 0x20
local modRightAlt   = 0x40
local modRightGUI   = 0x80

-- modifierKeysym maps a keysym to the USB HID modifier bit it toggles.
local modifierKeysym = {
  [0xffe1] = modLeftShift,  [0xffe2] = modRightShift,
  [0xffe3] = modLeftCtrl,   [0xffe4] = modRightCtrl,
  [0xffe9] = modLeftAlt,    [0xffea] = modRightAlt,
  [0xfe03] = modRightAlt,   -- ISO_Level3_Shift (AltGr)
  [0xffeb] = modLeftGUI,    [0xffec] = modRightGUI,
  [0xffe7] = modLeftGUI,    [0xffe8] = modRightGUI,
}

-- usbUsage maps a non-modifier keysym to its USB HID keyboard usage code.
local usbUsage = {
  -- number row 1..0 → 0x1e..0x27 (shifted variants share the same physical key)
  [string.byte("1")] = 0x1e, [string.byte("2")] = 0x1f, [string.byte("3")] = 0x20,
  [string.byte("4")] = 0x21, [string.byte("5")] = 0x22, [string.byte("6")] = 0x23,
  [string.byte("7")] = 0x24, [string.byte("8")] = 0x25, [string.byte("9")] = 0x26,
  [string.byte("0")] = 0x27,
  [string.byte("!")] = 0x1e, [string.byte("@")] = 0x1f, [string.byte("#")] = 0x20,
  [string.byte("$")] = 0x21, [string.byte("%")] = 0x22, [string.byte("^")] = 0x23,
  [string.byte("&")] = 0x24, [string.byte("*")] = 0x25, [string.byte("(")] = 0x26,
  [string.byte(")")] = 0x27,

  -- editing / whitespace
  [0xff0d] = 0x28, -- Return / Enter
  [0xff1b] = 0x29, -- Escape
  [0xff08] = 0x2a, -- BackSpace
  [0xff09] = 0x2b, -- Tab
  [string.byte(" ")] = 0x2c, -- space

  -- punctuation (unshifted/shifted → same usage)
  [string.byte("-")] = 0x2d, [string.byte("_")] = 0x2d,
  [string.byte("=")] = 0x2e, [string.byte("+")] = 0x2e,
  [string.byte("[")] = 0x2f, [string.byte("{")] = 0x2f,
  [string.byte("]")] = 0x30, [string.byte("}")] = 0x30,
  [string.byte("\\")] = 0x31, [string.byte("|")] = 0x31,
  [string.byte(";")] = 0x33, [string.byte(":")] = 0x33,
  [string.byte("'")] = 0x34, [string.byte('"')] = 0x34,
  [string.byte("`")] = 0x35, [string.byte("~")] = 0x35,
  [string.byte(",")] = 0x36, [string.byte("<")] = 0x36,
  [string.byte(".")] = 0x37, [string.byte(">")] = 0x37,
  [string.byte("/")] = 0x38, [string.byte("?")] = 0x38,

  [0xffe5] = 0x39, -- Caps_Lock

  -- F1..F12 → 0x3a..0x45
  [0xffbe] = 0x3a, [0xffbf] = 0x3b, [0xffc0] = 0x3c, [0xffc1] = 0x3d,
  [0xffc2] = 0x3e, [0xffc3] = 0x3f, [0xffc4] = 0x40, [0xffc5] = 0x41,
  [0xffc6] = 0x42, [0xffc7] = 0x43, [0xffc8] = 0x44, [0xffc9] = 0x45,

  -- system / navigation
  [0xff61] = 0x46, -- Print
  [0xff14] = 0x47, -- Scroll_Lock
  [0xff13] = 0x48, -- Pause
  [0xff63] = 0x49, -- Insert
  [0xff50] = 0x4a, -- Home
  [0xff55] = 0x4b, -- Page Up
  [0xffff] = 0x4c, -- Delete
  [0xff57] = 0x4d, -- End
  [0xff56] = 0x4e, -- Page Down
  [0xff53] = 0x4f, -- Right
  [0xff51] = 0x50, -- Left
  [0xff54] = 0x51, -- Down
  [0xff52] = 0x52, -- Up

  [0xff7f] = 0x53, -- Num_Lock

  -- keypad operators + Enter
  [0xffaf] = 0x54, [0xffaa] = 0x55, [0xffad] = 0x56, [0xffab] = 0x57,
  [0xff8d] = 0x58,

  -- keypad digits (numeric) → 0x59..0x62
  [0xffb1] = 0x59, [0xffb2] = 0x5a, [0xffb3] = 0x5b, [0xffb4] = 0x5c,
  [0xffb5] = 0x5d, [0xffb6] = 0x5e, [0xffb7] = 0x5f, [0xffb8] = 0x60,
  [0xffb9] = 0x61, [0xffb0] = 0x62,
  [0xffae] = 0x63, -- KP_Decimal
  [0xffbd] = 0x67, -- KP_Equal

  [0xff67] = 0x65, -- Menu
}

-- Letters a..z / A..Z → usage 0x04..0x1d.
for i = 0, 25 do
  usbUsage[string.byte("a") + i] = 0x04 + i
  usbUsage[string.byte("A") + i] = 0x04 + i
end

-- scancodePassthroughBase tags a keysym carrying a raw USB HID usage code in its
-- low byte (frontend keyboard.js scancode pass-through for international layouts).
local scancodePassthroughBase = 0xF0000000

local function usageFor(keysym) return usbUsage[keysym] or 0 end
local function modBitFor(keysym) return modifierKeysym[keysym] or 0 end

local function usbUsageFromKeysym(keysym)
  if keysym >= scancodePassthroughBase and keysym < scancodePassthroughBase + 256 then
    return keysym - scancodePassthroughBase
  end
  return nil
end

local function modBitForUsage(usage)
  if usage >= 0xE0 and usage <= 0xE7 then
    local bits = { modLeftCtrl, modLeftShift, modLeftAlt, modLeftGUI,
                   modRightCtrl, modRightShift, modRightAlt, modRightGUI }
    return bits[usage - 0xE0 + 1]
  end
  return 0
end

-- IUSB device/proto constants
local iusbDeviceKeybd = 48
local iusbDeviceMouse = 49
local iusbProtoKeybd  = 16
local iusbProtoMouse  = 32

-- process-wide sequence counter (mirrors the Java static SeqNum)
M._seq = 0

-- bit helpers (Lua 5.1 has no bitwise ops)
local function bitSet(mask, bit) return (mask % (bit * 2)) >= bit end
local function setBit(mask, bit) if bitSet(mask, bit) then return mask end return mask + bit end
local function clearBit(mask, bit) if bitSet(mask, bit) then return mask end return mask - bit end

-- buildIUSB assembles the 41-byte keyboard or 39-byte mouse payload:
-- 33-byte IUSB header + report. Returns the payload string (no IVTP header).
local function buildIUSB(reportField, device, proto, ifnum, dataLen, report)
  local seq = M._seq
  M._seq = M._seq + 1
  M._seq = M._seq % 0x100000000 -- keep seq in uint32 range

  local h = {
    string.byte("I"), string.byte("U"), string.byte("S"), string.byte("B"),
    0x20, 0x20, 0x20, 0x20,            -- 1..8  signature "IUSB    "
    1, 0, 32, 0,                        -- 9 major, 10 minor, 11 hdrsize, 12 checksum
    reportField % 256, math.floor(reportField / 256) % 256,
    math.floor(reportField / 65536) % 256, math.floor(reportField / 16777216) % 256, -- 13..16
    0,                                  -- 17
    device,                             -- 18
    proto,                              -- 19
    0x80,                               -- 20 direction (IUSB_FROM_REMOTE)
    2,                                  -- 21 devnum
    ifnum,                              -- 22
    0, 0,                               -- 23,24
    seq % 256, math.floor(seq / 256) % 256,
    math.floor(seq / 65536) % 256, math.floor(seq / 16777216) % 256, -- 25..28
    0, 0, 0, 0,                         -- 29..32 reserved
    dataLen,                            -- 33 data length
  }

  -- checksum over buf[8:40] (0-based) == payload bytes 1..32; placeholder 0.
  local sum = 0
  for i = 1, 32 do sum = (sum + h[i]) % 256 end
  h[12] = (256 - sum) % 256

  local out = {}
  for i = 1, 33 do out[i] = string.char(h[i]) end
  out[34] = report
  return table.concat(out)
end

-- keyboardReport builds a full IVTP type=1 keyboard HID packet from an 8-byte
-- USB report table {mods, 0, k0..k5}.
function M.keyboardReport(usb)
  local report = {}
  for i = 1, 8 do report[i] = string.char(usb[i] or 0) end
  local payload = buildIUSB(9, iusbDeviceKeybd, iusbProtoKeybd, 0, 8, table.concat(report))
  return ivtp.marshal(ivtp.opHIDPkt, #payload, 0) .. payload
end

-- mouseAbsReport builds a full IVTP type=1 absolute-mouse HID packet.
function M.mouseAbsReport(btn, x, y, wheel)
  local report = string.char(btn)
    .. string.char(x % 256, math.floor(x / 256) % 256)
    .. string.char(y % 256, math.floor(y / 256) % 256)
    .. string.char(wheel % 256)
  local payload = buildIUSB(7, iusbDeviceMouse, iusbProtoMouse, 1, 6, report)
  return ivtp.marshal(ivtp.opHIDPkt, #payload, 0) .. payload
end

-- shiftedASCII is the set of printable ASCII characters that need Shift held.
local shiftedASCII = {
  ["!"]=true,["@"]=true,["#"]=true,["$"]=true,["%"]=true,["^"]=true,["&"]=true,
  ["*"]=true,["("]=true,[")"]=true,["_"]=true,["+"]=true,["{"]=true,["}"]=true,
  ["|"]=true,[":"]=true,['"']=true,["~"]=true,["<"]=true,[">"]=true,["?"]=true,
}

local function asciiToUsage(ch)
  local code = string.byte(ch)
  if ch == "\n" or ch == "\r" then return 0x28, false end -- Enter
  if ch == "\t" then return 0x2b, false end                -- Tab
  if code < 0x20 or code > 0x7e then return nil end
  local u = usbUsage[code]
  if not u then return nil end
  local shift = (code >= string.byte("A") and code <= string.byte("Z")) or shiftedASCII[ch]
  return u, shift or false
end

local function rfbButtonsToUSB(buttons)
  local btn = 0
  if buttons % 2 == 1 then btn = btn + 0x01 end                      -- bit0 left
  if (buttons % 8) >= 4 then btn = btn + 0x02 end                    -- bit2 right
  if (buttons % 4) >= 2 then btn = btn + 0x04 end                    -- bit1 middle
  return btn
end

local function rfbWheel(buttons)
  if (buttons % 16) >= 8 then return 1 end      -- bit3 wheel-up → +1
  if (buttons % 32) >= 16 then return 0xff end  -- bit4 wheel-down → -1
  return 0
end

-- scaleAbs maps framebuffer pixel coords into the BMC 0..0x7FFF absolute range,
-- matching the Java rounding (x*32767/w + 0.5).
local function scaleAbs(x, y, w, h)
  if w <= 0 then w = 1 end
  if h <= 0 then h = 1 end
  local function clamp(v, max)
    if v < 0 then return 0 end
    if v > max then return max end
    return v
  end
  x = clamp(x, w); y = clamp(y, h)
  return math.floor((x * 32767 + math.floor(w / 2)) / w),
         math.floor((y * 32767 + math.floor(h / 2)) / h)
end

-- HIDSink maintains keyboard/mouse state and emits USB HID reports. send is a
-- callback invoked with each pre-built IVTP HID packet (wired to the BMC by the
-- bridge). It defaults to absolute mouse mode.
local HIDSink = {}
HIDSink.__index = HIDSink

function M.newSink(send, fbW, fbH)
  local s = setmetatable({
    send = send,
    fbW = (fbW and fbW > 0) and fbW or 1024,
    fbH = (fbH and fbH > 0) and fbH or 768,
    mods = 0,
    pressed = {},
  }, HIDSink)
  return s
end

function HIDSink:setFrameSize(w, h)
  if w <= 0 or h <= 0 then return end
  self.fbW, self.fbH = w, h
end

local function addKey(pressed, usage)
  for _, u in ipairs(pressed) do
    if u == usage then return end
  end
  if #pressed < 6 then pressed[#pressed + 1] = usage end
end

local function removeKey(pressed, usage)
  for i, u in ipairs(pressed) do
    if u == usage then
      table.remove(pressed, i)
      return
    end
  end
end

function HIDSink:buildKeyboardReport()
  local usb = { self.mods, 0 }
  for i = 1, math.min(6, #self.pressed) do usb[i + 2] = self.pressed[i] end
  return M.keyboardReport(usb)
end

function HIDSink:keyEvent(keysym, down)
  local handled = true
  local usage = usbUsageFromKeysym(keysym)
  if usage then
    local bit = modBitForUsage(usage)
    if bit ~= 0 then
      self.mods = down and setBit(self.mods, bit) or clearBit(self.mods, bit)
    elseif down then
      addKey(self.pressed, usage)
    else
      removeKey(self.pressed, usage)
    end
  else
    local bit = modBitFor(keysym)
    if bit ~= 0 then
      self.mods = down and setBit(self.mods, bit) or clearBit(self.mods, bit)
    else
      local u = usageFor(keysym)
      if u ~= 0 then
        if down then addKey(self.pressed, u) else removeKey(self.pressed, u) end
      else
        handled = false -- unmapped key
      end
    end
  end
  if handled then self.send(self:buildKeyboardReport()) end
end

function HIDSink:pointerEvent(x, y, buttons)
  local ax, ay = scaleAbs(x, y, self.fbW, self.fbH)
  local btn = rfbButtonsToUSB(buttons)
  local wheel = rfbWheel(buttons)
  self.send(M.mouseAbsReport(btn, ax, ay, wheel))
end

function HIDSink:cutText(text)
  if not text or text == "" then return end
  -- Paste as keystrokes; run synchronously (the caller paces the loop).
  for ch in text:gmatch(".") do
    local usage, shift = asciiToUsage(ch)
    if usage then
      local down = { shift and modLeftShift or 0, 0, usage }
      self.send(M.keyboardReport(down))
      self.send(M.keyboardReport({ 0, 0 })) -- release everything
    end
  end
end

return M
