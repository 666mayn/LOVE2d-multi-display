-- Command-line handling, safe to require from conf.lua.
local M = {}

--- Returns nil in the main window, or details about the tool window to create.
function M.childInfo(args)
  local info = {}
  for _, a in ipairs(args or arg or {}) do
    local value = a:match("^%-%-md%-child=([%w_%-]+)$")
    if value then info.tool = value end
    value = a:match("^%-%-md%-session=(md%-session%-%x+%.dat)$")
    if value then info.session = value end
    value = a:match("^%-%-md%-nonce=(%d+)$")
    if value then info.nonce = value end
    local d, x, y, w, h = a:match("^%-%-md%-geom=(%d+),(%-?%d+),(%-?%d+),(%d+),(%d+)$")
    if d then
      info.geometry = { display = tonumber(d), x = tonumber(x), y = tonumber(y),
                        w = tonumber(w), h = tonumber(h) }
    end
  end
  if info.tool then return info end
  return nil
end

--- Call at the END of love.conf(t) so tool windows open with the right shape.
function M.conf(t, args)
  local info = M.childInfo(args)
  if not info then return false end
  local w = t.window
  t.console = false
  w.fullscreen, w.borderless, w.resizable = false, false, true
  w.minwidth, w.minheight = 200, 150
  w.title = info.tool
  local g = info.geometry
  if g then
    w.display, w.x, w.y = g.display, g.x, g.y
    w.width, w.height = math.max(200, g.w), math.max(150, g.h)
  end
  return true
end

return M
