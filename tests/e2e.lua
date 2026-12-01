-- Multi-process test (Linux/macOS, texlua). Run from the project root:
--   texlua tests/e2e.lua
package.path = "./?.lua;./?/init.lua;" .. package.path
local socket = require("socket")
local serial = require("libs.multidisplay.serial")

local function sh(c) local p = io.popen(c); local o = p:read("*a"); p:close(); return o end
local root = sh("pwd"):gsub("%s+$", "")
-- A space and a quote in the path exercise the launch quoting.
local save = os.tmpname() .. " it's.d"
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
os.execute("mkdir -p " .. q(save))
local f = io.open(save .. "/fakelove", "wb")
f:write("#!/bin/sh\nexport MD_ROOT=" .. q(root) .. " MD_SAVE=" .. q(save) ..
  "\nexec texlua " .. q(root .. "/tests/fake_love.lua") .. " \"$@\" 2>>" ..
  q(save .. "/errors.log") .. "\n")
f:close()
os.execute("chmod +x " .. q(save .. "/fakelove"))

local function status(role)
  local f = io.open(save .. "/status-" .. role, "rb")
  if not f then return nil end
  local data = f:read("*a"); f:close()
  local ok, v = serial.decode(data)
  return ok and v or nil
end
local function command(role, code)
  local f = io.open(save .. "/cmd-" .. role .. ".tmp", "wb"); f:write(code); f:close()
  os.rename(save .. "/cmd-" .. role .. ".tmp", save .. "/cmd-" .. role)
end
local function wait(what, fn, timeout)
  local stop = socket.gettime() + (timeout or 8)
  repeat
    local ok, result = pcall(fn)
    if ok and result then print("ok    " .. what); return end
    socket.sleep(0.02)
  until socket.gettime() > stop
  print("FAIL  " .. what)
  print(sh("cat " .. q(save .. "/errors.log") .. " 2>&1"))
  os.execute("pkill -f fake_love.lua")
  os.exit(1)
end
local function running()
  return tonumber(sh("pgrep -fc '^texlua .*fake_love.lua' || true")) or 0
end
local function exited(role) return io.open(save .. "/exit-" .. role) ~= nil end
local function clear()
  os.execute("rm -f " .. q(save) .. "/status-* " .. q(save) .. "/exit-* " .. q(save) .. "/cmd-*")
end
local function start()
  clear()
  os.execute(q(save .. "/fakelove") .. " " .. q(root) .. " >/dev/null 2>&1 &")
end

start()
wait("host starts the demo", function() return status("host").tools.notes == "docked" end)

-- Click each pane's pop-out icon, as a user would.
command("host", [[
  for _, id in ipairs({ "inspector", "notes" }) do
    for _, p in ipairs(dock.panes) do
      if p.id == id then love.mousepressed(p.button.x + 5, p.button.y + 5, 1) end
    end
    dock:update(0)
  end]])
wait("two tool windows open and connect", function()
  local s = status("host")
  return s.tools.inspector == "windowed" and s.tools.notes == "windowed"
    and status("inspector").ready and status("notes").ready
end)
wait("windows get titles and open on the second monitor", function()
  local a, b = status("inspector"), status("notes")
  return a.title == "Inspector" and b.title == "Notes" and a.d == 2 and b.d == 2
    and a.w == 360 and b.h == 480
end)

command("inspector", [[local x = love.graphics.getDimensions() - 16; love.mousepressed(x, 63, 1); love.mousereleased(x, 63, 1)]])
wait("slider in one window updates the host and the other window", function()
  return status("host").state.radius == 60 and status("notes").state.radius == 60
end)
command("notes", [[love.textinput("hello from window two")]])
wait("typing syncs back", function()
  return status("host").state.note == "hello from window two"
    and status("inspector").state.note == "hello from window two"
end)
command("host", [[dock.store:set("speed", 2.5)]])
wait("host changes reach every window", function()
  return status("inspector").state.speed == 2.5 and status("notes").state.speed == 2.5
end)

command("notes", [[love.window.setPosition(-1900, 80, 1)]])
wait("moved window position is reported", function()
  return status("host").geometry.notes.x == -1900
end)

command("inspector", [[love.mousepressed(love.graphics.getDimensions() - 20, 10, 1)]])
wait("Dock button returns the tool and ends its process", function()
  return status("host").tools.inspector == "docked" and exited("inspector") and running() == 2
end)

command("host", [[love.event.quit()]])
wait("quitting the host closes all windows cleanly", function()
  return exited("host") and exited("notes") and running() == 0
end)

start()
wait("next launch reopens the popped window where it was", function()
  local s = status("host")
  local n = status("notes")
  return s.tools.notes == "windowed" and s.tools.inspector == "docked" and n.ready and n.x >= 0
end)

command("host", [[dock:popOut("inspector"); dock:popOut("preview")]])
wait("all three tools in windows at once", function()
  local s = status("host").tools
  return s.inspector == "windowed" and s.preview == "windowed" and s.notes == "windowed"
    and running() == 4
end)
command("host", [[dock:dockIn("notes")]])
wait("host can recall a window", function() return exited("notes") and running() == 3 end)
os.remove(save .. "/exit-notes")
command("host", [[dock:popOut("notes")]])
wait("and open it again", function()
  return status("host").tools.notes == "windowed" and running() == 4
end)

os.execute([[for p in $(pgrep -f '^texlua .*fake_love.lua'); do
  tr '\0' ' ' < /proc/$p/cmdline | grep -q -- --md-child || kill -9 $p; done]])
wait("if the host crashes, every tool window exits", function() return running() == 0 end)

local errors = sh("cat " .. q(save .. "/errors.log") .. " 2>/dev/null")
if errors ~= "" then print("FAIL  processes printed errors:\n" .. errors); os.exit(1) end
os.execute("rm -rf " .. q(save))
print("\nend-to-end passed")
