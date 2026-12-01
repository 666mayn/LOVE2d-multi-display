-- Dockable multi-display tool host. The same code runs in the main window and
-- in each popped-out window; command-line flags decide each process's role.
local PREFIX = (...):match("^(.-)[^%.]+$") or ""
local serial = require(PREFIX .. "serial")
local sync = require(PREFIX .. "sync")
local layout = require(PREFIX .. "layout")
local display = require(PREFIX .. "display")
local spawn = require(PREFIX .. "spawn")
local boot = require(PREFIX .. "boot")

local floor = math.floor
local unpack = unpack or table.unpack

local Dock = {}
Dock.__index = Dock

local THEME = {
  background = { 0.07, 0.08, 0.10 }, pane = { 0.11, 0.12, 0.15 },
  header = { 0.16, 0.18, 0.22 }, headerFocus = { 0.20, 0.27, 0.38 },
  text = { 0.88, 0.90, 0.93 }, muted = { 0.55, 0.59, 0.66 },
  splitter = { 0.04, 0.05, 0.06 }, accent = { 0.35, 0.65, 1.00 },
}

local DRAG_THRESHOLD = 8

local function inside(r, x, y)
  return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h
end

local function isGeometry(g)
  if type(g) ~= "table" then return false end
  for _, k in ipairs({ "display", "x", "y", "w", "h" }) do
    local v = g[k]
    if type(v) ~= "number" or v ~= v or v < -100000 or v > 100000 then return false end
  end
  return true
end

local function randomHex(lv, socket, bytes)
  local out = {}
  local f = io.open("/dev/urandom", "rb")
  if f then
    local data = f:read(bytes)
    f:close()
    if data and #data == bytes then
      for i = 1, bytes do out[i] = string.format("%02x", data:byte(i)) end
      return table.concat(out)
    end
  end
  -- Fallback (Windows): not cryptographic. It guards against stray local
  -- connections, not against hostile software already running on the machine.
  local random = lv.math and lv.math.newRandomGenerator and lv.math.newRandomGenerator()
  local address = tonumber((tostring({}):match("0x(%x+)") or "0"):sub(-7), 16) or 0
  local seed = floor((socket.gettime() * 1000000) % 2147483647)
  if random then random:setSeed((seed + address) % 2147483647)
  else math.randomseed((seed + address) % 2147483647) end
  for i = 1, bytes do
    local n = random and random:random(0, 255) or math.random(0, 255)
    out[i] = string.format("%02x", n)
  end
  return table.concat(out)
end

