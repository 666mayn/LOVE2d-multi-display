-- Non-blocking, length-prefixed message framing over a LuaSocket TCP socket.
local PREFIX = (...):match("^(.-)[^%.]+$") or ""
local serial = require(PREFIX .. "serial")

local M = {}
local Conn = {}
Conn.__index = Conn

local CHUNK = 8192
local READ_BUDGET = 4 * 1024 * 1024   -- max bytes read per poll
local MAX_QUEUE = 32 * 1024 * 1024    -- drop a peer that stops reading
local MAX_FRAME = 8 * 1024 * 1024

function M.wrap(sock)
  sock:settimeout(0)
  pcall(sock.setoption, sock, "tcp-nodelay", true)
  return setmetatable({
    sock = sock, closed = false, maxFrame = MAX_FRAME,
    parts = {}, length = 0, need = nil,
    queue = {}, queued = 0, offset = 1,
  }, Conn)
end

function Conn:close(reason)
  if self.closed then return end
  self.closed = true
  self.reason = reason or "closed"
  -- Spawned windows can inherit socket handles, so close() alone may not end the
  -- connection. shutdown() does.
  pcall(self.sock.shutdown, self.sock, "both")
  pcall(self.sock.close, self.sock)
  self.queue, self.queued = {}, 0
end

function Conn:send(message)
  if self.closed then return false, "closed" end
  local payload, err = serial.encode(message)
  if not payload then return false, err end
  if #payload > MAX_FRAME then return false, "message too large" end
  local frame = #payload .. "\n" .. payload
  self.queue[#self.queue + 1] = frame
  self.queued = self.queued + #frame
  if self.queued > MAX_QUEUE then
    self:close("send queue overflow")
    return false, self.reason
  end
  self:flush()
  return true
end

function Conn:flush()
  while not self.closed and self.queue[1] do
    local frame = self.queue[1]
    local last, err, partial = self.sock:send(frame, self.offset)
    if last then
      table.remove(self.queue, 1)
      self.queued = self.queued - #frame
      self.offset = 1
    elseif err == "timeout" then
      if partial and partial >= self.offset then self.offset = partial + 1 end
      return
    else
      self:close(err)
    end
  end
end

--- Push out whatever is still queued, waiting up to `seconds` for a slow reader, so a final message (a window's last
--- state, handed over as it closes) is not cut off by close(). Blocks, so call it only just before a graceful close.
function Conn:drain(seconds)
  if self.closed or not self.queue[1] then return end
  pcall(self.sock.settimeout, self.sock, seconds or 1)
  while self.queue[1] do
    local frame = self.queue[1]
    local last, err, partial = self.sock:send(frame, self.offset)
    if last then
      table.remove(self.queue, 1)
      self.queued = self.queued - #frame
      self.offset = 1
    else
      if partial and partial >= self.offset then self.offset = partial + 1 end
      if err ~= "timeout" then self:close(err) end
      break                                -- a timeout already waited the full period: give up
    end
  end
  if not self.closed then pcall(self.sock.settimeout, self.sock, 0) end
end

-- Pull complete frames out of the receive buffer.
local function parse(self, messages, limit)
  if self.length == 0 or (self.need and self.length < self.need) then return end
  local buffer = table.concat(self.parts)
  local pos, size = 1, #buffer
  while #messages < limit do
    if not self.need then
      local newline = buffer:find("\n", pos, true)
      if not newline then
        if size - pos + 1 > 9 then self:close("bad frame header") end
        break
      end
      local digits = buffer:sub(pos, newline - 1)
      if #digits > 8 or not digits:match("^%d+$") or tonumber(digits) > self.maxFrame then
        self:close("bad frame header")
        break
      end
      self.need = tonumber(digits)
      pos = newline + 1
    end
    if size - pos + 1 < self.need then break end
    local ok, message = serial.decode(buffer:sub(pos, pos + self.need - 1))
    pos = pos + self.need
    self.need = nil
    if not ok or type(message) ~= "table" then
      self:close("bad message")
      break
    end
    messages[#messages + 1] = message
  end
  local rest = buffer:sub(pos)
  self.parts, self.length = { rest }, #rest
end

--- Returns a list of complete messages. `limit` caps how many are returned,
--- which lets the host check authentication before parsing anything further.
function Conn:receive(limit)
  local messages = {}
  limit = limit or math.huge
  if self.closed then return messages end
  local budget, eof = READ_BUDGET, nil
  while budget > 0 do
    local data, err, partial = self.sock:receive(CHUNK)
    local chunk = data or partial
    if chunk and #chunk > 0 then
      self.parts[#self.parts + 1] = chunk
      self.length = self.length + #chunk
      budget = budget - #chunk
      -- Unauthenticated peers are not allowed to make us buffer much.
      if self.length > self.maxFrame + 16 then break end
    end
    if err then
      if err ~= "timeout" then eof = err end
      break
    end
  end
  parse(self, messages, limit)
  if eof then self:close(eof) end
  return messages
end

return M
