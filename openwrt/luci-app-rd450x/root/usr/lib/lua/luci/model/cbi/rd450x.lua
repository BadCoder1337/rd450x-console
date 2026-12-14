local class = require "luci.util".class

-- Launch renders a per-profile "Launch" link that opens the console for that
-- profile's console in a new tab via the authenticated launch endpoint.
local Launch = class(luci.cbi.Value)

function Launch.__init__(self, ...)
	luci.cbi.Value.__init__(self, ...)
	self.template = "cbi/launch"
	self.typename = "launch"
end

function Launch.render(self, s, scope)
	local host = self.map:get(s, "host")
	local user = self.map:get(s, "user")
	local password = self.map:get(s, "password")
	local enabled = self.map:get(s, "enabled")
	self.launch_url = nil
	if host and host ~= "" and user and user ~= "" and password and password ~= ""
		and (not enabled or self.map.uci:get_bool("rd450x", s, "enabled")) then
		self.launch_url = luci.dispatcher.build_url("admin", "services", "rd450x", "launch") .. "?profile=" .. s
	end
	luci.cbi.Value.render(self, s, scope)
end

local m, s

m = Map("rd450x", translate("RD450X Console"),
	translate("Lenovo RD450X BMC console profiles. Log into LuCI first, then launch a console."))

s = m:section(TypedSection, "server", translate("Servers"))
s.anonymous = true
s.addremove = true
s.template = "cbi/tblsection"

s:option(Value, "name", translate("Name"))
s:option(Value, "host", translate("BMC host")).datatype = "host"
s:option(Value, "user", translate("User"))
local pw = s:option(Value, "password", translate("Password"))
pw.password = true
s:option(Value, "kvm_port", translate("KVM port")).datatype = "port"
s:option(Flag, "tls", translate("BMC video TLS")).default = "1"
s:option(Value, "web_port", translate("Console port (HTTPS)")).datatype = "port"
s:option(Launch, "_launch", translate("Console"))

return m
