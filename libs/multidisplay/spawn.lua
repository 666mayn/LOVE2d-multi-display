-- Launch another instance of the running game. Uses os.execute only (no FFI).
local M = {}

local supported = { Windows = true, Linux = true, ["OS X"] = true }

function M.supported(osName) return supported[osName] == true end

local function quoteUnix(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function quoteWindows(s)
  -- cmd.exe cannot safely carry these inside quotes.
  if s:find('["%%]') then return nil, 'path contains " or %, which cmd.exe cannot pass safely' end
  local trailing = s:match("\\*$")
  return '"' .. s .. trailing .. '"'
end

--- Build the shell command that starts `exe` with `args` in the background.
function M.command(osName, exe, args)
  if not supported[osName] then return nil, "unsupported platform: " .. tostring(osName) end
  local parts = { exe }
  for i = 1, #args do parts[#parts + 1] = args[i] end
  for i, part in ipairs(parts) do
    if type(part) ~= "string" or part == "" or part:find("[\r\n]") or part:find("\0", 1, true) then
      return nil, "invalid launch argument"
    end
    if osName == "Windows" then
      local quoted, err = quoteWindows(part)
      if not quoted then return nil, err end
      parts[i] = quoted
    else
      parts[i] = quoteUnix(part)
    end
  end
  local line = table.concat(parts, " ")
  if osName == "Windows" then return 'start "" ' .. line end
  return line .. " >/dev/null 2>&1 &"
end

local function currentPath(lv, args)
  if lv.filesystem.getExecutablePath then
    local ok, path = pcall(lv.filesystem.getExecutablePath)
    if ok and path and path ~= "" then return path end
  end
  if args then
    local lowest = 0
    while args[lowest - 1] do lowest = lowest - 1 end
    if lowest < 0 then return args[lowest] end
  end
  return nil
end

--- Path of the program to relaunch.
function M.executable(lv, args, getenv)
  getenv = getenv or os.getenv
  local path = currentPath(lv, args)
  -- Inside an AppImage the real path is a temporary mount; relaunch the image.
  -- APPDIR check: the variables may be inherited from an unrelated parent app.
  local image, mount = getenv("APPIMAGE"), getenv("APPDIR")
  if image and image ~= "" and mount and mount ~= "" and path
    and path:sub(1, #mount) == mount then
    return image
  end
  return path
end

--- opts: executable (override), globalArgs (LÖVE's `arg`), toolArgs, execute
function M.launch(lv, opts)
  local osName = lv.system.getOS()
  local exe = opts.executable or M.executable(lv, opts.globalArgs)
  if not exe then return false, "could not find the LÖVE executable; set opts.executable" end
  local args = {}
  if not lv.filesystem.isFused() then args[#args + 1] = lv.filesystem.getSource() end
  for _, a in ipairs(opts.toolArgs or {}) do args[#args + 1] = a end
  local line, err = M.command(osName, exe, args)
  if not line then return false, err end
  local execute = opts.execute or os.execute
  execute(line)
  return true
end

return M
