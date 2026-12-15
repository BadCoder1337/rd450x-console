-- debug_kvm.lua — trace the IVTP KVM handshake against the BMC, dumping the
-- KVM_SHARING payload to understand the video-session state.
package.path = "./lua/?.lua;" .. package.path
local ivtp = require "rd450x.ivtp"
local bmc  = require "rd450x.bmc"
local socket = require "socket"

local host, user, pw = arg[1], arg[2], arg[3]

local args, cookie, err = bmc.fetchLaunchArgs(host, user, pw)
print("login:", args and ("token=" .. #args.kvmtoken) or ("ERR " .. tostring(err)))

local wrapped, raw, ip = bmc.dialTLS(host, 7582)
print("dialTLS ip=" .. ip)
for _ = 1, 1000 do
  local ok, e = wrapped:dohandshake()
  if ok then break end
  if e == "wantread" then socket.select({ raw }, nil, 0.05)
  elseif e == "wantwrite" then socket.select(nil, { raw }, 0.05)
  else print("hs", e); break end
end
print("tls done")

local mac = ""
local p = io.popen("ls /sys/class/net")
local first = ""
for l in p:lines() do if l ~= "lo" then first = l; break end end
p:close()
if first ~= "" then
  local f = io.open("/sys/class/net/" .. first .. "/address")
  if f then mac = (f:read("*l"):gsub("%s+", ""):gsub(":", "-")); f:close() end
end

local buf = ""
local function pump()
  local ch, e, pa = wrapped:receive(8192)
  if ch then buf = buf .. ch elseif pa then buf = buf .. pa end
end
local function nextmsg()
  if #buf < 8 then return end
  local t, s, st = ivtp.parseHeader(buf)
  if #buf < 8 + s then return end
  local body = buf:sub(9, 8 + s)
  buf = buf:sub(9 + s)
  return t, s, st, body
end
local function hex(s, n)
  return (s:sub(1, n or 16):gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end

local deadline = socket.gettime() + 8
local sentValidate = false
while socket.gettime() < deadline do
  socket.select({ raw }, nil, 0.3)
  pump()
  while true do
    local t, s, st, body = nextmsg()
    if not t then break end
    print(string.format("recv type=%d size=%d status=%d", t, s, st))
    if t == ivtp.opSessionAccepted then
      print("  SESSION_ACCEPTED body hex: " .. hex(body, #body))
      if not sentValidate then
        print("  -> send CONNECTION_COMPLETE + VALIDATE")
        wrapped:send(ivtp.marshal(ivtp.opConnectionComplete, 0, 0))
        wrapped:send(ivtp.buildValidatePacket(args.kvmtoken, ip, user, mac))
        sentValidate = true
      end
    elseif t == ivtp.opValidateVideoResp then
      print("  validate resp body[0]=" .. string.byte(body, 1))
      deadline = 0; break
    elseif t == ivtp.opStopSession then
      print("  STOP status=" .. st)
      deadline = 0; break
    elseif t == 32 then -- KVM_SHARING
      print("  KVM_SHARING payload hex: " .. hex(body, #body))
    end
  end
end
print("done, sentValidate=" .. tostring(sentValidate))
wrapped:close()
