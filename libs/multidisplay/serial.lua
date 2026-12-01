-- Safe serializer for IPC and layout files. Never uses load/loadstring.
-- Supports nil, boolean, number, string and tables (no cycles, no functions).
local M = {}

local MAX_DEPTH = 32
local huge = math.huge

local function encodeValue(v, out, depth, seen)
  local t = type(v)
  if t == "nil" then
    out[#out + 1] = "z"
  elseif t == "boolean" then
    out[#out + 1] = v and "t" or "f"
  elseif t == "number" then
    local s
    if v ~= v then s = "nan"
    elseif v == huge then s = "inf"
    elseif v == -huge then s = "-inf"
    else s = string.format("%.17g", v) end
    out[#out + 1] = "n" .. s .. ";"
  elseif t == "string" then
    out[#out + 1] = "s" .. #v .. ":" .. v
  elseif t == "table" then
    if depth >= MAX_DEPTH then error("table nested too deeply", 0) end
    if seen[v] then error("cannot serialize a cyclic table", 0) end
    seen[v] = true
    out[#out + 1] = "{"
    for k, val in pairs(v) do
      local kt = type(k)
      if kt ~= "string" and kt ~= "number" and kt ~= "boolean" then
        error("unsupported table key type: " .. kt, 0)
      end
      encodeValue(k, out, depth + 1, seen)
      encodeValue(val, out, depth + 1, seen)
    end
    out[#out + 1] = "}"
    seen[v] = nil
  else
    error("unsupported value type: " .. t, 0)
  end
end

--- Returns the encoded string, or nil and an error message.
function M.encode(v)
  local out = {}
  local ok, err = pcall(encodeValue, v, out, 0, {})
  if not ok then return nil, err end
  return table.concat(out)
end

local special = { nan = 0 / 0, inf = huge, ["-inf"] = -huge }

local function decodeValue(s, i, depth)
  local tag = s:sub(i, i)
  if tag == "z" then return nil, i + 1
  elseif tag == "t" then return true, i + 1
  elseif tag == "f" then return false, i + 1
  elseif tag == "n" then
    local stop = s:find(";", i + 1, true)
    if not stop or stop - i > 40 then error("bad number", 0) end
    local raw = s:sub(i + 1, stop - 1)
    local n = special[raw] or tonumber(raw)
    if n == nil then error("bad number", 0) end
    return n, stop + 1
  elseif tag == "s" then
    local colon = s:find(":", i + 1, true)
    if not colon or colon - i > 12 then error("bad string length", 0) end
    local digits = s:sub(i + 1, colon - 1)
    if not digits:match("^%d+$") then error("bad string length", 0) end
    local stop = colon + tonumber(digits)
    if stop > #s then error("truncated string", 0) end
    return s:sub(colon + 1, stop), stop + 1
  elseif tag == "{" then
    if depth >= MAX_DEPTH then error("table nested too deeply", 0) end
    local result = {}
    i = i + 1
    while s:sub(i, i) ~= "}" do
      if i > #s then error("truncated table", 0) end
      local k, v
      k, i = decodeValue(s, i, depth + 1)
      local kt = type(k)
      if (kt ~= "string" and kt ~= "number" and kt ~= "boolean") or k ~= k then
        error("bad table key", 0)
      end
      v, i = decodeValue(s, i, depth + 1)
      result[k] = v
    end
    return result, i + 1
  end
  error("unknown tag", 0)
end

--- Returns true and the value, or false and an error message.
function M.decode(s)
  if type(s) ~= "string" then return false, "expected a string" end
  local ok, value, nextIndex = pcall(decodeValue, s, 1, 0)
  if not ok then return false, value end
  if nextIndex ~= #s + 1 then return false, "trailing data" end
  return true, value
end

--- Deep copy that also validates that a value can cross the bridge.
function M.copy(v)
  local s, err = M.encode(v)
  if not s then return false, err end
  local ok, value = M.decode(s)
  return ok, value, #s
end

return M
