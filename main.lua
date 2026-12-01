-- Demo: three dockable tools editing a live scene.
-- Click a pane's corner icon (or drag its header outside the window) to pop it
-- out. Drag a header onto another pane to swap. Drag the dividers to resize.
-- F11: native fullscreen on the current monitor.  F5: dock every window.
local md = require("libs.multidisplay")

local COLORS = {
  { 0.35, 0.65, 1.00 }, { 1.00, 0.55, 0.35 }, { 0.45, 0.85, 0.50 }, { 0.85, 0.50, 0.95 },
}

local dock

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

---------------------------------------------------------------- preview tool
local function newPreview(ctx)
  local tool, time = {}, 0
  function tool:update(dt) time = time + dt * ctx.get("speed") end
  function tool:draw(w, h)
    -- A 640x360 scene that shows more on wide panes instead of stretching.
    local view = md.display.viewport(640, 360, w, h, { minAspect = 4 / 3, maxAspect = 32 / 9 })
    love.graphics.translate(view.x, view.y)
    love.graphics.scale(view.scale)
    love.graphics.setColor(0.05, 0.05, 0.07)
    love.graphics.rectangle("fill", 0, 0, view.width, view.height)
    love.graphics.setColor(COLORS[ctx.get("color")])
    local count = ctx.get("count")
    for i = 1, count do
      local phase = time + i * (math.pi * 2 / count)
      love.graphics.circle("fill",
        view.width / 2 + math.cos(phase) * view.width * 0.38,
        view.height / 2 + math.sin(phase * 2) * view.height * 0.32,
        ctx.get("radius"))
    end
  end
  return tool
end

---------------------------------------------------------------- inspector tool
local SLIDERS = {
  { key = "radius", label = "Radius", min = 4, max = 60 },
  { key = "count", label = "Count", min = 1, max = 40 },
  { key = "speed", label = "Speed", min = 0, max = 4, step = 0.1 },
}

local function newInspector(ctx)
  local tool, active, width = {}, nil, 200

  local function setFromMouse(slider, x)
    local t = clamp((x - 16) / math.max(1, width - 32), 0, 1)
    local step = slider.step or 1
    local value = slider.min + t * (slider.max - slider.min)
    ctx.set(slider.key, math.floor(value / step + 0.5) * step)
  end

  function tool:resize(w) width = w end

  function tool:draw(w)
    for i, s in ipairs(SLIDERS) do
      local y = 14 + (i - 1) * 46
      local value = ctx.get(s.key)
      love.graphics.setColor(0.88, 0.9, 0.93)
      love.graphics.print(("%s: %.4g"):format(s.label, value), 16, y)
      love.graphics.setColor(0.25, 0.28, 0.33)
      love.graphics.rectangle("fill", 16, y + 24, w - 32, 6, 3, 3)
      love.graphics.setColor(0.35, 0.65, 1)
      love.graphics.circle("fill",
        16 + (value - s.min) / (s.max - s.min) * (w - 32), y + 27, 8)
    end
    for i, c in ipairs(COLORS) do
      love.graphics.setColor(c)
      love.graphics.rectangle("fill", 16 + (i - 1) * 40, 160, 30, 30, 4, 4)
      if ctx.get("color") == i then
        love.graphics.setColor(1, 1, 1)
        love.graphics.rectangle("line", 14 + (i - 1) * 40, 158, 34, 34, 4, 4)
      end
    end
  end

  function tool:mousepressed(x, y, button)
    if button ~= 1 then return end
    for i, s in ipairs(SLIDERS) do
      local top = 14 + (i - 1) * 46
      if y >= top + 14 and y <= top + 40 then
        active = s
        setFromMouse(s, x)
      end
    end
    for i = 1, #COLORS do
      local left = 16 + (i - 1) * 40
      if x >= left and x < left + 30 and y >= 160 and y < 190 then
        ctx.set("color", i)
        ctx.emit("log", "colour changed to " .. i)
      end
    end
  end

  function tool:mousemoved(x) if active then setFromMouse(active, x) end end

  function tool:mousereleased()
    if active then ctx.emit("log", active.label .. " = " .. ctx.get(active.key)) end
    active = nil
  end

  return tool
end

---------------------------------------------------------------- notes tool
local function newNotes(ctx)
  local utf8 = require("utf8")
  local tool, log = {}, {}
  ctx.listen("log", function(message, from)
    table.insert(log, 1, ("[%s] %s"):format(tostring(from), tostring(message)))
    log[9] = nil
  end)
  function tool:draw(w)
    love.graphics.setColor(0.55, 0.59, 0.66)
    love.graphics.printf("Shared note (click this pane, then type):", 12, 10, w - 24)
    love.graphics.setColor(0.88, 0.9, 0.93)
    love.graphics.printf(ctx.get("note") .. "_", 12, 44, w - 24)
    love.graphics.setColor(0.55, 0.59, 0.66)
    for i, line in ipairs(log) do love.graphics.print(line, 12, 100 + i * 20) end
  end
  function tool:textinput(text)
    if #ctx.get("note") < 400 then ctx.set("note", ctx.get("note") .. text) end
  end
  function tool:keypressed(key)
    if key == "backspace" then
      local note = ctx.get("note")
      local last = utf8.offset(note, -1)
      if last then ctx.set("note", note:sub(1, last - 1)) end
      return true
    end
    -- Let function keys reach the application.
    return not key:match("^f%d+$") and key ~= "escape"
  end
  return tool
end

---------------------------------------------------------------- application
function love.keypressed(key)
  if key == "f11" then
    if love.window.getFullscreen() then love.window.setFullscreen(false)
    else md.display.goNative(love) end
  elseif key == "f5" then
    dock:dockAll()
  end
end

function love.load()
  love.keyboard.setKeyRepeat(true)

  local preview = { tool = "preview", weight = 3 }
  local inspector = { tool = "inspector" }
  local notes = { tool = "notes" }

  dock = md.new({
    tools = {
      preview = { title = "Preview", new = newPreview, minWidth = 260,
                  window = { width = 960, height = 540 } },
      inspector = { title = "Inspector", new = newInspector, minWidth = 220,
                    minHeight = 200, window = { width = 360, height = 420 } },
      notes = { title = "Notes", new = newNotes, minWidth = 200,
                window = { width = 420, height = 480 } },
    },
    layouts = {
      -- 21:9 and 32:9: three columns.
      { minAspect = 2.1, tree = { dir = "row", inspector, preview, notes } },
      -- 16:9 / 16:10: preview beside a tool column.
      { minAspect = 1.25, tree = { dir = "row", preview,
          { dir = "column", weight = 1.4, inspector, notes } } },
      -- Tall or narrow.
      { tree = { dir = "column", preview, inspector, notes } },
    },
    state = { radius = 18, count = 12, speed = 1, color = 1, note = "" },
  })
  dock:hook()
  dock:load()
end
