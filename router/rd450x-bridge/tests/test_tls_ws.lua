-- test_tls_ws.lua — TLS WebSocket client: probe the /websockify endpoint.
-- Run the bridge with --no-auth for this probe:
--   lua bin/rd450x-bridge --listen 127.0.0.1:6080 --no-auth
-- Usage: lua test_tls_ws.lua <host> <port>
local socket = require "socket"
local ssl = require "ssl"
local ws = require "rd450x.ws"

local host, port = arg[1] or "127.0.0.1", tonumber(arg[2] or 6080)

local raw = socket.tcp()
raw:settimeout(5)
assert(raw:connect(host, port), "tcp connect")
raw:settimeout(0)
local c = ssl.wrap(raw, { mode = "client", protocol = "tlsv1_2", verify = "none", options = "all" })
c:settimeout(0)
for _ = 1, 1000 do
  local ok, e = c:dohandshake()
  if ok then break end
  if e == "wantread" then socket.select({ raw }, nil, 0.05)
  elseif e == "wantwrite" then socket.select(nil, { raw }, 0.05)
  else print("tls handshake FAIL:", e); os.exit(1) end
end
print("tls done")

local key = "dGhlIHNhbXBsZSBub25jZQ=="
c:send("GET /websockify HTTP/1.1\r\nHost: " .. host .. "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " .. key .. "\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: binary\r\n\r\n")

local rbuf = ""
local deadline = socket.gettime() + 3
while socket.gettime() < deadline and not rbuf:find("\r\n\r\n", 1, true) do
  local ch, e = c:receive(1)
  if ch then rbuf = rbuf .. ch elseif e == "wantread" or e == "timeout" then socket.select({ raw }, nil, 0.05) end
end
print("http response:", rbuf:match("(%u+ [^\r\n]+)"))

-- strip headers, then read the RFB version WS frame
local hdrEnd = rbuf:find("\r\n\r\n", 1, true)
if hdrEnd then rbuf = rbuf:sub(hdrEnd + 4) end
deadline = socket.gettime() + 3
while socket.gettime() < deadline do
  local n, op, p = ws.decodeServer(rbuf)
  if n then
    rbuf = rbuf:sub(n + 1)
    print("rfb frame:", p and p:gsub("\n", "\\n"))
    break
  end
  local ch, e = c:receive(1)
  if ch then rbuf = rbuf .. ch elseif e == "wantread" or e == "timeout" then socket.select({ raw }, nil, 0.05) else break end
end
c:close()