--- opts:
---   tools    (required) id -> { title, new = function(ctx) return tool end,
---            minWidth, minHeight, window = { width, height } }
---   layout   one split tree, or
---   layouts  list of { minAspect, minWidth, tree }; first match wins
---   state    initial shared values (key -> value)
---   validate function(key, value, toolId) -> false to reject a window's write
---   area     function() -> x, y, w, h  (dock only part of the window)
---   persist  layout file name, or false      autoRestore, rememberWindow
---   placeholder (false hides the empty-dock screen)
---   executable (override the program used to open windows), spawnTimeout (10)
---   onError(message), theme, gap, headerHeight
--- A tool may define: update(dt), draw(w, h), resize(w, h), close(),
--- mousepressed, mousereleased, mousemoved, wheelmoved, keypressed,
--- keyreleased, textinput. Mouse coordinates are local to the tool.
--- ctx: id, windowed, get, set, default, emit, on(key, fn), listen(name, fn).
--- Keep anything that must survive pop-out/dock in the shared values.
function Dock.new(opts)
  assert(type(opts) == "table" and type(opts.tools) == "table", "opts.tools is required")
  local self = setmetatable({}, Dock)
  self.opts = opts
  self.love = opts.love or love
  self.socket = opts.socket or require("socket")
  self.args = opts.args or arg or {}
  self.child = boot.childInfo(self.args)
  self.isChild = self.child ~= nil
  self.theme = {}
  for k, v in pairs(THEME) do self.theme[k] = (opts.theme or {})[k] or v end
  self.gap = opts.gap or 5
  self.headerHeight = opts.headerHeight or 24

  self.tools, self.order = {}, {}
  for id, spec in pairs(opts.tools) do
    assert(type(id) == "string" and id:match("^[%w_%-]+$") and id ~= "host",
      "tool ids may only use letters, digits, _ and - (and cannot be 'host')")
    assert(type(spec.new) == "function", "tool '" .. id .. "' needs a new(ctx) function")
    self.tools[id] = { id = id, spec = spec, status = "docked" }
    self.order[#self.order + 1] = id
  end
  table.sort(self.order)

  if not self.isChild then
    local variants = opts.layouts
    if not variants then
      local tree = opts.layout
      if not tree then
        tree = { dir = "row" }
        for i, id in ipairs(self.order) do tree[i] = { tool = id } end
      end
      variants = { { tree = tree } }
    end
    self.variants = {}
    for i, v in ipairs(variants) do
      local tree = layout.clone(v.tree)
      layout.validate(tree, self.tools)
      self.variants[i] = { minAspect = v.minAspect, minWidth = v.minWidth, tree = tree }
    end
  end

  self.panes, self.splitters, self.geometry = {}, {}, {}
  self.launchCount, self.timer = 0, 0
  return self
end

function Dock:report(message)
  self.lastError = message
  self.errorUntil = self.socket.gettime() + 6
  if self.opts.onError then self.opts.onError(message)
  else print("[multidisplay] " .. message) end
end

---------------------------------------------------------------- tool instances
local function makeContext(self, tool, unsubscribers)
  local store = self.store
  return {
    id = tool.id, windowed = self.isChild, store = store,
    get = function(key) return store:get(key) end,
    set = function(key, value) return store:set(key, value) end,
    default = function(key, value) return store:default(key, value) end,
    emit = function(name, data) return store:emit(name, data) end,
    on = function(key, fn)
      local off = store:on(key, fn)
      unsubscribers[#unsubscribers + 1] = off
      return off
    end,
    listen = function(name, fn)
      local off = store:listen(name, fn)
      unsubscribers[#unsubscribers + 1] = off
      return off
    end,
  }
end

function Dock:createInstance(tool)
  if tool.instance then return tool.instance end
  tool.unsubscribers = {}
  tool.instance = tool.spec.new(makeContext(self, tool, tool.unsubscribers)) or {}
  tool.width, tool.height = nil, nil
  return tool.instance
end

function Dock:destroyInstance(tool)
  if not tool.instance then return end
  if tool.instance.close then tool.instance:close() end
  for _, off in ipairs(tool.unsubscribers) do off() end
  tool.instance, tool.unsubscribers = nil, nil
end

local function call(instance, name, ...)
  local fn = instance and instance[name]
  if fn then return true, fn(instance, ...) end
  return false
end

local function sizeTool(tool, w, h)
  if tool.instance and (tool.width ~= w or tool.height ~= h) then
    tool.width, tool.height = w, h
    call(tool.instance, "resize", w, h)
  end
end

---------------------------------------------------------------- window helpers
function Dock:windowGeometry()
  local lv = self.love
  if lv.window.isMinimized and lv.window.isMinimized() then return nil end
  local x, y, d = lv.window.getPosition()
  if x <= -20000 or y <= -20000 then return nil end
  local w, h = lv.graphics.getDimensions()
  return { display = d, x = floor(x), y = floor(y), w = floor(w), h = floor(h) }
end

local function sameGeometry(a, b)
  return a and b and a.display == b.display and a.x == b.x and a.y == b.y
    and a.w == b.w and a.h == b.h
end

---------------------------------------------------------------- load
function Dock:load()
  if self.isChild then return self:loadChild() end
  self.store = sync.host({
    validate = self.opts.validate,
    authorize = function(name, hello)
      local tool = self.tools[name]
      return tool ~= nil and tool.status == "launching" and hello.nonce == tool.nonce
    end,
    onJoin = function(name)
      self.tools[name].status = "windowed"
      self:destroyInstance(self.tools[name])
      self:touch()
    end,
    onLeave = function(name)
      local tool = self.tools[name]
      if tool then tool.status = "docked"; self:touch() end
    end,
    onControl = function(name, data)
      if type(data) == "table" and data.cmd == "geometry" and isGeometry(data.g) then
        self.geometry[name] = data.g
        self:touch()
      end
    end,
  })
  for key, value in pairs(self.opts.state or {}) do self.store:set(key, value) end

  local lv = self.love
  if spawn.supported(lv.system.getOS()) then
    local token = randomHex(lv, self.socket, 24)
    local port, err = self.store:listenOn(self.socket, token)
    if port then
      self.sessionFile = "md-session-" .. randomHex(lv, self.socket, 6) .. ".dat"
      local ok, writeError = lv.filesystem.write(self.sessionFile,
        serial.encode({ port = port, token = token }))
      if ok then self.canPopOut = true
      else self:report("cannot write session file: " .. tostring(writeError)) end
    else
      self:report("cannot start the local bridge: " .. tostring(err))
    end
  end

  self:restore()
  return self
end

function Dock:persistName()
  if self.opts.persist == false then return nil end
  return self.opts.persist or "multidisplay-layout.dat"
end

function Dock:touch() self.dirtyAt = self.dirtyAt or self.socket.gettime() end

function Dock:save()
  local name = self:persistName()
  if not name or self.isChild then return end
  local data = { version = 1, popped = {}, geometry = self.geometry, layouts = {},
                 window = self.hostGeometry }
  for id, tool in pairs(self.tools) do
    if tool.status ~= "docked" then data.popped[id] = true end
  end
  for i, v in ipairs(self.variants) do data.layouts[i] = v.tree end
  local encoded = serial.encode(data)
  if encoded then self.love.filesystem.write(name, encoded) end
  self.dirtyAt = nil
end

function Dock:restore()
  local name = self:persistName()
  if not name then return end
  local text = self.love.filesystem.read(name)
  if not text then return end
  local ok, data = serial.decode(text)
  if not ok or type(data) ~= "table" or data.version ~= 1 then return end
  if type(data.layouts) == "table" then
    for i, v in ipairs(self.variants) do layout.restore(v.tree, data.layouts[i]) end
  end
  if type(data.geometry) == "table" then
    for id, g in pairs(data.geometry) do
      if self.tools[id] and isGeometry(g) then self.geometry[id] = g end
    end
  end
  local lv = self.love
  if self.opts.rememberWindow ~= false and isGeometry(data.window)
    and not lv.window.getFullscreen() then
    local g = display.clampGeometry(lv, data.window)
    lv.window.updateMode(g.w, g.h, {})
    lv.window.setPosition(g.x, g.y, g.display)
    self.hostGeometry = g
  end
  if self.opts.autoRestore ~= false and type(data.popped) == "table" then
    for _, id in ipairs(self.order) do
      if data.popped[id] == true then self:popOut(id) end
    end
  end
end

---------------------------------------------------------------- pop out / dock
function Dock:defaultGeometry(tool)
  local lv = self.love
  local _, _, here = lv.window.getPosition()
  local others, open = {}, 0
  for i = 1, lv.window.getDisplayCount() do
    if i ~= here then others[#others + 1] = i end
  end
  for _, t in pairs(self.tools) do
    if t ~= tool and t.status ~= "docked" then open = open + 1 end
  end
  local target = #others > 0 and others[open % #others + 1] or here
  local dw, dh = lv.window.getDesktopDimensions(target)
  local size = tool.spec.window or {}
  local w, h = size.width or 640, size.height or 480
  local step = 32 * (#others > 0 and floor(open / #others) or open)
  return display.clampGeometry(lv, { display = target, w = w, h = h,
    x = floor((dw - w) / 2) + step, y = floor((dh - h) / 2) + step })
end

--- Move a tool into its own OS window. `geometry` = {display, x, y, w, h};
--- x and y are relative to that display and may point onto a neighbour.
function Dock:popOut(id, geometry)
  local tool = self.tools[id]
  if self.isChild or not tool then return false, "unknown tool" end
  if not self.canPopOut then return false, "pop-out windows are unavailable here" end
  if tool.status ~= "docked" then return false, "already popped out" end
  local g = geometry
  if not g then
    local saved = self.geometry[id]
    g = saved and display.clampGeometry(self.love, saved) or self:defaultGeometry(tool)
  end
  self.launchCount = self.launchCount + 1
  tool.nonce = tostring(self.launchCount)
  tool.status = "launching"
  tool.deadline = self.socket.gettime() + (self.opts.spawnTimeout or 10)
  local ok, err = spawn.launch(self.love, {
    executable = self.opts.executable, globalArgs = self.args, execute = self.opts.execute,
    toolArgs = {
      "--md-child=" .. id, "--md-session=" .. self.sessionFile, "--md-nonce=" .. tool.nonce,
      string.format("--md-geom=%d,%d,%d,%d,%d",
        floor(g.display), floor(g.x), floor(g.y), floor(g.w), floor(g.h)),
    },
  })
  if not ok then
    tool.status = "docked"
    self:report("could not open '" .. id .. "': " .. tostring(err))
    return false, err
  end
  self:touch()
  return true
end

--- Close a tool's window and return it to its pane.
function Dock:dockIn(id)
  local tool = self.tools[id]
  if self.isChild or not tool or tool.status == "docked" then return false end
  if self.store:isConnected(id) then
    self.store:send(id, { cmd = "close" })
    self.store:disconnect(id)
  end
  tool.status = "docked"
  self:touch()
  return true
end

function Dock:dockAll()
  for _, id in ipairs(self.order) do self:dockIn(id) end
end

function Dock:status(id) return self.tools[id] and self.tools[id].status end

--- True while at least one tool occupies the main window.
function Dock:hasDocked() return #self.panes > 0 end

---------------------------------------------------------------- layout
function Dock:area()
  if self.opts.area then
    local x, y, w, h = self.opts.area()
    return { x = x, y = y, w = w, h = h }
  end
  local w, h = self.love.graphics.getDimensions()
  return { x = 0, y = 0, w = w, h = h }
end

function Dock:relayout()
  local area = self:area()
  local w, h = self.love.graphics.getDimensions()
  -- Variants are chosen by the whole window's shape, then fitted to the area.
  local variant = layout.pick(self.variants, w, h)
  self.variant = variant
  self.rect = area
  self.panes, self.splitters = layout.compute(variant.tree, area, {
    gap = self.gap,
    visible = function(id) return self.tools[id].status ~= "windowed" end,
    minOf = function(id)
      local s = self.tools[id].spec
      return s.minWidth or 160, (s.minHeight or 100) + self.headerHeight
    end,
  })
  for _, pane in ipairs(self.panes) do
    local hh = math.min(self.headerHeight, pane.h)
    pane.header = { x = pane.x, y = pane.y, w = pane.w, h = hh }
    pane.body = { x = pane.x, y = pane.y + hh, w = pane.w, h = pane.h - hh }
    pane.button = { x = pane.x + pane.w - hh, y = pane.y, w = hh, h = hh }
  end
end

local function paneById(self, id)
  for _, pane in ipairs(self.panes) do
    if pane.id == id then return pane end
  end
end

local function paneAt(self, x, y)
  for _, pane in ipairs(self.panes) do
    if inside(pane, x, y) then return pane end
  end
end

---------------------------------------------------------------- update
function Dock:update(dt)
  if self.isChild then return self:updateChild(dt) end
  self.store:poll()
  local now = self.socket.gettime()
  for id, tool in pairs(self.tools) do
    if tool.status == "launching" and now > tool.deadline then
      tool.status = "docked"
      self:report("window for '" .. id .. "' did not connect in time")
      self:touch()
    end
  end
  self:relayout()
  local shown = {}
  for _, pane in ipairs(self.panes) do
    local tool = self.tools[pane.id]
    if tool.status == "docked" then
      shown[pane.id] = true
      self:createInstance(tool)
      sizeTool(tool, pane.body.w, pane.body.h)
    end
  end
  for _, id in ipairs(self.order) do
    local tool = self.tools[id]
    if shown[id] then call(tool.instance, "update", dt)
    else self:destroyInstance(tool) end
  end
  self.timer = self.timer + dt
  if self.timer >= 0.5 then
    self.timer = 0
    if not self.love.window.getFullscreen() then
      local g = self:windowGeometry()
      if g and not sameGeometry(g, self.hostGeometry) then
        self.hostGeometry = g
        self:touch()
      end
    end
  end
  if self.dirtyAt and now - self.dirtyAt > 1 then self:save() end
end

---------------------------------------------------------------- draw
local function color(self, name) self.love.graphics.setColor(self.theme[name]) end

local function label(self, text, x, y, w, align)
  self.love.graphics.printf(text, x, y, math.max(w, 1), align or "left")
end

local function drawBody(self, tool, body)
  if body.w <= 0 or body.h <= 0 then return end
  local g = self.love.graphics
  g.push("all")
  g.intersectScissor(body.x, body.y, body.w, body.h)
  g.translate(body.x, body.y)
  g.setColor(1, 1, 1, 1)
  call(tool.instance, "draw", body.w, body.h)
  g.pop()
end

local function textY(self, r)
  return r.y + floor((r.h - self.love.graphics.getFont():getHeight()) / 2)
end

function Dock:draw()
  if self.isChild then return self:drawChild() end
  if not self.rect then self:relayout() end
  local g = self.love.graphics
  g.push("all")
  g.origin()
  local placeholder = self.opts.placeholder ~= false
  if #self.panes > 0 or placeholder then
    color(self, "background")
    g.rectangle("fill", self.rect.x, self.rect.y, self.rect.w, self.rect.h)
  end
  self.chips = {}
  if #self.panes == 0 and placeholder then
    local x, y = self.rect.x + 24, self.rect.y + 24
    color(self, "muted")
    label(self, "All tools are in their own windows. Click one to dock it:", x, y, self.rect.w - 48)
    for _, id in ipairs(self.order) do
      if self.tools[id].status == "windowed" then
        y = y + 44
        local chip = { id = id, x = x, y = y, w = math.min(240, self.rect.w - 48), h = 32 }
        self.chips[#self.chips + 1] = chip
        color(self, "header")
        g.rectangle("fill", chip.x, chip.y, chip.w, chip.h, 4, 4)
        color(self, "text")
        label(self, self.tools[id].spec.title or id, chip.x, textY(self, chip), chip.w, "center")
      end
    end
  end
  for _, pane in ipairs(self.panes) do
    local tool = self.tools[pane.id]
    color(self, "pane")
    g.rectangle("fill", pane.x, pane.y, pane.w, pane.h)
    color(self, self.focused == pane.id and "headerFocus" or "header")
    g.rectangle("fill", pane.header.x, pane.header.y, pane.header.w, pane.header.h)
    g.push("all")
    g.intersectScissor(pane.header.x, pane.header.y,
      math.max(0, pane.header.w - pane.button.w), pane.header.h)
    color(self, "text")
    g.print(tool.spec.title or pane.id, pane.x + 8, textY(self, pane.header))
    g.pop()
    if self.canPopOut and tool.status == "docked" then
      -- "Open in new window" icon, drawn so no special font glyph is needed.
      local b = pane.button
      local s = floor(b.h * 0.36)
      local cx, cy = b.x + floor((b.w - s) / 2), b.y + floor((b.h - s) / 2)
      color(self, "muted")
      g.rectangle("line", cx - 2, cy + 2, s, s)
      color(self, "accent")
      g.rectangle("line", cx + 2, cy - 2, s, s)
    end
    if tool.status == "launching" then
      color(self, "muted")
      label(self, "Opening window...", pane.body.x, pane.body.y + 16, pane.body.w, "center")
    elseif tool.instance then
      drawBody(self, tool, pane.body)
    end
  end
  color(self, "splitter")
  for _, s in ipairs(self.splitters) do g.rectangle("fill", s.x, s.y, s.w, s.h) end
  local drag = self.drag
  if drag and drag.kind == "pane" and drag.moved then
    local mx, my = self.love.mouse.getPosition()
    local target = paneAt(self, mx, my)
    if target and target.id ~= drag.id then
      color(self, "accent")
      g.setLineWidth(3)
      g.rectangle("line", target.x + 2, target.y + 2, target.w - 4, target.h - 4)
    end
    color(self, "text")
    g.print((self.tools[drag.id].spec.title or drag.id) ..
      (target and "  (drop to swap)" or "  (release to pop out)"), mx + 14, my + 14)
  end
  if self.lastError and self.socket.gettime() < self.errorUntil then
    color(self, "header")
    g.rectangle("fill", self.rect.x, self.rect.y + self.rect.h - 30, self.rect.w, 30)
    color(self, "text")
    label(self, self.lastError, self.rect.x + 8, self.rect.y + self.rect.h - 22, self.rect.w - 16)
  end
  g.pop()
end

---------------------------------------------------------------- input
local function forwardMouse(self, tool, pane, name, x, y, ...)
  return call(tool.instance, name, x - pane.body.x, y - pane.body.y, ...)
end

function Dock:mousepressed(x, y, button, ...)
  if self.isChild then return self:mousepressedChild(x, y, button, ...) end
  if button == 1 then
    for _, chip in ipairs(self.chips or {}) do
      if inside(chip, x, y) then self:dockIn(chip.id); return true end
    end
    for _, s in ipairs(self.splitters) do
      local hit = { x = s.x - 2, y = s.y - 2, w = s.w + 4, h = s.h + 4 }
      if inside(hit, x, y) then
        self.drag = { kind = "splitter", splitter = s, x = x, y = y,
                      weightA = s.a.weight or 1, weightB = s.b.weight or 1 }
        -- Equalise units so untouched siblings keep their share.
        s.a.weight, s.b.weight = self.drag.weightA, self.drag.weightB
        return true
      end
    end
  end
  local pane = paneAt(self, x, y)
  if not pane then
    self.focused = nil
    return self.rect ~= nil and self.opts.placeholder ~= false and inside(self.rect, x, y)
  end
  self.focused = pane.id
  local tool = self.tools[pane.id]
  if inside(pane.header, x, y) then
    if button == 1 then
      if inside(pane.button, x, y) and self.canPopOut then self:popOut(pane.id)
      else self.drag = { kind = "pane", id = pane.id, x = x, y = y } end
    end
  elseif tool.instance then
    self.capture = { id = pane.id, button = button }
    forwardMouse(self, tool, pane, "mousepressed", x, y, button, ...)
  end
  return true
end

function Dock:mousemoved(x, y, dx, dy, ...)
  if self.isChild then return self:mousemovedChild(x, y, dx, dy, ...) end
  local drag = self.drag
  if drag then
    if drag.kind == "splitter" then
      local s = drag.splitter
      local delta = s.dir == "row" and x - drag.x or y - drag.y
      layout.drag(s, delta, drag.weightA, drag.weightB)
      self:relayout()
    elseif math.abs(x - drag.x) + math.abs(y - drag.y) > DRAG_THRESHOLD then
      drag.moved = true
    end
    return true
  end
  local pane = self.capture and paneById(self, self.capture.id) or paneAt(self, x, y)
  if pane then
    forwardMouse(self, self.tools[pane.id], pane, "mousemoved", x, y, dx, dy, ...)
    return true
  end
  return false
end

local function swap(tree, a, b)
  if tree.tool == a then tree.tool = b
  elseif tree.tool == b then tree.tool = a end
  for _, child in ipairs(tree) do swap(child, a, b) end
end

local function dropPane(self, drag, x, y)
  local lv = self.love
  local w, h = lv.graphics.getDimensions()
  local outside = x < 0 or y < 0 or x >= w or y >= h
    or (lv.window.hasMouseFocus and not lv.window.hasMouseFocus())
  if outside then
    if not self.canPopOut then return end
    local tool = self.tools[drag.id]
    local wx, wy, d = lv.window.getPosition()
    local size = self.geometry[drag.id]
    local spec = tool.spec.window or {}
    local tw = size and size.w or spec.width or 640
    local th = size and size.h or spec.height or 480
    -- Display-relative coordinates beyond this monitor land on its neighbour.
    self:popOut(drag.id, { display = d, w = tw, h = th,
      x = floor(wx + x - tw / 2), y = floor(wy + y - 8) })
    return
  end
  local target = paneAt(self, x, y)
  if target and target.id ~= drag.id then
    swap(self.variant.tree, drag.id, target.id)
    self:touch()
    self:relayout()
  end
end

function Dock:mousereleased(x, y, button, ...)
  if self.isChild then return self:mousereleasedChild(x, y, button, ...) end
  local drag = self.drag
  if drag and button == 1 then
    self.drag = nil
    if drag.kind == "splitter" then self:touch()
    elseif drag.moved then dropPane(self, drag, x, y) end
    return true
  end
  local capture = self.capture
  if capture and capture.button == button then
    self.capture = nil
    local pane = paneById(self, capture.id)
    if pane then forwardMouse(self, self.tools[pane.id], pane, "mousereleased", x, y, button, ...) end
    return true
  end
  return false
end

function Dock:wheelmoved(dx, dy)
  if self.isChild then return self:forward("wheelmoved", dx, dy) end
  local pane = paneAt(self, self.love.mouse.getPosition())
  if not pane then return false end
  call(self.tools[pane.id].instance, "wheelmoved", dx, dy)
  return true
end

--- Send a keyboard event to the focused tool. A handler may return false to let
--- the event continue to your own callbacks.
function Dock:forward(name, ...)
  local id = self.isChild and self.child.tool or self.focused
  local tool = id and self.tools[id]
  if not tool then return false end
  local handled, result = call(tool.instance, name, ...)
  return handled and result ~= false
end

function Dock:keypressed(...) return self:forward("keypressed", ...) end
function Dock:keyreleased(...) return self:forward("keyreleased", ...) end
function Dock:textinput(...) return self:forward("textinput", ...) end

function Dock:focus(focused)
  if not focused then self.drag = nil end
end

---------------------------------------------------------------- quit
function Dock:quit()
  if self.isChild then return self:quitChild() end
  if self.closed then return false end
  self.closed = true
  self:save()
  for _, id in ipairs(self.order) do
    local tool = self.tools[id]
    if self.store:isConnected(id) then self.store:send(id, { cmd = "close" }) end
    self:destroyInstance(tool)
  end
  self.store:close()
  if self.sessionFile then self.love.filesystem.remove(self.sessionFile) end
  return false
end

---------------------------------------------------------------- child role
function Dock:loadChild()
  local lv, info = self.love, self.child
  local tool = self.tools[info.tool]
  local function fail(message)
    self:report(message)
    lv.event.quit()
    return self
  end
  if not tool then return fail("unknown tool: " .. tostring(info.tool)) end
  self.focused = info.tool
  lv.window.setTitle(tool.spec.title or tool.id)
  if info.geometry then
    lv.window.setPosition(info.geometry.x, info.geometry.y, info.geometry.display)
  end
  local text = info.session and lv.filesystem.read(info.session)
  local ok, session = serial.decode(text or "")
  if not ok or type(session) ~= "table" then return fail("session file is missing") end
  local peer, err = sync.connect(self.socket, {
    port = session.port, token = session.token, name = info.tool,
    extra = { nonce = info.nonce },
    onReady = function() self:createInstance(tool) end,
    onControl = function(data)
      if type(data) == "table" and data.cmd == "close" then lv.event.quit() end
    end,
    onClose = function() lv.event.quit() end,
  })
  if not peer then return fail("cannot reach the main window: " .. tostring(err)) end
  self.store = peer
  return self
end

function Dock:childBody()
  local w, h = self.love.graphics.getDimensions()
  local hh = self.headerHeight
  return { x = 0, y = hh, w = w, h = math.max(0, h - hh) },
         { x = w - 72, y = 0, w = 72, h = hh }
end

function Dock:updateChild(dt)
  if not self.store then return end
  self.store:poll()
  local tool = self.tools[self.child.tool]
  local body = self:childBody()
  sizeTool(tool, body.w, body.h)
  call(tool.instance, "update", dt)
  self.timer = self.timer + dt
  if self.timer >= 0.25 and self.store.ready and not self.store.closed then
    self.timer = 0
    local g = self:windowGeometry()
    if g and not sameGeometry(g, self.sentGeometry) then
      self.sentGeometry = g
      self.store:send({ cmd = "geometry", g = g })
    end
  end
end

function Dock:drawChild()
  local g = self.love.graphics
  local tool = self.tools[self.child.tool]
  if not tool then return end
  local body, button = self:childBody()
  g.push("all")
  g.origin()
  color(self, "pane")
  g.rectangle("fill", 0, 0, body.w, body.h + body.y)
  color(self, "header")
  g.rectangle("fill", 0, 0, body.w, body.y)
  color(self, "text")
  g.print(tool.spec.title or tool.id, 8, textY(self, button))
  color(self, "accent")
  label(self, "Dock", button.x, textY(self, button), button.w, "center")
  if tool.instance then drawBody(self, tool, body)
  else
    color(self, "muted")
    label(self, "Connecting...", 0, body.y + 16, body.w, "center")
  end
  g.pop()
end

function Dock:mousepressedChild(x, y, button, ...)
  local body, dockButton = self:childBody()
  if button == 1 and inside(dockButton, x, y) then
    self.love.event.quit()
    return true
  end
  local tool = self.tools[self.child.tool]
  if tool and inside(body, x, y) then
    self.capture = { button = button }
    call(tool.instance, "mousepressed", x, y - body.y, button, ...)
  end
  return true
end

function Dock:mousemovedChild(x, y, ...)
  local tool = self.tools[self.child.tool]
  if tool then call(tool.instance, "mousemoved", x, y - self.headerHeight, ...) end
  return true
end

function Dock:mousereleasedChild(x, y, button, ...)
  if self.capture and self.capture.button == button then
    self.capture = nil
    local tool = self.tools[self.child.tool]
    call(tool.instance, "mousereleased", x, y - self.headerHeight, button, ...)
  end
  return true
end

function Dock:quitChild()
  if self.closed then return false end
  self.closed = true
  local tool = self.tools[self.child.tool]
  if tool then self:destroyInstance(tool) end
  if self.store and not self.store.closed then
    local g = self:windowGeometry()
    if g then self.store:send({ cmd = "geometry", g = g }) end
    self.store:close()
  end
  return false
end

---------------------------------------------------------------- love wiring
local CALLBACKS = { "update", "draw", "mousepressed", "mousereleased", "mousemoved",
  "wheelmoved", "keypressed", "keyreleased", "textinput", "focus", "quit" }

--- Wrap the love.* callbacks already defined. In the main window your callbacks
--- still run (input only when the dock did not use it). In tool windows they do not.
function Dock:hook()
  assert(not self.hooked, "hook() was already called")
  self.hooked = true
  local lv = self.love
  for _, name in ipairs(CALLBACKS) do
    local previous = lv[name]
    local dock = self
    lv[name] = function(...)
      local args, n = { ... }, select("#", ...)
      if dock.isChild then return dock[name](dock, unpack(args, 1, n)) end
      if name == "quit" then
        if previous and previous(unpack(args, 1, n)) then return true end
        return dock:quit()
      end
      if name == "update" or name == "draw" or name == "focus" then
        if previous then previous(unpack(args, 1, n)) end
        dock[name](dock, unpack(args, 1, n))
      else
        local used = dock[name](dock, unpack(args, 1, n))
        if not used and previous then return previous(unpack(args, 1, n)) end
      end
    end
  end
  return self
end

return Dock
