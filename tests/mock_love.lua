-- A headless stand-in for the parts of LÖVE the library and demo use.
-- It checks argument types and push/pop balance; it does not render anything.
return function(opts)
  local socket = require("socket")
  local love = {}
  local win = { x = 100, y = 100, d = 1, w = opts.width or 1280, h = opts.height or 540,
                fullscreen = false, focus = true, title = "" }
  local displays = opts.displays or { { 3440, 1440 }, { 1920, 1080 } }
  local mouse = { x = 0, y = 0 }
  local depth = 0
  local function numbers(...)
    for i = 1, select("#", ...) do
      assert(type((select(i, ...))) == "number", "expected a number, argument " .. i)
    end
  end
  local font = { getHeight = function() return 14 end }
  love._win, love._mouse = win, mouse
  love.graphics = {
    getDimensions = function() return win.w, win.h end,
    getFont = function() return font end,
    setColor = function(a, ...)
      if type(a) == "table" then numbers(a[1], a[2], a[3]) else numbers(a, ...) end
    end,
    rectangle = function(mode, ...) assert(type(mode) == "string"); numbers(...) end,
    circle = function(mode, ...) assert(type(mode) == "string"); numbers(...) end,
    print = function(text, x, y) assert(type(text) == "string"); numbers(x, y) end,
    printf = function(text, x, y, w) assert(type(text) == "string"); numbers(x, y, w) end,
    push = function() depth = depth + 1 end,
    pop = function() depth = depth - 1; assert(depth >= 0, "pop without push") end,
    origin = function() end, setLineWidth = numbers, translate = numbers, scale = numbers,
    intersectScissor = function(x, y, w, h) numbers(x, y, w, h); assert(w >= 0 and h >= 0) end,
    depth = function() return depth end,
  }
  love.window = {
    getPosition = function() return win.x, win.y, win.d end,
    setPosition = function(x, y, d) numbers(x, y); win.x, win.y, win.d = x, y, d or 1 end,
    getDisplayCount = function() return #displays end,
    getDesktopDimensions = function(i)
      local d = displays[i or 1]
      return d[1], d[2]
    end,
    getDisplayName = function(i) return "Mock " .. i end,
    getFullscreen = function() return win.fullscreen end,
    setFullscreen = function(v) win.fullscreen = v end,
    updateMode = function(w, h, flags)
      win.w, win.h = w, h
      if flags and flags.fullscreen ~= nil then win.fullscreen = flags.fullscreen end
      return true
    end,
    setTitle = function(t) win.title = t end,
    isMinimized = function() return false end,
    hasMouseFocus = function() return win.focus end,
  }
  love.mouse = { getPosition = function() return mouse.x, mouse.y end }
  love.keyboard = { setKeyRepeat = function() end }
  love.event = { quit = function() love._quit = true end }
  local dir = opts.saveDir
  love.filesystem = {
    write = function(name, data)
      local f, err = io.open(dir .. "/" .. name, "wb")
      if not f then return false, err end
      f:write(data); f:close(); return true
    end,
    read = function(name)
      local f, err = io.open(dir .. "/" .. name, "rb")
      if not f then return nil, err end
      local data = f:read("*a"); f:close(); return data
    end,
    remove = function(name) return os.remove(dir .. "/" .. name) end,
    isFused = function() return false end,
    getSource = function() return opts.source end,
    getExecutablePath = function() return opts.executable end,
  }
  love.system = { getOS = function() return opts.os or "Linux" end }
  love.sleep = socket.sleep
  return love
end
