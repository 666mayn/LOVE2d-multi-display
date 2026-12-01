-- Runs a game directory headlessly using mock_love, one OS process per window.
-- Used by e2e.lua; invoked exactly like LÖVE: <program> <gamedir> [args...]
local root, save = os.getenv("MD_ROOT"), os.getenv("MD_SAVE")
local game, args = arg[1], {}
for i = 2, #arg do args[#args + 1] = arg[i] end
package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
local socket = require("socket")
local mock = require("tests.mock_love")
love = mock({ saveDir = save, source = game, executable = save .. "/fakelove" })
package.preload.utf8 = function() return utf8 end
local serial = require("libs.multidisplay.serial")
local boot = require("libs.multidisplay.boot")
arg = { [-2] = save .. "/fakelove", game, table.unpack(args) }

-- Capture the dock the demo creates so the harness can observe it.
local dockModule = require("libs.multidisplay.dock")
local realNew, dock = dockModule.new, nil
local md = require("libs.multidisplay")
md.new = function(o) dock = realNew(o); return dock end

assert(loadfile(game .. "/conf.lua"))()
local t = { window = {}, modules = {} }
love.conf(t)
local win = love._win
win.w, win.h = t.window.width, t.window.height
if t.window.x then win.x, win.y, win.d = t.window.x, t.window.y, t.window.display end
assert(loadfile(game .. "/main.lua"))()
love.load()

local info = boot.childInfo(args)
local role = info and info.tool or "host"
local function put(name, data)
  local f = assert(io.open(save .. "/" .. name .. ".tmp", "wb")); f:write(data); f:close()
  os.rename(save .. "/" .. name .. ".tmp", save .. "/" .. name)
end
local function take(name)
  local f = io.open(save .. "/" .. name, "rb")
  if not f then return end
  local data = f:read("*a"); f:close(); os.remove(save .. "/" .. name)
  return data
end

local started = socket.gettime()
while not love._quit and socket.gettime() - started < 60 do
  local command = take("cmd-" .. role)
  if command then assert(load(command, "cmd", "t", setmetatable({ dock = dock }, { __index = _G })))() end
  love.update(0.016)
  love.draw()
  assert(love.graphics.depth() == 0, "unbalanced push/pop")
  local status = { time = socket.gettime(), title = win.title, w = win.w, h = win.h,
                   x = win.x, y = win.y, d = win.d }
  if info then
    status.ready = dock.store and dock.store.ready or false
    status.state = dock.store and dock.store.state or {}
  else
    status.state = dock.store.state
    status.tools = {}
    for id in pairs(dock.tools) do status.tools[id] = dock:status(id) end
    status.geometry = dock.geometry
    status.error = dock.lastError
  end
  put("status-" .. role, serial.encode(status))
  if love._quit then break end
  socket.sleep(0.005)
end
if love.quit then love.quit() end
put("exit-" .. role, "clean")
