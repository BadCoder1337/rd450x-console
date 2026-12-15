-- test_bridge_client.lua — minimal RFB-over-WebSocket client that exercises the
-- bridge's HTTP upgrade + websocket + RFB handshake + framebuffer update path
-- against a bridge running in test-pattern mode (no BMC credentials). Run the
-- bridge with --no-auth for this test:
--   lua bin/rd450x-bridge --listen 127.0.0.1:6080 --no-auth
--
-- Usage: lua tests/test_bridge_client.lua <host> <port>
package.path = "./lua/?.lua;" .. package.path
local socket = require "socket"
local ws = require "rd450x.ws"

local host = arg[1] or "127.0.0.1"
local port = tonumber(arg[2] or 6080)

local c = socket.tcp()
c:settimeout(5)
assert(c:connect(host, port), "connect failed: " .. tostring(host) .. ":" .. port)

local failures = 0
local function check(name, cond, detail)
  if cond then
    print("PASS " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. (detail and (" — " .. detail) or ""))
  end
end

-- HTTP upgrade
local key = "dGhlIHNhbXBsZSBub25jZQ=="
local req = "GET /websockify HTTP/1.1\r\n"
  .. "Host: " .. host .. ":" .. port .. "\r\n"
  .. "Upgrade: websocket\r\n"
  .. "Connection: Upgrade\r\n"
  .. "Sec-WebSocket-Key: " .. key .. "\r\n"
  .. "Sec-WebSocket-Version: 13\r\n"
  .. "Sec-WebSocket-Protocol: binary\r\n\r\n"
c:send(req)

local resp = ""
while not resp:find("\r\n\r\n", 1, true) do
  local chunk = c:receive(1)
  if not chunk then break end
  resp = resp .. chunk
end
check("http 101", resp:find("101", 1, true) ~= nil, resp:match("(%u+ .-)"))

local rbuf = ""
local function readFrame()
  while true do
    local n, op, payload = ws.decodeServer(rbuf)
    if n then rbuf = rbuf:sub(n + 1); return op, payload end
    local chunk = c:receive(1)
    if not chunk then return nil end
    rbuf = rbuf .. chunk
  end
end
local function sendFrame(data) c:send(ws.encodeClient(data, ws.opBinary)) end

-- RFB handshake
local op, payload = readFrame()
check("rfb version", payload == "RFB 003.008\n", payload and payload:gsub("\n", "\\n"))

sendFrame("RFB 003.008\n")
op, payload = readFrame()
check("security none", payload == string.char(1, 1), payload and #payload)

sendFrame(string.char(1))
op, payload = readFrame()
check("security result ok", payload == string.char(0, 0, 0, 0))

sendFrame(string.char(0)) -- ClientInit shared=0
op, payload = readFrame()
check("serverinit name", payload and payload:sub(25) == "RD450X KVM", payload and payload:sub(25))

-- SetEncodings: DesktopSize(-223) + ASPEED
sendFrame(string.char(2, 0, 0, 2)
  .. string.char(0xff, 0xff, 0xff, 0x21)
  .. string.char(0x52, 0x44, 0x34, 0x58))

-- FramebufferUpdateRequest (full): type + incremental + x,y + w,h
sendFrame(string.char(3, 0) .. string.char(0, 0, 0, 0, 0, 0, 0, 0))

-- expect a framebuffer update (test pattern) within ~5s
local deadline = socket.gettime() + 5
local gotUpdate = false
while socket.gettime() < deadline and not gotUpdate do
  local n, op2, p2 = ws.decodeServer(rbuf)
  if n then
    rbuf = rbuf:sub(n + 1)
    if op2 == ws.opBinary and #p2 >= 16 and string.byte(p2, 1) == 0 then
      gotUpdate = true
      local numRects = string.byte(p2, 3) * 256 + string.byte(p2, 4)
      local enc = string.byte(p2, 13) * 16777216 + string.byte(p2, 14) * 65536
        + string.byte(p2, 15) * 256 + string.byte(p2, 16)
      print(string.format("  update: rects=%d encoding=0x%08X payload=%dB",
        numRects, enc, #p2))
    end
  else
    local chunk = c:receive(1)
    if not chunk then break end
    rbuf = rbuf .. chunk
  end
end
check("framebuffer update received", gotUpdate)

c:close()
if failures == 0 then print("\nALL PASS") else print("\n" .. failures .. " FAILURE(S)"); os.exit(1) end
