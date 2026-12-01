-- Split-pane tree: pure geometry, no LÖVE calls, usable on its own.
-- Branch: { dir = "row" | "column", weight = 1, child, child, ... }
-- Leaf:   { tool = "id", weight = 1 }
local M = {}

local floor, max, min = math.floor, math.max, math.min

--- Pick a variant. A variant: { minAspect =, minWidth =, tree = }. First match
--- wins; the last one is the fallback.
function M.pick(variants, width, height)
  local aspect = width / max(height, 1)
  for i, v in ipairs(variants) do
    if aspect >= (v.minAspect or 0) and width >= (v.minWidth or 0) then return v, i end
  end
  return variants[#variants], #variants
end

--- Split `total` pixels by weight while honouring minimum sizes.
function M.distribute(total, weights, mins)
  local n, sizes, fixed = #weights, {}, {}
  total = max(0, total)
  local minSum = 0
  for i = 1, n do minSum = minSum + mins[i] end
  if minSum >= total and minSum > 0 then
    for i = 1, n do sizes[i] = total * mins[i] / minSum end
  else
    local remaining = total
    repeat
      local sum, changed = 0, false
      for i = 1, n do if not fixed[i] then sum = sum + weights[i] end end
      local pool = remaining
      for i = 1, n do
        if not fixed[i] and pool * weights[i] / sum < mins[i] then
          fixed[i], sizes[i], changed = true, mins[i], true
          remaining = remaining - mins[i]
        end
      end
      if not changed then
        for i = 1, n do
          if not fixed[i] then sizes[i] = pool * weights[i] / sum end
        end
      end
    until not changed
  end
  -- Round cumulatively so the pieces always add up exactly.
  local acc, used = 0, 0
  for i = 1, n do
    acc = acc + (sizes[i] or 0)
    local edge = floor(acc + 0.5)
    sizes[i], used = edge - used, edge
  end
  return sizes
end

local function isVisible(node, opts)
  if node.tool then return not opts.visible or opts.visible(node.tool) end
  for _, child in ipairs(node) do
    if isVisible(child, opts) then return true end
  end
  return false
end

local function minimum(node, opts)
  if node.tool then
    if opts.minOf then
      local w, h = opts.minOf(node.tool)
      return w or 80, h or 60
    end
    return 80, 60
  end
  local gap, w, h, n = opts.gap or 4, 0, 0, 0
  for _, child in ipairs(node) do
    if isVisible(child, opts) then
      local cw, ch = minimum(child, opts)
      if node.dir == "row" then w, h = w + cw, max(h, ch)
      else w, h = max(w, cw), h + ch end
      n = n + 1
    end
  end
  local gaps = gap * max(0, n - 1)
  if node.dir == "row" then return w + gaps, h end
  return w, h + gaps
end

local function walk(node, x, y, w, h, opts, panes, splitters)
  if node.tool then
    panes[#panes + 1] = { id = node.tool, node = node, x = x, y = y, w = w, h = h }
    return
  end
  local row = node.dir == "row"
  local gap = opts.gap or 4
  local children, weights, mins = {}, {}, {}
  for _, child in ipairs(node) do
    if isVisible(child, opts) then
      local minW, minH = minimum(child, opts)
      children[#children + 1] = child
      weights[#weights + 1] = child.weight or 1
      mins[#mins + 1] = row and minW or minH
    end
  end
  if #children == 0 then return end
  local total = (row and w or h) - gap * (#children - 1)
  local sizes = M.distribute(total, weights, mins)
  local offset = row and x or y
  for i, child in ipairs(children) do
    local size = sizes[i]
    if row then walk(child, offset, y, size, h, opts, panes, splitters)
    else walk(child, x, offset, w, size, opts, panes, splitters) end
    offset = offset + size
    if i < #children then
      splitters[#splitters + 1] = {
        dir = node.dir,
        x = row and offset or x, y = row and y or offset,
        w = row and gap or w, h = row and h or gap,
        a = child, b = children[i + 1],
        sizeA = size, sizeB = sizes[i + 1],
        minA = mins[i], minB = mins[i + 1],
      }
      offset = offset + gap
    end
  end
end

--- Returns panes and splitters for a tree inside rect {x, y, w, h}.
--- opts: gap, visible(id), minOf(id) -> minWidth, minHeight
function M.compute(tree, rect, opts)
  opts = opts or {}
  local panes, splitters = {}, {}
  if isVisible(tree, opts) then
    walk(tree, rect.x, rect.y, rect.w, rect.h, opts, panes, splitters)
  end
  return panes, splitters
end

--- Move a splitter `delta` pixels from where the drag began. Pass the splitter
--- captured at drag start, and its starting weights.
function M.drag(s, delta, weightA, weightB)
  local both = s.sizeA + s.sizeB
  local low, high = min(s.minA, s.sizeA), both - min(s.minB, s.sizeB)
  local a = max(low, min(high, s.sizeA + delta))
  if both <= 0 then return end
  local sum = weightA + weightB
  a = max(1, min(both - 1, a))
  s.a.weight = sum * a / both
  s.b.weight = sum - s.a.weight
end

function M.clone(node)
  local copy = { dir = node.dir, tool = node.tool, weight = node.weight }
  for i, child in ipairs(node) do copy[i] = M.clone(child) end
  return copy
end

function M.tools(node, out)
  out = out or {}
  if node.tool then out[#out + 1] = node.tool end
  for _, child in ipairs(node) do M.tools(child, out) end
  return out
end

--- Check a tree and raise a readable error if it is malformed.
function M.validate(tree, known)
  local seen = {}
  local function check(node)
    if node.tool then
      assert(not known or known[node.tool], "layout uses unknown tool: " .. tostring(node.tool))
      assert(not seen[node.tool], "tool appears twice in one layout: " .. node.tool)
      seen[node.tool] = true
    else
      assert(node.dir == "row" or node.dir == "column", "branch needs dir = 'row' or 'column'")
      assert(#node > 0, "branch has no children")
      for _, child in ipairs(node) do check(child) end
    end
    assert(node.weight == nil or node.weight > 0, "weight must be positive")
  end
  check(tree)
  return tree
end

--- Apply a saved tree (weights and swapped tools) only if it still matches.
function M.restore(tree, saved)
  if type(saved) ~= "table" then return false end
  local function same(a, b)
    if type(b) ~= "table" or a.dir ~= b.dir or #a ~= #b then return false end
    if (a.tool == nil) ~= (b.tool == nil) then return false end
    local w = b.weight
    if w ~= nil and not (type(w) == "number" and w > 0 and w < math.huge) then return false end
    for i = 1, #a do if not same(a[i], b[i]) then return false end end
    return true
  end
  if not same(tree, saved) then return false end
  local expected, found = M.tools(tree), M.tools(saved)
  table.sort(expected, function(a, b) return tostring(a) < tostring(b) end)
  table.sort(found, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #expected do if expected[i] ~= found[i] then return false end end
  local function copy(a, b)
    a.weight, a.tool = b.weight, b.tool
    for i = 1, #a do copy(a[i], b[i]) end
  end
  copy(tree, saved)
  return true
end

return M
