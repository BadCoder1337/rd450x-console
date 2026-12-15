-- debug_power.lua — dump the raw RMCP+ Get Channel Authentication Capabilities
-- response from the BMC.
package.path = "./lua/?.lua;" .. package.path
local socket = require "socket"

local host, user, pw = arg[1], arg[2], arg[3]

local function u8(v) return string.char(v % 256) end
local function u16le(v) return string.char(v % 256, math.floor(v / 256) % 256) end
local function u32le(v)
  return string.char(v % 256, math.floor(v / 256) % 256,
    math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

-- IPMI request: Get Channel Auth Capabilities (netfn App 0x06, cmd 0x38)
local respAddr = 0x20
local netfnByte = 0x06 * 4
local reqAddr = 0x81
local seqByte = 1 * 4
local data = u8(0x0e + 0x80) .. u8(0x04)
local cs1 = (256 - (respAddr + netfnByte) % 256) % 256
local sum = (reqAddr + seqByte + 0x38) % 256
for i = 1, #data do sum = (sum + string.byte(data, i)) % 256 end
local cs2 = (256 - sum) % 256
local ipmi = u8(respAddr) .. u8(netfnByte) .. u8(cs1) .. u8(reqAddr) .. u8(seqByte) .. u8(0x38) .. data .. u8(cs2)

-- RMCP + Session20 (unauthenticated)
local hdr = u8(0x06) .. u8(0x00) .. u8(0xff) .. u8(0x07)
local s20 = u8(0x06) .. u8(0x00) .. u32le(0) .. u32le(0) .. u16le(#ipmi)
local pkt = hdr .. s20 .. ipmi

print("request bytes:", #pkt)

local udp = socket.udp()
udp:settimeout(5)
local ok, err = udp:setpeername(host, 623)
if not ok then print("setpeername FAIL:", err); os.exit(1) end
udp:send(pkt)
local resp, rerr = udp:receive()
if not resp then print("recv FAIL:", rerr); os.exit(1) end

print("response bytes:", #resp)
local function hex(s)
  return (s:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end
print("hex:", hex(resp))
print("byte5 (authType):", string.byte(resp, 5), " byte6 (payloadType):", string.byte(resp, 6))
