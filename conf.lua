local md = require("libs.multidisplay")

function love.conf(t)
  t.identity = "multidisplay-demo"
  t.version = "11.4"
  t.window.title = "multidisplay demo"
  t.window.width, t.window.height = 1280, 540
  t.window.minwidth, t.window.minheight = 480, 320
  t.window.resizable = true
  md.conf(t) -- keep last: reshapes popped-out tool windows
end
