-- Run from the project root:  texlua tests/unit.lua   (any Lua with LuaSocket)
package.path = "./?.lua;./?/init.lua;" .. package.path
local socket = require("socket")
if not utf8 then utf8 = require("utf8") end
package.preload.utf8 = package.preload.utf8 or function() return utf8 end
local md = require("libs.multidisplay")
local net = require("libs.multidisplay.net")
local mock = require("tests.mock_love")
local serial, layout, display, spawn, sync = md.serial, md.layout, md.display, md.spawn, md.sync

local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok    " .. name)
  else failed = failed + 1; print("FAIL  " .. name .. "\n" .. err) end
end
local function eq(a, b, msg)
  assert(a == b, (msg or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a))
end
local function pump(fn, done, timeout)
  local stop = socket.gettime() + (timeout or 3)
  repeat fn(); if done() then return end; socket.sleep(0.001)
  until socket.gettime() > stop
  error("timed out")
end
local dir = os.tmpname() .. ".d"
os.execute("mkdir -p " .. dir)

test("serial round trip", function()
  local v = { 1, 2.5, -0.1, "a\0b\n{}", true, false, { x = { y = "z" } }, [10] = math.huge }
  local ok, out = serial.decode(serial.encode(v))
  assert(ok)
  eq(out[1], 1); eq(out[2], 2.5); eq(out[3], -0.1); eq(out[4], "a\0b\n{}")
  eq(out[5], true); eq(out[6], false); eq(out[7].x.y, "z"); eq(out[10], math.huge)
  local _, nan = serial.decode(serial.encode(0 / 0)); assert(nan ~= nan)
end)

