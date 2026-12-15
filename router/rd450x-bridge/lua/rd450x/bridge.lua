-- bridge.lua — the router daemon. Shares one BMC video stream among noVNC
-- viewers over RFB-in-WebSocket and forwards keyboard/mouse back as USB HID.
-- Single-threaded socket.select() event loop; all sockets are non-blocking.
--
-- This is the browser-decode path only: frames are relayed compressed (ASPEED)
-- and decoded by the JS decoder in the page (no server-side transcode).
local M = {}

local socket = require "socket"
local ssl    = require "ssl"
local stream = require "rd450x.stream"
local rfb    = require "rd450x.rfb"
local ws     = require "rd450x.ws"
local hid    = require "rd450x.hid"
local bmc    = require "rd450x.bmc"
local power  = require "rd450x.power"
local auth   = require "rd450x.auth"

local CRLF = "\r\n"

-- jsonEncode serializes a flat table of string/number/boolean values.
local function jsonEncode(t)
  local parts = {}
  for k, v in pairs(t) do
    if type(v) == "string" then parts[#parts + 1] = '"' .. k .. '":"' .. v .. '"'
    elseif type(v) == "number" then parts[#parts + 1] = '"' .. k .. '":' .. tostring(v)
    elseif type(v) == "boolean" then parts[#parts + 1] = '"' .. k .. '":' .. tostring(v)
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- ---------------------------------------------------------------- helpers
local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

local MIME = {
  html = "text/html; charset=utf-8",
  js   = "application/javascript; charset=utf-8",
  css  = "text/css; charset=utf-8",
  png  = "image/png",
  ico  = "image/x-icon",
  json = "application/json",
  svg  = "image/svg+xml",
  woff = "font/woff",
  woff2 = "font/woff2",
  ttf  = "font/ttf",
  mp3  = "audio/mpeg",
  oga  = "audio/ogg",
}
local function contentType(path)
  local ext = path:match("%.([%w]+)$")
  return MIME[ext] or "application/octet-stream"
end

-- Injected into vnc.html so the browser loads the ASPEED decoder + toolbar:
-- the import map routes noVNC's /core/rfb.js to our rfb-aspeed.js, and the
-- toolbar entry (main.js) plus stylesheet are spliced in before </body>.
local INJECT_IMPORTMAP = '<script type="importmap">\n'
  .. '{\n    "imports": {\n        "/core/rfb.js": "/rd450x/js/rfb-aspeed.js"\n    }\n}\n'
  .. '</script>'
local INJECT_SNIPPET = '<link rel="stylesheet" href="rd450x/inject.css">'
  .. '<script type="module" src="rd450x/js/main.js"></script>'
  .. "\n</body>"

-- ---------------------------------------------------------------- viewers
-- A viewer is one browser connection. It progresses through states:
--   "http"  → parse request (static file or websocket upgrade)
--   "ws"    → websocket established, awaiting RFB handshake bytes
--   "rfb"   → RFB handshake in progress
--   "active"→ streaming
local Viewer = {}
Viewer.__index = Viewer

function M.newViewer(sock, bridge)
  return setmetatable({
    sock   = sock,
    bridge = bridge,
    state  = "http",
    mode   = "rfb", -- "rfb" (video) or "control" (power JSON)
    rbuf   = "",    -- raw socket bytes not yet consumed
    wbuf   = "",    -- bytes queued for the socket
    rfbbuf = "",    -- RFB bytes not yet parsed
    cursor = 0,
    epoch  = 0,
    pending = false,
    closed = false,
    tlsHandshaking = false,
  }, Viewer)
end

function Viewer:getfd() return self.sock:getfd() end
function Viewer:wantWrite() return self.tlsHandshaking or #self.wbuf > 0 end

-- tryHandshake drives a non-blocking server TLS handshake to completion.
function Viewer:tryHandshake()
  if not self.tlsHandshaking then return true end
  local ok, err = self.sock:dohandshake()
  if ok then
    self.tlsHandshaking = false
    return true
  end
  if err == "wantread" or err == "wantwrite" or err == "timeout" then
    return true -- retry on the next read/write event
  end
  self:close()
  return false
end

function Viewer:send(data)
  if self.closed then return end
  self.wbuf = self.wbuf .. data
end

-- sendWS wraps RFB bytes in a binary websocket frame.
function Viewer:sendWS(data) self:send(ws.encode(data, ws.opBinary)) end

function Viewer:flush()
  if #self.wbuf == 0 or self.closed then return end
  local sent, err, last = self.sock:send(self.wbuf)
  if sent then
    self.wbuf = self.wbuf:sub(sent + 1)
  elseif last then
    self.wbuf = self.wbuf:sub(last + 1)
  end
  if err and err ~= "wantwrite" and err ~= "timeout" and err ~= "wantread" then
    self:close()
    return
  end
  if self.closeAfterFlush and #self.wbuf == 0 then self:close() end
end

function Viewer:close()
  if self.closed then return end
  self.closed = true
  pcall(function() self.sock:close() end)
  self.bridge:removeViewer(self)
end

-- onWritable drives the TLS handshake (when wantwrite) and flushes the buffer.
function Viewer:onWritable()
  if not self:tryHandshake() then return end
  self:flush()
end

-- onReadable reads socket bytes, then drives the state machine.
function Viewer:onReadable()
  if not self:tryHandshake() then return end
  if self.tlsHandshaking then return end -- wantread; wait for more
  while true do
    local chunk, err, partial = self.sock:receive(16384)
    if chunk then
      self.rbuf = self.rbuf .. chunk
    elseif partial then
      self.rbuf = self.rbuf .. partial
    end
    if err == "wantread" or err == "timeout" then break end
    if err then self:close(); return end
    if not chunk or #chunk < 16384 then break end
  end
  self:process()
end

function Viewer:process()
  if self.state == "http" then
    self:processHTTP()
    if self.state == "http" then return end -- still reading the request
  end
  -- websocket state: decode frames → RFB bytes → handle RFB
  while true do
    local n, opcode, payload = ws.decode(self.rbuf)
    if not n then return end
    if n == false then self:close(); return end
    self.rbuf = self.rbuf:sub(n + 1)
  if opcode == ws.opBinary or opcode == ws.opText then
    if self.mode == "control" then
      self:processControl(payload)
    else
      self.rfbbuf = self.rfbbuf .. payload
      self:processRFB()
      if self.closed then return end
    end
  elseif opcode == ws.opClose then
    self:close(); return
  end
  end
end

-- processHTTP parses one HTTP request (headers only) and either serves a static
-- file or performs the websocket upgrade.
function Viewer:processHTTP()
  local hdrEnd = self.rbuf:find(CRLF .. CRLF, 1, true)
  if not hdrEnd then
    if #self.rbuf > 16384 then self:close() end
    return
  end
  local head = self.rbuf:sub(1, hdrEnd + 3)
  self.rbuf = self.rbuf:sub(hdrEnd + 4)

  local reqLine, headers = head:match("([^\r\n]+)\r\n(.*)")
  if not reqLine then self:close(); return end
  local method, target = reqLine:match("^(%u+)%s+(%S+)")
  if not method then self:close(); return end
  local path, query = target:match("^([^?]*)%?(.*)$")
  if not path then path = target end

  local h = {}
  for k, v in headers:gmatch("([^:\r\n]+):%s*([^\r\n]*)") do
    h[k:lower()] = v
  end

  if method == "GET"
    and h.upgrade and h.upgrade:lower() == "websocket"
    and h["sec-websocket-key"] then
    return self:upgradeWS(path, h, query)
  end

  if method == "GET" or method == "HEAD" then
    return self:serveStatic(path, method == "HEAD", query, h)
  end

  self:send("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
  self.closeAfterFlush = true
end

function Viewer:serveStatic(path, headOnly, query, h)
  if path == "/" then path = "/vnc.html" end
  local docroot = self.bridge.cfg.docroot or "/usr/share/rd450x/www"
  local file = docroot .. path
  if file:find("%.%.", 1, true) then
    self:send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
    self.closeAfterFlush = true
    return
  end

  -- The console entry page requires a valid launch ticket (or an existing
  -- session cookie); on success drop the cookie the WebSocket upgrade checks.
  local setCookie
  if path == "/vnc.html" and self.bridge:authEnabled()
    and not self.bridge:sessionFromCookie(h and h.cookie) then
    if headOnly then
      -- Don't burn a ticket on a HEAD probe; still refuse without a session.
      self:send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
      self.closeAfterFlush = true
      return
    end
    setCookie = self.bridge:mintSessionFromTicket(query)
    if not setCookie then
      self:send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
      self.closeAfterFlush = true
      return
    end
  end

  local data = readFile(file)
  if not data then
    self:send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    self.closeAfterFlush = true
    return
  end
  if path == "/vnc.html" then
    data = data:gsub("</body>", INJECT_SNIPPET, 1)
    data = data:gsub("<head>", "<head>\n" .. INJECT_IMPORTMAP, 1)
  end
  local resp = "HTTP/1.1 200 OK\r\n"
    .. "Content-Type: " .. contentType(path) .. "\r\n"
    .. "Content-Length: " .. #data .. "\r\n"
    .. (setCookie and ("Set-Cookie: rd450x_session=" .. setCookie
        .. "; Path=/; HttpOnly; Secure; SameSite=Strict\r\n") or "")
    .. "Connection: close\r\n\r\n"
  if not headOnly then resp = resp .. data end
  self:send(resp)
  self.closeAfterFlush = true
end

function Viewer:upgradeWS(path, h, query)
  if self.bridge:authEnabled() and not self.bridge:sessionFromCookie(h and h.cookie) then
    self:send("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
    self.closeAfterFlush = true
    return
  end
  local accept, err = ws.handshakeAccept(h["sec-websocket-key"])
  if not accept then
    self:send("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n")
    self:close(); return
  end
  -- RFC 6455: echo a subprotocol only if the client requested it (browsers
  -- reject a Sec-WebSocket-Protocol header that wasn't in the request).
  local proto = ""
  if h["sec-websocket-protocol"] and h["sec-websocket-protocol"]:find("binary", 1, true) then
    proto = "Sec-WebSocket-Protocol: binary\r\n"
  end
  local resp = "HTTP/1.1 101 Switching Protocols\r\n"
    .. "Upgrade: websocket\r\n"
    .. "Connection: Upgrade\r\n"
    .. "Sec-WebSocket-Accept: " .. accept .. "\r\n"
    .. proto .. "\r\n"
  self:send(resp)
  -- bytes already read past the HTTP header (now in rbuf) are websocket frames;
  -- the unified rbuf is decoded by process() once state leaves "http".
  self.state = "ws"
  if path == "/control" then
    self.mode = "control"
  end
  -- Start the RFB handshake (video mode only).
  if self.mode == "rfb" then
    self:sendWS("RFB 003.008\n")
  end
end

-- processControl handles one JSON control message (power) from the toolbar.
function Viewer:processControl(text)
  local typ = text:match('"type"%s*:%s*"([^"]+)"')
  if typ == "power" then
    local action = text:match('"action"%s*:%s*"([^"]+)"')
    self.bridge:handlePower(self, action)
  elseif typ == "power.status" then
    self.bridge:handlePowerStatus(self)
  end
end

-- processRFB handles the RFB handshake and, once active, the client input.
function Viewer:processRFB()
  if self.state == "ws" then
    -- awaiting the 12-byte client version
    if #self.rfbbuf < 12 then return end
    self.rfbbuf = self.rfbbuf:sub(13)
    self:sendWS(string.char(1, 1)) -- security: None only
    self.state = "rfb-sec"
    return
  elseif self.state == "rfb-sec" then
    if #self.rfbbuf < 1 then return end
    self.rfbbuf = self.rfbbuf:sub(2)
    self:sendWS(string.char(0, 0, 0, 0)) -- SecurityResult OK
    self.state = "rfb-init"
    return
  elseif self.state == "rfb-init" then
    if #self.rfbbuf < 1 then return end
    self.rfbbuf = self.rfbbuf:sub(2)
    self:sendWS(rfb.serverInit(1024, 768, "RD450X KVM"))
    self.state = "active"
    self.bridge:onViewerActive(self)
    return
  end

  -- active: parse client messages
  while true do
    local consumed, msg, err = rfb.parseMessage(self.rfbbuf)
    if consumed == false then self:close(); return end
    if not consumed then return end
    self.rfbbuf = self.rfbbuf:sub(consumed + 1)

    if msg.type == rfb.msgSetEncodings then
      self.wantASPEED = false
      for _, e in ipairs(msg.encodings) do
        if e == rfb.encASPEED then self.wantASPEED = true end
      end
    elseif msg.type == rfb.msgFramebufferUpdateRequest then
      self.pending = true
      self.bridge:trySendBatch(self)
    elseif msg.type == rfb.msgKeyEvent then
      self.bridge:sinkKey(self, msg.keysym, msg.down)
    elseif msg.type == rfb.msgPointerEvent then
      self.bridge:sinkPointer(self, msg.x, msg.y, msg.buttons)
    elseif msg.type == rfb.msgClientCutText then
      self.bridge:sinkCutText(self, msg.text)
    end
  end
end

-- ---------------------------------------------------------------- bridge
local Bridge = {}
Bridge.__index = Bridge

function M.run(cfg)
  local b = setmetatable({
    cfg      = cfg,
    stream   = stream.new(),
    viewers  = {},
    bmc      = nil,
    sink     = nil, -- HID sink, wired once the BMC connects
    listen   = nil,
    running  = true,
    lastKA   = 0,
    testSeq  = 0,
  }, Bridge)
  local ok, err = b:_setup()
  if not ok then
    b:_cleanup()
    return nil, err
  end
  b:_installSignalHandlers()
  local ret = b:_loop()
  b:_cleanup()
  return ret
end

-- _installSignalHandlers makes SIGTERM/SIGINT stop the loop, so procd can shut
-- the bridge down gracefully (releasing the BMC web session via _cleanup).
function Bridge:_installSignalHandlers()
  local okP, posix = pcall(require, "posix.signal")
  if not okP then return end
  pcall(function()
    posix.signal(posix.SIGTERM, function() self.running = false end)
    posix.signal(posix.SIGINT, function() self.running = false end)
  end)
end

-- _cleanup tears down the BMC client (logout) and listeners so a stopped bridge
-- does not hold a session on the card's tiny pool.
function Bridge:_cleanup()
  if self.bmc then
    pcall(function() self.bmc:close() end)
    self.bmc = nil
  end
  for _, v in ipairs(self.viewers) do
    pcall(function() v:close() end)
  end
  self.viewers = {}
  if self.listen then
    pcall(function() self.listen:close() end)
    self.listen = nil
  end
end

function Bridge:_setup()
  local host, port = self.cfg.listen:match("^(.-):(%d+)$")
  host = (host == "" or host == "*" or host == "0.0.0.0") and "*" or host
  self.port = tonumber(port)
  local master = socket.bind(host, tonumber(port))
  if not master then
    return nil, "bind failed: " .. (self.cfg.listen or "")
  end
  master:settimeout(0)
  self.listen = master

  -- Optional server-side TLS (serves the console over HTTPS with the same cert
  -- uhttpd uses, so the browser trusts it and the LuCI launch flow works).
  if self.cfg.tlsCert and self.cfg.tlsKey then
    local ctx = ssl.newcontext({
      mode = "server", protocol = "tlsv1_2",
      certificate = self.cfg.tlsCert, key = self.cfg.tlsKey,
      verify = "none", options = "all",
    })
    if not ctx then return nil, "TLS context setup failed" end
    self.tlsCtx = ctx
  end

  -- Console access is authenticated unless explicitly disabled (--no-auth, used
  -- by local test-pattern runs). The secret is shared with the LuCI launcher.
  if not self.cfg.noAuth then
    self.authSecret = auth.secret(self.cfg.authSecretPath)
    if not self.authSecret then
      return nil, "auth secret unavailable (pass --no-auth to disable)"
    end
    self.usedTickets = {} -- nonce → true (single-use launch tickets)
  end

  if self.cfg.host and self.cfg.user and self.cfg.password then
    self:_connectBMC()
  else
    -- no credentials: test pattern (periodic synthetic frames)
    print("bridge: no BMC credentials — serving test pattern")
  end
  return true
end

-- ---- console authentication ------------------------------------------------
-- The launch URL carries a one-time ticket (?auth=…); redeeming it (once) mints
-- the HttpOnly session cookie that the WebSocket upgrade requires. If auth is
-- disabled (test mode) every check passes.

function Bridge:authEnabled()
  return self.authSecret ~= nil
end

-- sessionFromCookie reports whether the request carries a valid session cookie.
function Bridge:sessionFromCookie(cookieHeader)
  if not self.authSecret or not cookieHeader then return false end
  local v = cookieHeader:match("rd450x_session=([^;]*)")
  if not v then return false end
  v = v:gsub("^%s+", ""):gsub("%s+$", "")
  return auth.verifySession(self.authSecret, self.port, v)
end

-- mintSessionFromTicket redeems a launch ticket and returns a fresh session
-- cookie value, or nil (bad/expired/replayed ticket).
function Bridge:mintSessionFromTicket(query)
  if not self.authSecret or not query then return nil end
  local t = query:match("^auth=([^&]+)") or query:match("&auth=([^&]+)")
  if not t then return nil end
  if not auth.verify(self.authSecret, self.port, t, os.time()) then return nil end
  local nonce = t:match("^(%x+)%.")
  if not nonce or self.usedTickets[nonce] then return nil end
  self.usedTickets[nonce] = true
  return auth.signSession(self.authSecret, self.port)
end

-- _connectBMC establishes (and, on loss, re-establishes) the BMC connection with
-- a 5s retry, mirroring the Go connectBMC. Frames feed the shared stream.
function Bridge:_connectBMC()
  local cfg = self.cfg
  local c, err = bmc.connect({
    host = cfg.host, port = cfg.port or 7582, user = cfg.user,
  }, cfg.password)
  if not c then
    print("bridge: BMC connect failed: " .. tostring(err) .. " (retrying in 5s)")
    self.nextReconnect = socket.gettime() + 5
    return
  end
  self.bmc = c -- state "handshake"; the event loop drives it and wires it on "stream"
  self.nextReconnect = nil
end

-- _wireBMC attaches the HID sink and frame callback once the IVTP handshake
-- completes (state "stream"). Called from the event loop, never blocks.
function Bridge:_wireBMC()
  local c = self.bmc
  if not c then return end
  self.sink = hid.newSink(function(report) if self.bmc then self.bmc:sendHID(report) end end)
  c:setOnFrame(function(frame)
    -- frame = 86-byte header + compressed tile data; relay as-is (browser decodes)
    self.stream:publish(1024, 768, frame)
    self:_pushAll()
  end)
  print("bridge: connected to BMC " .. self.cfg.host .. ":" .. (self.cfg.port or 7582))
end

function Bridge:_bmcLost()
  if self.bmc then
    pcall(function() self.bmc:close() end)
    self.bmc = nil
    self.sink = nil
  end
  self.stream:reset()
  self.nextReconnect = socket.gettime() + 5
  print("bridge: BMC session lost — reconnecting in 5s")
end

function Bridge:removeViewer(v)
  for i, x in ipairs(self.viewers) do
    if x == v then table.remove(self.viewers, i); return end
  end
end

-- onViewerActive is a hook called once a viewer completes the RFB handshake.
-- Viewers are already tracked from accept time, so this is only for lifecycle
-- logging / lazy-connect hooks (currently a no-op).
function Bridge:onViewerActive(v) end

-- trySendBatch pushes the next batch to a viewer with a pending update request.
function Bridge:trySendBatch(v)
  if v.closed or not v.pending then return end
  local batch, cursor, epoch = self.stream:nextBatch(v.cursor, 8)
  if epoch ~= v.epoch then v.cursor, v.epoch = 0, epoch end
  if not batch then return end -- nothing available yet; wait for publish
  v.cursor = cursor
  v.pending = false
  v:sendWS(rfb.aspeedUpdate(batch.w, batch.h, batch.frames, batch.reset))
end

-- _pushAll pushes newly published frames to every active viewer with a pending
-- request (and, for the test pattern, refreshes).
function Bridge:_pushAll()
  for _, v in ipairs(self.viewers) do
    if v.pending then self:trySendBatch(v) end
  end
end

function Bridge:sinkKey(v, keysym, down) if self.sink then self.sink:keyEvent(keysym, down) end end
function Bridge:sinkPointer(v, x, y, buttons) if self.sink then self.sink:pointerEvent(x, y, buttons) end end
function Bridge:sinkCutText(v, text) if self.sink then self.sink:cutText(text) end end

-- handlePower issues a chassis power command (blocking; power is infrequent).
function Bridge:handlePower(v, action)
  if not self.cfg.host or not self.cfg.user or not self.cfg.password then
    v:sendWS(jsonEncode({ type = "power.result", action = action or "", error = "power control unavailable (no BMC credentials)" }))
    return
  end
  local ok, err = power.perform(self.cfg.host, 623, self.cfg.user, self.cfg.password, action)
  if ok then
    v:sendWS(jsonEncode({ type = "power.result", action = action, ok = true }))
  else
    v:sendWS(jsonEncode({ type = "power.result", action = action, error = tostring(err) }))
  end
end

function Bridge:handlePowerStatus(v)
  if not self.cfg.host or not self.cfg.user or not self.cfg.password then
    v:sendWS(jsonEncode({ type = "power.status", error = "unavailable" }))
    return
  end
  local on, err = power.status(self.cfg.host, 623, self.cfg.user, self.cfg.password)
  if on == nil then
    v:sendWS(jsonEncode({ type = "power.status", error = tostring(err) }))
  else
    v:sendWS(jsonEncode({ type = "power.status", ok = true, on = on }))
  end
end

-- _testPattern publishes synthetic changing frames so the pipeline is verifiable
-- end-to-end without a BMC. Each frame is a trivial ASPEED header + tile.
function Bridge:_testPattern()
  self.testSeq = self.testSeq + 1
  -- A minimal frame: 86-byte header is not decoded here (browser side), but a
  -- real frame must carry the codec header. For the test pattern we publish an
  -- empty-bodied frame — the JS decoder will reject it, which is fine for smoke
  -- testing the transport path.
  self.stream:publish(1024, 768, "TESTFRAME:" .. self.testSeq)
  self:_pushAll()
end

-- ---------------------------------------------------------------- loop
function Bridge:_loop()
  local step = 0
  while self.running do
    step = step + 1
    -- test pattern / keepalive timers
    if not self.cfg.host then
      if step % 10 == 0 then self:_testPattern() end
    end
    -- Keepalive only once the session is active (not during the handshake).
    if self.bmc and self.bmc.state == "stream"
      and socket.gettime() - self.lastKA >= bmc.keepAliveInterval then
      self.bmc:keepAlive()
      self.lastKA = socket.gettime()
    end
    -- Async handshake: wire the sink/frames on completion, time out if stuck.
    if self.bmc then
      if self.bmc.state == "stream" and not self.sink then
        self:_wireBMC()
      elseif self.bmc.state == "handshake"
        and socket.gettime() > self.bmc.handshakeDeadline then
        print("bridge: BMC handshake timeout")
        self:_bmcLost()
      end
    end
    if self.nextReconnect and socket.gettime() >= self.nextReconnect then
      if self.cfg.host and self.cfg.user and self.cfg.password then
        self:_connectBMC()
      end
    end

    local readfds = { self.listen }
    local writefds = {}
    if self.bmc then
      readfds[#readfds + 1] = self.bmc.raw
      if self.bmc:wantWrite() then writefds[#writefds + 1] = self.bmc.raw end
    end
    for _, v in ipairs(self.viewers) do
      if not v.closed then
        readfds[#readfds + 1] = v.sock
        if v:wantWrite() then writefds[#writefds + 1] = v.sock end
      end
    end

    socket.select(readfds, writefds, 0.1)

    for _, s in ipairs(readfds) do
      if s == self.listen then
        local csock = self.listen:accept()
        if csock then
          csock:settimeout(0)
          local sock = csock
          if self.tlsCtx then
            sock = ssl.wrap(csock, self.tlsCtx)
            sock:settimeout(0)
          end
          local v = M.newViewer(sock, self)
          if self.tlsCtx then v.tlsHandshaking = true end
          self.viewers[#self.viewers + 1] = v
        end
      elseif self.bmc and s == self.bmc.raw then
        local ok, err = self.bmc:onReadable()
        if not ok then
          print("bridge: bmc read: " .. tostring(err))
          self:_bmcLost()
        end
      else
        for _, v in ipairs(self.viewers) do
          if not v.closed and s == v.sock then v:onReadable() end
        end
      end
    end
    for _, s in ipairs(writefds) do
      if self.bmc and s == self.bmc.raw then
        self.bmc:onWritable()
      else
        for _, v in ipairs(self.viewers) do
          if not v.closed and s == v.sock then v:onWritable() end
        end
      end
    end

    -- prune closed viewers
    local live = {}
    for _, v in ipairs(self.viewers) do
      if not v.closed then live[#live + 1] = v end
    end
    self.viewers = live
  end
  return "stopped"
end

return M
