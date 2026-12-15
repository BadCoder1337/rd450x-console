-- test_auth.lua — unit tests for rd450x.auth (signed tickets / session cookies).
-- Usage: lua tests/test_auth.lua
package.path = "./lua/?.lua;" .. package.path
local auth = require "rd450x.auth"

local failures = 0
local function check(name, cond, detail)
  if cond then print("PASS " .. name)
  else failures = failures + 1; print("FAIL " .. name .. (detail and (" — " .. detail) or "")) end
end

local secret = string.rep("ab", 32) -- 64 hex chars
local port = 6080

-- sign → verify round-trip
local t = auth.sign(secret, port)
check("sign returns token", t ~= nil and t:match("^%x+%.%d+%.%x+$") ~= nil, tostring(t))
check("verify own token", auth.verify(secret, port, t) == true)
check("verifySession own session", auth.verifySession(secret, port, auth.signSession(secret, port)) == true)

-- port binding
local other = auth.sign(secret, port + 1)
check("reject wrong port", auth.verify(secret, port, other) == false)

-- tamper
check("reject tampered mac", auth.verify(secret, port, t:gsub(".$", "0")) == false)
check("reject tampered nonce", auth.verify(secret, port, t:gsub("^.", "0")) == false)

-- expiry
local past = auth.sign(secret, port):gsub("^(%x+)%.(%d+)%.", function(n, e)
  return n .. "." .. tostring(tonumber(e) - 1000) .. "."
end)
check("reject expired", auth.verify(secret, port, past) == false)

-- malformed
check("reject garbage", auth.verify(secret, port, "not-a-token") == false)
check("reject empty", auth.verify(secret, port, "") == false)

-- session cookie port binding
local sessA = auth.signSession(secret, port)
check("session rejects wrong port", auth.verifySession(secret, port + 1, sessA) == false)
check("session rejects tamper", auth.verifySession(secret, port, sessA:gsub(".$", "0")) == false)

if failures == 0 then print("\nALL PASS") else print("\n" .. failures .. " FAILURE(S)"); os.exit(1) end
