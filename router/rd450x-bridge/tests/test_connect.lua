-- test_connect.lua — end-to-end smoke test: web login + TLS + IVTP handshake +
-- read video frames for a few seconds, then close cleanly (releases the session).
--
-- Usage: lua tests/test_connect.lua <host> <user> <password>
package.path = "./lua/?.lua;" .. package.path
local bmc    = require "rd450x.bmc"
local socket = require "socket"

local host, user, pw = arg[1], arg[2], arg[3]
local c, err = bmc.connect({ host = host, port = 7582, user = user }, pw)
if not c then
  print("CONNECT FAIL: " .. tostring(err))
  os.exit(1)
end
print("connected, state=" .. c.state)

local frames, bytes, first = 0, 0, nil
c:setOnFrame(function(f)
  frames = frames + 1
  bytes = bytes + #f
  first = first or #f
end)

local start = socket.gettime()
local lastKA = start
while socket.gettime() - start < 6 do
  socket.select({ c.raw }, nil, 0.1)
  local ok, rerr = c:onReadable()
  if not ok then
    print("read err: " .. tostring(rerr))
    break
  end
  if socket.gettime() - lastKA >= bmc.keepAliveInterval then
    c:keepAlive()
    lastKA = socket.gettime()
  end
  if c:wantWrite() then
    socket.select(nil, { c.raw }, 0.05)
    c:onWritable()
  end
end

print(string.format("frames=%d totalBytes=%d firstFrameBytes=%s",
  frames, bytes, tostring(first)))
print("final state:", c.state)
c:close()
print("closed cleanly")
