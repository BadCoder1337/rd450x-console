-- bmc.lua — BMC IVTP transport (clean-room port of internal/kvm/transport.go,
-- session.go, client.go): web login, TLS dial, validate/resume handshake,
-- video-fragment read loop, keep-alive, and HID writes. Single non-blocking
-- socket driven by the caller's socket.select() event loop.
local M = {}

local ivtp   = require "rd450x.ivtp"
local socket = require "socket"
local ssl    = require "ssl"

local http  = require "socket.http"
local ltn12 = require "ltn12"

M.dialTimeout      = 15
M.keepAliveInterval = 5
M.maxFrameBytes     = 8 * 1024 * 1024 -- 8 MiB

local function urlencode(s)
  return (s:gsub("([^%w%-_%.~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- httpDo performs one plain-HTTP request (the BMC web UI is HTTP, not HTTPS).
-- Returns (body, statusCode) or nil plus an error. The body is collected via an
-- ltn12 sink — luasocket's generic request interface does not return the body
-- directly when no sink is given.
local function httpDo(method, url, body, headers)
  local chunks = {}
  local req = {
    method  = method,
    url     = url,
    headers = headers or {},
    sink    = ltn12.sink.table(chunks),
  }
  if body then
    req.source = ltn12.source.string(body)
    req.headers["content-length"] = #body
  end
  local ok, code = http.request(req)
  if not ok then return nil, code end
  return table.concat(chunks), code
end

-- parseJNLPArgs extracts <argument>name</argument><argument>value</argument>
-- pairs into a map keyed by the flag name (leading '-' stripped).
local function parseJNLPArgs(body)
  local vals = {}
  for v in body:gmatch("<argument>([^<]*)</argument>") do
    vals[#vals + 1] = v
  end
  local out = {}
  for i = 1, #vals - 1, 2 do
    local name = trim(vals[i]):gsub("^%-", "")
    out[name] = trim(vals[i + 1])
  end
  return out
end

-- fetchLaunchArgs performs the two-step web login and returns the parsed jnlp
-- arg map plus the create.asp session cookie. Fetching the jnlp is the step
-- that ALLOCATES the video session on the card.
function M.fetchLaunchArgs(host, user, password)
  local base = "http://" .. host

  local form = "WEBVAR_USERNAME=" .. urlencode(user)
    .. "&WEBVAR_PASSWORD=" .. urlencode(password)
  local body, code = httpDo("POST", base .. "/rpc/WEBSES/create.asp", form,
    { ["content-type"] = "application/x-www-form-urlencoded" })
  if not body or code ~= 200 then
    return nil, nil, "web login: HTTP " .. tostring(code)
  end
  local cookie = body:match("'SESSION_COOKIE'%s*:%s*'([^']*)'")
  if not cookie then
    return nil, nil, "web login: no SESSION_COOKIE (bad credentials?)"
  end

  local jnlpURL = base .. "/Java/jviewer.jnlp?EXTRNIP=" .. urlencode(host)
    .. "&JNLPSTR=JViewer"
  local jbody, jcode = httpDo("GET", jnlpURL, nil, { cookie = "SessionCookie=" .. cookie })
  if not jbody or jcode ~= 200 then
    M.logout(host, cookie)
    return nil, nil, "launch jnlp: HTTP " .. tostring(jcode)
  end
  if jbody:find("session_expired", 1, true) then
    M.logout(host, cookie)
    return nil, nil, "launch jnlp: BMC rejected web session (session_expired)"
  end
  return parseJNLPArgs(jbody), cookie, nil
end

-- logout best-effort releases a BMC web session.
function M.logout(host, cookie)
  if not cookie or cookie == "" then return end
  local ok = pcall(httpDo, "GET", "http://" .. host .. "/rpc/WEBSES/logout.asp", nil,
    { cookie = "SessionCookie=" .. cookie })
  return ok
end

-- getLocalMAC returns the first non-loopback, non-zero interface MAC
-- (dash-separated), best-effort.
local function getLocalMAC()
  local p = io.popen("ls /sys/class/net 2>/dev/null")
  if not p then return "" end
  local ifs = {}
  for line in p:lines() do ifs[#ifs + 1] = line end
  p:close()
  for _, iface in ipairs(ifs) do
    if iface ~= "lo" then
      local f = io.open("/sys/class/net/" .. iface .. "/address", "r")
      if f then
        local mac = f:read("*l")
        f:close()
        if mac then
          mac = mac:gsub("%s+", ""):gsub(":", "-")
          if mac ~= "" and mac ~= "00-00-00-00-00-00" then return mac end
        end
      end
    end
  end
  return ""
end

-- dialTLS opens a non-blocking TLS socket to host:port (kvmsecure=1, TLS 1.0,
-- self-signed cert). Returns (wrapped, raw, localIP) or nil plus an error.
-- localIP is captured before wrapping: getsockname fails on a wrapped socket.
function M.dialTLS(host, port)
  local raw = socket.tcp()
  raw:settimeout(M.dialTimeout)
  local ok, err = raw:connect(host, port)
  if not ok then return nil, nil, "", "dial: " .. tostring(err) end
  local ip = ""
  local sip = raw:getsockname()
  if sip then ip = sip end
  raw:settimeout(0)
  local wrapped, werr = ssl.wrap(raw, {
    mode     = "client",
    protocol = "tlsv1",
    verify   = "none",
    options  = "all",
    ciphers  = "DEFAULT:@SECLEVEL=0",
  })
  if not wrapped then raw:close(); return nil, nil, "", "tls wrap: " .. tostring(werr) end
  wrapped:settimeout(0)
  return wrapped, raw, ip
end

local Client = {}
Client.__index = Client

-- connect performs the web login, opens the TLS video socket, and creates a
-- Client in the "handshake" state. The IVTP handshake (validate → resume) is
-- driven asynchronously by the caller's event loop via Client:onReadable — the
-- connect itself does not block on it. Returns the Client (state "handshake")
-- or nil plus an error. The client socket is non-blocking.
function M.connect(opts, password)
  local host = opts.host
  local port = opts.port or 7582

  local args, cookie, err = M.fetchLaunchArgs(host, opts.user, password)
  if not args then return nil, err end
  local token = args.kvmtoken
  if not token or token == "" then
    M.logout(host, cookie)
    return nil, "launch jnlp: no -kvmtoken in response"
  end
  local webcookie = args.webcookie or cookie

  local wrapped, raw, localIP, derr = M.dialTLS(host, port)
  if not wrapped then
    M.logout(host, webcookie)
    return nil, derr
  end

  -- Non-blocking TLS handshake (bounded).
  local tlsDeadline = socket.gettime() + M.dialTimeout
  local hsDone = false
  while socket.gettime() < tlsDeadline do
    local hok, herr = wrapped:dohandshake()
    if hok then hsDone = true; break end
    if herr == "wantread" then
      socket.select({ raw }, nil, 0.2)
    elseif herr == "wantwrite" then
      socket.select(nil, { raw }, 0.2)
    else
      raw:close(); M.logout(host, webcookie)
      return nil, "tls handshake: " .. tostring(herr)
    end
  end
  if not hsDone then
    raw:close(); M.logout(host, webcookie)
    return nil, "tls handshake timeout"
  end

  local ip = localIP or ""

  local c = setmetatable({
    sock      = wrapped,
    raw       = raw,
    host      = host,
    cookie    = webcookie,
    token     = token,
    user      = opts.user,
    args      = args,
    rbuf      = "",
    wbuf      = "",
    state     = "handshake", -- "handshake" → "stream"
    frame     = "",
    onFrame   = nil,
    closed    = false,
    lastKA    = 0,
    mac       = getLocalMAC(),
    ip        = ip,
    handshakeDeadline = socket.gettime() + M.dialTimeout,
  }, Client)

  -- The BMC sends SESSION_ACCEPTED (23) immediately after the TLS handshake,
  -- and OpenSSL may have already read it into its internal buffer during
  -- dohandshake(). socket.select() never reports that buffered data (the kernel
  -- buffer is empty), so drain it now to kick off the validate/resume exchange.
  -- onReadable() is non-blocking: on "wantread" it simply returns.
  c:onReadable()

  return c, nil
end

function Client:getfd() return self.raw:getfd() end
function Client:wantWrite() return #self.wbuf > 0 end

-- setOnFrame installs the reassembled-frame callback (bytes reused after return).
function Client:setOnFrame(fn) self.onFrame = fn end

-- send queues bytes to the write buffer and flushes what it can.
function Client:send(data)
  if self.closed then return end
  self.wbuf = self.wbuf .. data
  self:flush()
end

function Client:flush()
  if #self.wbuf == 0 or self.closed then return end
  local sent, err, last = self.sock:send(self.wbuf)
  if sent then
    self.wbuf = self.wbuf:sub(sent + 1)
  elseif last then
    self.wbuf = self.wbuf:sub(last + 1)
  end
  -- on "wantwrite"/"timeout" the remainder stays buffered; the event loop
  -- re-enters flush() via onWritable().
end

function Client:onWritable() self:flush() end

-- keepAlive queues a bodyless KEEP_ALIVE packet.
function Client:keepAlive() self:send(ivtp.marshal(ivtp.opKeepAlive, 0, 0)) end

-- sendHID queues a pre-built HID packet (from rd450x.hid).
function Client:sendHID(report) self:send(report) end

-- onReadable reads available bytes into rbuf and processes complete IVTP
-- packets. Returns (true, nil) or (false, err).
function Client:onReadable()
  if self.closed then return false, "closed" end
  while true do
    local chunk, err, partial = self.sock:receive(8192)
    if chunk then
      self.rbuf = self.rbuf .. chunk
    elseif partial then
      self.rbuf = self.rbuf .. partial
    end
    if err == "wantread" or err == "timeout" then
      break
    elseif err then
      return false, "read: " .. tostring(err)
    end
    if not chunk or #chunk < 8192 then break end
  end
  return self:process()
end

-- process parses buffered IVTP packets; returns (true,nil) or (false,err).
function Client:process()
  while true do
    if #self.rbuf < ivtp.HeaderSize then return true end
    local typ, size, status = ivtp.parseHeader(self.rbuf)
    local total = ivtp.HeaderSize + size
    if #self.rbuf < total then return true end -- need more bytes
    local payload = self.rbuf:sub(ivtp.HeaderSize + 1, total)
    self.rbuf = self.rbuf:sub(total + 1)

    if self.state == "handshake" then
      local ok, err = self:handleHandshake(typ, size, status, payload)
      if not ok then return false, err end
    else
      if typ == ivtp.opVideoFragment then
        local ok, err = self:handleFragment(payload)
        if not ok then return false, err end
      end
      -- other control messages are ignored
    end
  end
end

function Client:handleHandshake(typ, size, status, payload)
  if typ == ivtp.opSessionAccepted then
    -- send bodyless CONNECTION_COMPLETE (58), then VALIDATE (18)
    self:send(ivtp.marshal(ivtp.opConnectionComplete, 0, 0))
    self:send(ivtp.buildValidatePacket(self.token, self.ip, self.user, self.mac))
    return true
  elseif typ == ivtp.opValidateVideoResp then
    local ok = #payload >= 1 and string.byte(payload, 1) == 1
    if not ok then
      return false, "session rejected by BMC (status byte " ..
        (#payload >= 1 and string.byte(payload, 1) or "?") .. ")"
    end
    self:send(ivtp.marshal(ivtp.opResumeRedirection, 0, 0))
    self.state = "stream"
    return true
  elseif typ == ivtp.opStopSession then
    return false, "BMC refused session (stop, status " .. status .. ")"
  end
  return true -- ignore other handshake messages
end

-- handleFragment reassembles a video frame from fragments. payload is the
-- 2-byte little-endian fragNum followed by tile data.
function Client:handleFragment(payload)
  if #payload < 2 then return true end
  local fragNum = string.byte(payload, 1) + string.byte(payload, 2) * 256
  local data = payload:sub(3)

  if fragNum % 0x8000 == 0 then
    self.frame = "" -- first fragment
  end
  if #self.frame + #data > M.maxFrameBytes then
    return false, "video frame exceeds " .. M.maxFrameBytes .. " bytes"
  end
  self.frame = self.frame .. data

  if fragNum >= 0x8000 then -- last fragment
    if self.onFrame then self.onFrame(self.frame) end
    self.frame = ""
  end
  return true
end

function Client:close()
  if self.closed then return end
  self.closed = true
  -- Release the video session immediately (STOP_SESSION_IMMEDIATE). A plain
  -- socket close leaves the session until the BMC's idle timeout, and a fast
  -- restart reconnects into the KVM_SHARING path (status=2) instead of a clean
  -- VALIDATE_VIDEO_SESSION_RESPONSE. Best-effort: ignored if the socket is dead.
  pcall(function()
    self.sock:settimeout(1)
    self.sock:send(ivtp.marshal(ivtp.opStopSession, 0, 0))
  end)
  pcall(function() self.sock:close() end)
  M.logout(self.host, self.cookie)
  self.cookie = ""
end

return M
