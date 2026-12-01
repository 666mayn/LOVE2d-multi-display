-- multidisplay: dockable multi-monitor tool windows and ultrawide layouts
-- for LÖVE 11.x. Pure Lua; uses only the LuaSocket that ships with LÖVE.
--
-- conf.lua:   local md = require("libs.multidisplay")
--             function love.conf(t) ... md.conf(t) end        -- call it last
-- main.lua:   function love.load()
--               dock = md.new({ tools = ..., layout = ... })
--               dock:hook()   -- after your love.* callbacks are defined
--               dock:load()
--               if dock.isChild then return end -- tool window: skip game setup
--             end
-- LÖVE 11 has one window per process, so each popped-out tool is a second
-- instance of your game, synced over 127.0.0.1. Options: see dock.lua.
local PREFIX = ...
if PREFIX:sub(-5) == ".init" then PREFIX = PREFIX:sub(1, -6) end
PREFIX = PREFIX .. "."

local dock = require(PREFIX .. "dock")
local boot = require(PREFIX .. "boot")

return {
  _VERSION = "0.1.0",
  new = dock.new,
  conf = boot.conf,
  childInfo = boot.childInfo,
  display = require(PREFIX .. "display"),
  layout = require(PREFIX .. "layout"),
  sync = require(PREFIX .. "sync"),
  spawn = require(PREFIX .. "spawn"),
  serial = require(PREFIX .. "serial"),
}