test("serial rejects bad input", function()
  local cyclic = {}; cyclic.me = cyclic
  eq(serial.encode(cyclic), nil); eq(serial.encode(print), nil)
  for _, bad in ipairs({ "", "{", "s99:a", "n;", "q", "{ztz}", "tt", "{nnan;t}",
                         string.rep("{n1;", 200), "s999999999999:" }) do
    eq((serial.decode(bad)), false, bad)
  end
  math.randomseed(1)
  local alphabet = "ztfns{}:;0123456789ab-"
  for _ = 1, 20000 do
    local t = {}
    for i = 1, math.random(1, 30) do
      local k = math.random(1, #alphabet); t[i] = alphabet:sub(k, k)
    end
    serial.decode(table.concat(t)) -- must never raise
  end
end)

local function pair()
  local server = assert(socket.bind("127.0.0.1", 0))
  local _, port = server:getsockname()
  local a = socket.tcp(); assert(a:connect("127.0.0.1", port))
  local b = assert(server:accept()); server:close()
  return net.wrap(a), net.wrap(b)
end

test("framing: large and many messages", function()
  local a, b = pair()
  local big = string.rep("x", 5 * 1024 * 1024)
  assert(a:send({ big = big }))
  for i = 1, 3000 do assert(a:send({ i = i })) end
  local got = {}
  pump(function()
    a:flush()
    for _, m in ipairs(b:receive()) do got[#got + 1] = m end
  end, function() return #got == 3001 end, 10)
  eq(got[1].big, big); eq(got[3001].i, 3000)
end)

test("framing: garbage closes the connection", function()
  for _, junk in ipairs({ "hello world, no newline", "abc\n", "999999999\n", "3\nzzz" }) do
    local a, b = pair()
    a.sock:send(junk)
    pump(function() b:receive() end, function() return b.closed end)
  end
end)

local function hubAndPeers(n, opts)
  local hub = sync.host(opts or {})
  local port = assert(hub:listenOn(socket, "secret-token"))
  local peers = {}
  for i = 1, n do
    peers[i] = assert(sync.connect(socket, { port = port, token = "secret-token", name = "p" .. i }))
  end
  local function poll() hub:poll(); for _, p in ipairs(peers) do p:poll() end end
  pump(poll, function()
    for _, p in ipairs(peers) do if not p.ready then return false end end
    return true
  end)
  return hub, peers, poll, port
end

local function settle(poll) for _ = 1, 60 do poll(); socket.sleep(0.001) end end

test("sync: snapshot, writes and events", function()
  local hub = sync.host({})
  local port = hub:listenOn(socket, "secret-token")
  hub:set("a", { n = 1 }); hub:set("big", string.rep("y", 900000))
  local p = sync.connect(socket, { port = port, token = "secret-token", name = "p" })
  local poll = function() hub:poll(); p:poll() end
  pump(poll, function() return p.ready end)
  eq(p:get("a").n, 1); eq(#p:get("big"), 900000)
  local seen, event
  hub:on("b", function(v) seen = v end)
  hub:listen("ping", function(d, from) event = d .. from end)
  p:set("b", 7); p:emit("ping", "hi-")
  pump(poll, function() return seen == 7 and event == "hi-p" end)
  hub:set("a", nil)
  pump(poll, function() return p:get("a") == nil end)
  eq(select(1, p:set("huge", string.rep("z", 2 * 1024 * 1024))), false)
  eq(select(1, hub:set("fn", print)), false)
  hub:close()
  pump(poll, function() return p.closed end)
end)

test("sync: concurrent writers converge", function()
  local hub, peers, poll = hubAndPeers(3)
  math.randomseed(7)
  for _ = 1, 600 do
    local who = math.random(0, 3)
    local target = who == 0 and hub or peers[who]
    target:set("k" .. math.random(1, 3), math.random(1, 1000))
    if math.random() < 0.3 then poll() end
  end
  settle(poll)
  for _, p in ipairs(peers) do
    for i = 1, 3 do eq(p:get("k" .. i), hub:get("k" .. i), p.name) end
  end
  hub:close()
end)

test("sync: validation rejects and rolls back", function()
  local hub, peers, poll = hubAndPeers(2, {
    validate = function(k, v) return k ~= "hp" or v <= 100 end })
  hub:set("hp", 50); settle(poll)
  peers[1]:set("hp", 999); eq(peers[1]:get("hp"), 999)
  settle(poll)
  eq(hub:get("hp"), 50); eq(peers[1]:get("hp"), 50); eq(peers[2]:get("hp"), 50)
  peers[1]:set("hp", 80); peers[1]:set("hp", 500); settle(poll)
  eq(hub:get("hp"), 80); eq(peers[1]:get("hp"), 80); eq(peers[2]:get("hp"), 80)
  hub:close()
end)

test("sync: bad token, duplicate name and unauthorised peers are refused", function()
  local hub, peers, poll, port = hubAndPeers(1, {
    authorize = function(name) return name ~= "intruder" end })
  hub:set("secret", "data")
  for _, o in ipairs({ { "wrong-token", "x" }, { "secret-token", "p1" },
                       { "secret-token", "intruder" }, { "secret-token", "host" } }) do
    local p = sync.connect(socket, { port = port, token = o[1], name = o[2] })
    pump(function() poll(); p:poll() end, function() return p.closed end)
    eq(p:get("secret"), nil)
  end
  assert(hub:isConnected("p1"))
  peers[1]:close()
  pump(poll, function() return not hub:isConnected("p1") end)
  hub:close()
end)

test("sync: unsubscribe", function()
  local hub, n = sync.host({}), 0
  local off = hub:on("a", function() n = n + 1 end)
  hub:set("a", 1); hub:set("a", 1); off(); hub:set("a", 2)
  eq(n, 1)
end)

test("layout: panes tile the area and respect minimums", function()
  local tree = { dir = "row", { tool = "a" },
    { dir = "column", weight = 2, { tool = "b" }, { tool = "c" } } }
  local panes, splits = layout.compute(tree, { x = 0, y = 0, w = 1000, h = 600 }, { gap = 4 })
  eq(#panes, 3); eq(#splits, 2)
  eq(panes[1].w + 4 + panes[2].w, 1000); eq(panes[2].h + 4 + panes[3].h, 600)
  panes = layout.compute(tree, { x = 0, y = 0, w = 500, h = 600 },
    { gap = 4, minOf = function(id) return id == "a" and 300 or 50, 50 end })
  eq(panes[1].w, 300)
  panes = layout.compute(tree, { x = 0, y = 0, w = 1000, h = 600 },
    { visible = function(id) return id == "a" end })
  eq(#panes, 1); eq(panes[1].w, 1000)
  eq(#layout.compute(tree, { x = 0, y = 0, w = 9, h = 9 }, { visible = function() return false end }), 0)
end)

test("layout: random sizes never produce gaps or negatives", function()
  math.randomseed(3)
  for _ = 1, 5000 do
    local n, w, m = math.random(1, 6), {}, {}
    for i = 1, n do w[i] = math.random() * 5 + 0.1; m[i] = math.random(0, 300) end
    local total, sum = math.random(0, 1500), 0
    for _, s in ipairs(layout.distribute(total, w, m)) do assert(s >= 0); sum = sum + s end
    eq(sum, total)
  end
end)

test("layout: dragging, restore and variants", function()
  local tree = { dir = "row", { tool = "a" }, { tool = "b" } }
  local _, s = layout.compute(tree, { x = 0, y = 0, w = 804, h = 100 }, { gap = 4 })
  layout.drag(s[1], 200, 1, 1)
  local panes = layout.compute(tree, { x = 0, y = 0, w = 804, h = 100 }, { gap = 4 })
  eq(panes[1].w, 600); eq(panes[2].w, 200)
  layout.drag(s[1], 5000, 1, 1)
  panes = layout.compute(tree, { x = 0, y = 0, w = 804, h = 100 }, { gap = 4 })
  eq(panes[2].w, 80)
  local fresh = { dir = "row", { tool = "a" }, { tool = "b" } }
  assert(layout.restore(fresh, { dir = "row", { tool = "b", weight = 3 }, { tool = "a" } }))
  eq(fresh[1].tool, "b"); eq(fresh[1].weight, 3)
  assert(not layout.restore(fresh, { dir = "row", { tool = "b" }, { tool = "zzz" } }))
  assert(not layout.restore(fresh, { dir = "column", { tool = "a" }, { tool = "b" } }))
  local v = { { minAspect = 2.1 }, { minAspect = 1.25 }, {} }
  eq(select(2, layout.pick(v, 3440, 1440)), 1)
  eq(select(2, layout.pick(v, 1920, 1080)), 2)
  eq(select(2, layout.pick(v, 800, 1200)), 3)
  assert(not pcall(layout.validate, { dir = "row", { tool = "a" }, { tool = "a" } }))
end)

test("display: classification, viewport and clamping", function()
  eq(display.classify(1080, 1920), "portrait"); eq(display.classify(1920, 1080), "standard")
  eq(display.classify(2560, 1080), "ultrawide"); eq(display.classify(3440, 1440), "ultrawide")
  eq(display.classify(5120, 1440), "superwide")
  local x, _, w = display.centerRegion(5120, 1440); eq(w, 2560); eq(x, 1280)
  local v = display.viewport(640, 360, 2560, 1080)
  eq(v.scale, 3); eq(v.x, 0); assert(math.abs(v.width - 2560 / 3) < 1e-9)
  v = display.viewport(640, 360, 5120, 1080, { maxAspect = 21 / 9 })
  eq(v.y, 0); assert(v.x > 0)
  local vx, vy = v.toVirtual(v.toScreen(100, 50))
  assert(math.abs(vx - 100) < 1e-9 and math.abs(vy - 50) < 1e-9)
  local lv = mock({ saveDir = dir })
  local g = display.clampGeometry(lv, { display = 5, x = 9000, y = -500, w = 800, h = 600 })
  eq(g.display, 1); eq(g.x, 3440 - 800); eq(g.y, 30)
end)

test("spawn: shell quoting survives a real shell", function()
  local nasty = [[/tmp/a dir/it's $HOME `id` ;& "q" %x]]
  local out = dir .. "/argv.txt"
  local line = spawn.command("Linux", "printf", { "%s\\n", nasty, "--x=1" })
  line = line:gsub(">/dev/null 2>&1 &$", "> '" .. out .. "'")
  os.execute(line)
  local f = io.open(out); local text = f:read("*a"); f:close()
  eq(text, nasty .. "\n--x=1\n")
end)

test("spawn: Windows command and refusals", function()
  eq(spawn.command("Windows", [[C:\Program Files\LOVE\love.exe]], { [[C:\game\]], "--a=1" }),
    [[start "" "C:\Program Files\LOVE\love.exe" "C:\game\\" "--a=1"]])
  eq(spawn.command("Windows", "love.exe", { "100%" }), nil)
  eq(spawn.command("Linux", "love", { "a\nb" }), nil)
  eq(spawn.command("Linux", "love", { "a\0b" }), nil)
  assert(spawn.command("Linux", "love", { "zebra" }))
  eq(spawn.command("Android", "love", {}), nil)
end)

test("spawn: AppImage detection", function()
  local lv = mock({ saveDir = dir, executable = "/tmp/.mount_x/bin/love" })
  local env = { APPIMAGE = "/home/u/love.AppImage", APPDIR = "/tmp/.mount_x" }
  eq(spawn.executable(lv, {}, function(k) return env[k] end), "/home/u/love.AppImage")
  env.APPDIR = "/tmp/.mount_other"
  eq(spawn.executable(lv, {}, function(k) return env[k] end), "/tmp/.mount_x/bin/love")
end)

test("conf: only tool windows are reshaped", function()
  local t = { window = { title = "game" } }
  eq(md.conf(t, { "game" }), false); eq(t.window.title, "game")
  assert(md.conf(t, { "game", "--md-child=map", "--md-geom=2,-40,10,500,400" }))
  eq(t.window.display, 2); eq(t.window.x, -40); eq(t.window.width, 500)
end)

local function newDock(extra)
  local lv = mock({ saveDir = dir, source = "/game", executable = "/bin/love" })
  local commands, log = {}, { closed = 0, clicks = {} }
  local function tool()
    return {
      close = function() log.closed = log.closed + 1 end,
      mousepressed = function(_, x, y) log.clicks[#log.clicks + 1] = { x, y } end,
      keypressed = function(_, k) return k ~= "f1" end,
    }
  end
  local o = { love = lv, args = {}, persist = false,
    execute = function(c) commands[#commands + 1] = c end, onError = function(m) log.error = m end,
    tools = { a = { new = tool }, b = { new = tool } } }
  for k, v in pairs(extra or {}) do o[k] = v end
  local d = md.new(o)
  d:load(); d:update(0.016); d:draw()
  eq(lv.graphics.depth(), 0)
  return d, lv, commands, log
end

test("dock: input routing and focus", function()
  local d, _, _, log = newDock()
  local pane = d.panes[2]
  eq(d:keypressed("x"), false)
  assert(d:mousepressed(pane.body.x + 10, pane.body.y + 5, 1))
  eq(log.clicks[1][1], 10); eq(log.clicks[1][2], 5)
  assert(d:mousereleased(pane.body.x + 10, pane.body.y + 5, 1))
  eq(d:keypressed("x"), true); eq(d:keypressed("f1"), false)
  d:quit()
end)

test("dock: dragging a header swaps panes or tears off", function()
  local d, lv, commands = newDock()
  local a, b = d.panes[1], d.panes[2]
  d:mousepressed(a.x + 20, a.y + 5, 1); d:mousemoved(b.x + 50, 200, 0, 0)
  d:draw(); d:mousereleased(b.x + 50, 200, 1)
  eq(d.panes[1].id, "b"); eq(#commands, 0)
  local p = d.panes[1]
  d:mousepressed(p.x + 20, p.y + 5, 1); d:mousemoved(1700, 200, 0, 0)
  d:mousereleased(1700, 200, 1)
  eq(d:status("b"), "launching"); eq(#commands, 1)
  assert(commands[1]:find("--md-geom=1,1480,292,640,480", 1, true), commands[1])
  d:quit()
end)

test("dock: a window that never connects returns to its pane", function()
  local d, _, _, log = newDock({ spawnTimeout = 0.05 })
  assert(d:popOut("a")); eq(select(1, d:popOut("a")), false)
  socket.sleep(0.1); d:update(0.016)
  eq(d:status("a"), "docked"); assert(log.error:find("did not connect"))
  d:draw(); d:quit()
end)

test("dock: unsupported platforms keep working docked", function()
  local lv = mock({ saveDir = dir, os = "Android" })
  local d = md.new({ love = lv, args = {}, persist = false,
    tools = { a = { new = function() return {} end } } })
  d:load(); d:update(0); d:draw()
  eq(d.canPopOut, nil); eq(select(1, d:popOut("a")), false); d:quit()
end)

test("dock: a corrupt layout file is ignored", function()
  local f = io.open(dir .. "/bad.dat", "wb"); f:write("{garbage"); f:close()
  local d = newDock({ persist = "bad.dat" }); eq(d:status("a"), "docked"); d:quit()
end)

test("dock: hook keeps the app's callbacks and respects consumption", function()
  local lv = mock({ saveDir = dir })
  local calls = {}
  lv.keypressed = function(k) calls[#calls + 1] = k end
  lv.quit = function() return calls.veto end
  local d = md.new({ love = lv, args = {}, persist = false,
    tools = { a = { new = function() return { keypressed = function() end } end } } })
  d:hook(); d:load(); lv.update(0)
  lv.keypressed("free"); d.focused = "a"; lv.keypressed("used")
  eq(#calls, 1)
  calls.veto = true; eq(lv.quit(), true); assert(not d.closed)
  calls.veto = false; eq(lv.quit(), false); assert(d.closed)
end)

os.execute("rm -rf " .. dir)
print(("\n%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
