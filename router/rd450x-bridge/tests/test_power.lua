-- test_power.lua — LAN RMCP+ power control: validate + one-shot action.
--
-- Usage:
--   lua tests/test_power.lua <host> <user> <password>            # status
--   lua tests/test_power.lua <host> <user> <password> on|off|reset|cycle|acpi
package.path = "./lua/?.lua;" .. package.path
local power = require "rd450x.power"

local host, user, pw, action = arg[1], arg[2], arg[3], arg[4]

if not action then
  local on, err = power.status(host, 623, user, pw)
  if on == nil then
    print("STATUS FAIL: " .. tostring(err))
    os.exit(1)
  end
  print("power status: " .. (on and "on" or "off"))
else
  local ok, err = power.perform(host, 623, user, pw, action)
  if not ok then
    print("ACTION FAIL: " .. tostring(err))
    os.exit(1)
  end
  print("power " .. action .. ": ok")
end
