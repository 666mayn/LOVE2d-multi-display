-- Host-authoritative replicated key/value store plus events.
-- Host and peer expose the same methods: get, set, default, on, emit, listen, poll.
local PREFIX = (...):match("^(.-)[^%.]+$") or ""
local serial = require(PREFIX .. "serial")
local net = require(PREFIX .. "net")

local M = {}
M.PROTOCOL = 1

local MAX_VALUE = 1024 * 1024
local HELLO_LIMIT = 1024
local HELLO_TIMEOUT = 5
local MAX_PENDING = 16

---------------------------------------------------------------- shared base
local Base = {}

local function init(self)
  self.state, self.watchers, self.listeners = {}, {}, {}
end

local function subscribe(map, name, fn)
  assert(type(name) == "string", "name must be a string")
  assert(type(fn) == "function", "callback must be a function")
  local list = map[name]
  if not list then list = {}; map[name] = list end
  local entry = { fn = fn }
  list[#list + 1] = entry
  return function()
    for i = #list, 1, -1 do
      if list[i] == entry then table.remove(list, i) end
    end
  end
end

local function fire(map, name, a, b, c)
  local list = map[name]
  if not list then return end
  local snapshot = {}
  for i = 1, #list do snapshot[i] = list[i] end
  for i = 1, #snapshot do snapshot[i].fn(a, b, c) end
end

--- Treat returned tables as read-only; call set() with the new value to change them.
function Base:get(key) return self.state[key] end

function Base:on(key, fn) return subscribe(self.watchers, key, fn) end

function Base:listen(name, fn) return subscribe(self.listeners, name, fn) end

function Base:default(key, value)
  if self.state[key] == nil then return self:set(key, value) end
  return true
end

local function prepare(self, key, value)
  assert(type(key) == "string", "key must be a string")
  local kind = type(value)
  if kind ~= "table" and self.state[key] == value then return false end
  local ok, copy, size = serial.copy(value)
  if not ok then return nil, copy end
  if size > MAX_VALUE then return nil, "value too large" end
  return true, copy
end

local function apply(self, key, value, origin)
  self.state[key] = value
  fire(self.watchers, key, value, key, origin)
end

---------------------------------------------------------------- host
local Host = setmetatable({}, { __index = Base })
Host.__index = Host

--- opts: validate(key, value, peer), authorize(peer, hello), onJoin, onLeave, onControl
function M.host(opts)
  local self = setmetatable({ opts = opts or {}, peers = {}, pending = {}, name = "host" }, Host)
  init(self)
  return self
end

function Host:listenOn(socket, token, port)
  assert(type(token) == "string" and #token >= 8, "a session token is required")
  local server, err = socket.tcp()
  if not server then return nil, err end
  local ok
  ok, err = server:bind("127.0.0.1", port or 0)
  if ok then ok, err = server:listen(MAX_PENDING) end
  if not ok then server:close(); return nil, err end
  server:settimeout(0)
  local _, boundPort = server:getsockname()
  self.socket, self.server, self.token = socket, server, token
  self.port = tonumber(boundPort)
  return self.port
end

local function broadcast(self, message, except)
  for name, conn in pairs(self.peers) do
    if name ~= except then conn:send(message) end
  end
end

function Host:set(key, value)
  local changed, copy = prepare(self, key, value)
  if changed == nil then return false, copy end
  if not changed then return true end
  self.state[key] = copy
  broadcast(self, { t = "set", k = key, v = copy })
  fire(self.watchers, key, copy, key, "host")
  return true
end

function Host:emit(name, data)
  assert(type(name) == "string", "event name must be a string")
  broadcast(self, { t = "event", n = name, d = data, from = "host" })
  fire(self.listeners, name, data, "host")
  return true
end

--- Send a private control message to one peer.
function Host:send(peer, data)
  local conn = self.peers[peer]
  if not conn then return false, "not connected" end
  return conn:send({ t = "ctl", d = data })
end

function Host:isConnected(peer) return self.peers[peer] ~= nil end

--- Drop a peer without firing onLeave.
function Host:disconnect(peer)
  local conn = self.peers[peer]
  if not conn then return end
  self.peers[peer] = nil
  conn:flush()
  conn:close("disconnected by host")
end

local function handle(self, name, m)
  if m.t == "set" and type(m.k) == "string" then
    local validate = self.opts.validate
    local accepted = not validate or validate(m.k, m.v, name) ~= false
    if accepted then
      self.state[m.k] = m.v
      broadcast(self, { t = "set", k = m.k, v = m.v }, name)
    end
    local conn = self.peers[name]
    if conn then
      local ack = { t = "ack", k = m.k, ok = accepted }
      if not accepted then ack.v = self.state[m.k] end
      conn:send(ack)
    end
    if accepted then fire(self.watchers, m.k, m.v, m.k, name) end
  elseif m.t == "event" and type(m.n) == "string" then
    broadcast(self, { t = "event", n = m.n, d = m.d, from = name }, name)
    fire(self.listeners, m.n, m.d, name)
  elseif m.t == "ctl" and self.opts.onControl then
    self.opts.onControl(name, m.d)
  end
end

local function admit(self, conn, hello)
  local name = hello.name
  if hello.t ~= "hello" or hello.token ~= self.token or hello.proto ~= M.PROTOCOL
    or type(name) ~= "string" or name == "host" or self.peers[name]
    or (self.opts.authorize and not self.opts.authorize(name, hello)) then
    conn:close("rejected")
    return false
  end
  conn.maxFrame = 8 * 1024 * 1024
  self.peers[name] = conn
  for key, value in pairs(self.state) do conn:send({ t = "init", k = key, v = value }) end
  conn:send({ t = "ready" })
  if self.opts.onJoin then self.opts.onJoin(name) end
  return true
end

function Host:poll()
  if not self.server then return end
  local now = self.socket.gettime()
  while #self.pending < MAX_PENDING do
    local client = self.server:accept()
    if not client then break end
    local conn = net.wrap(client)
    conn.maxFrame = HELLO_LIMIT
    self.pending[#self.pending + 1] = { conn = conn, since = now }
  end

  for i = #self.pending, 1, -1 do
    local p = self.pending[i]
    local hello = p.conn:receive(1)[1]
    if hello then
      table.remove(self.pending, i)
      admit(self, p.conn, hello)
    elseif p.conn.closed or now - p.since > HELLO_TIMEOUT then
      p.conn:close("handshake failed")
      table.remove(self.pending, i)
    end
  end

  local names = {}
  for name in pairs(self.peers) do names[#names + 1] = name end
  for _, name in ipairs(names) do
    local conn = self.peers[name]
    if conn then
      for _, m in ipairs(conn:receive()) do
        if self.peers[name] ~= conn then break end
        handle(self, name, m)
      end
      if self.peers[name] == conn then
        conn:flush()
        if conn.closed then
          self.peers[name] = nil
          if self.opts.onLeave then self.opts.onLeave(name, conn.reason) end
        end
      end
    end
  end
end

function Host:close()
  for name, conn in pairs(self.peers) do
    conn:send({ t = "bye" })
    conn:close("host closed")
    self.peers[name] = nil
  end
  for _, p in ipairs(self.pending) do p.conn:close("host closed") end
  self.pending = {}
  if self.server then self.server:close(); self.server = nil end
end

---------------------------------------------------------------- peer
local Peer = setmetatable({}, { __index = Base })
Peer.__index = Peer

--- opts: port, token, name, extra (table), onReady, onControl, onClose
function M.connect(socket, opts)
  local client, err = socket.tcp()
  if not client then return nil, err end
  client:settimeout(2)
  local ok
  ok, err = client:connect("127.0.0.1", opts.port)
  if not ok then client:close(); return nil, err end
  local self = setmetatable({ opts = opts, name = opts.name, dirty = {}, ready = false }, Peer)
  init(self)
  self.conn = net.wrap(client)
  local hello = { t = "hello", token = opts.token, name = opts.name, proto = M.PROTOCOL }
  for k, v in pairs(opts.extra or {}) do
    if hello[k] == nil then hello[k] = v end
  end
  self.conn:send(hello)
  return self
end

function Peer:set(key, value)
  local changed, copy = prepare(self, key, value)
  if changed == nil then return false, copy end
  if not changed then return true end
  local sent, err = self.conn:send({ t = "set", k = key, v = copy })
  if not sent then return false, err end
  self.dirty[key] = (self.dirty[key] or 0) + 1
  apply(self, key, copy, self.name)
  return true
end

function Peer:emit(name, data)
  assert(type(name) == "string", "event name must be a string")
  local sent, err = self.conn:send({ t = "event", n = name, d = data })
  fire(self.listeners, name, data, self.name)
  return sent, err
end

function Peer:send(data) return self.conn:send({ t = "ctl", d = data }) end

function Peer:poll()
  if self.closed then return end
  for _, m in ipairs(self.conn:receive()) do
    if (m.t == "set" or m.t == "init") and type(m.k) == "string" then
      -- While our own writes are in flight, the host's ack settles the order.
      if not self.dirty[m.k] then apply(self, m.k, m.v, "host") end
    elseif m.t == "ack" and type(m.k) == "string" then
      local n = (self.dirty[m.k] or 1) - 1
      self.dirty[m.k] = n > 0 and n or nil
      if not m.ok and not self.dirty[m.k] then apply(self, m.k, m.v, "host") end
    elseif m.t == "event" and type(m.n) == "string" then
      fire(self.listeners, m.n, m.d, m.from)
    elseif m.t == "ready" then
      self.ready = true
      if self.opts.onReady then self.opts.onReady() end
    elseif m.t == "ctl" and self.opts.onControl then
      self.opts.onControl(m.d)
    elseif m.t == "bye" then
      self.conn:close("host closed")
    end
  end
  self.conn:flush()
  if self.conn.closed then
    self.closed = true
    if self.opts.onClose then self.opts.onClose(self.conn.reason) end
  end
end

function Peer:close()
  self.closed = true
  self.conn:drain(1)       -- a last big message (a window's final state) must not be cut off
  self.conn:close("closed by peer")
end

return M
