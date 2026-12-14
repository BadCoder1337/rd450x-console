module("luci.controller.rd450x", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/rd450x") then
		return
	end

	local page = entry({"admin", "services", "rd450x"}, cbi("rd450x"), _("RD450X Console"), 90)
	page.acl_depends = { "luci-app-rd450x" }
	page.dependent = true
	entry({"admin", "services", "rd450x", "launch"}, call("action_launch"))
end

local function port_for_profile(uci, profile)
	if profile[".type"] ~= "server"
		or (profile.enabled and not uci:get_bool("rd450x", profile[".name"], "enabled"))
		or not profile.host or profile.host == "" or not profile.user or profile.user == ""
		or not profile.password or profile.password == "" then
		return nil
	end
	local port = profile.web_port or "6443"
	return port:match("^%d+$") and tonumber(port)
end

function action_launch()
	local http = require "luci.http"
	local util = require "luci.util"
	local sid = require("luci.dispatcher").context.authsession

	if http.getenv("HTTPS") ~= "on" or not sid then
		http.status(403, "Forbidden")
		http.write("Log into LuCI over HTTPS to launch the console.")
		return
	end

	local access = util.ubus("session", "access", {
		ubus_rpc_session = sid, scope = "access-group", object = "luci-app-rd450x",
		["function"] = "write"
	})
	if not access or not access.access then
		http.status(403, "Forbidden")
		return
	end

	local section = http.formvalue("profile")
	local uci = require "luci.model.uci".cursor()
	local profile = section and section:match("^[%w_]+$") and uci:get_all("rd450x", section)
	local port = profile and port_for_profile(uci, profile)
	if not port then
		http.status(404, "Not Found")
		return
	end

	local host = http.getenv("HTTP_HOST") or ""
	host = host:gsub(":%d+$", "")
	if port < 1 or port > 65535
		or not (host:match("^[%w.%-]+$") or host:match("^%[[%x:%.]+%]$")) then
		http.status(400, "Bad Request")
		return
	end

	local duplicate = false
	uci:foreach("rd450x", "server", function(other)
		if other[".name"] ~= section and port_for_profile(uci, other) == port then
			duplicate = true
			return false
		end
	end)
	if duplicate then
		http.status(409, "Conflict")
		http.write("Assign a distinct console port to each enabled profile.")
		return
	end

	-- The temporary rpcd session is a one-time ticket. Its ID goes in the URL;
	-- the parent LuCI session ID stays on the router.
	local ticket = util.ubus("session", "create", { timeout = 30 })
	ticket = ticket and ticket.ubus_rpc_session
	if not ticket then
		http.status(503, "Service Unavailable")
		return
	end
	local console_port = tostring(port)
	local _, err = util.ubus("session", "set", {
		ubus_rpc_session = ticket,
		values = { rd450x_launch = { parent = sid, port = console_port } }
	})
	if err then
		util.ubus("session", "destroy", { ubus_rpc_session = ticket })
		http.status(503, "Service Unavailable")
		return
	end
	http.header("Cache-Control", "no-store")
	http.header("Referrer-Policy", "no-referrer")
	http.redirect("https://" .. host .. ":" .. console_port
		.. "/vnc.html?autoconnect=true&path=websockify&resize=off&auth=" .. ticket)
end
