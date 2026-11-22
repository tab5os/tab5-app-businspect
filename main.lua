-- Bus Inspector: every bus and pin on the ports, from the keyboard.
--   Up/Down (left)  pick a bus      Tab  move between the panes
--   I2C:   S scan
--   UART / RS-485:  O open/close the monitor, B next baud rate, type + Enter sends a line
--   GPIO:  Enter on a pin cycles  input -> input pull-up -> output low -> output high -> released
--          R reads every pin again
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local gpio  = require "tb.gpio"
local uart  = require "tb.uart"
local rs485 = require "tb.rs485"
local timer = require "tb.timer"
local check = require "selfcheck"

local SECTIONS = {
  { kind = "i2c", bus = "porta", label = "I2C  Port A (Grove)" },
  { kind = "i2c", bus = "sys", label = "I2C  M5-Bus (system bus)" },
  { kind = "i2c", bus = "kbd", label = "I2C  side header" },
  { kind = "uart", port = "bus", label = "UART M5-Bus G37/G38" },
  { kind = "uart", port = "debug", label = "UART M5-Bus G6/G7" },
  { kind = "uart", port = "porta", label = "UART Port A" },
  { kind = "rs485", label = "RS-485" },
  { kind = "gpio", label = "GPIO every port pin" },
}
local BAUDS = { 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600 }
local MODES = { "in", "in pull-up", "out low", "out high" }

local cur = 1
local scans = {}            -- bus -> lines
local mon = nil             -- { h, sec, lines }
local baud_i = 5
local pins = {}             -- name -> { h, mode index }

local names = {}
for i, s in ipairs(SECTIONS) do names[i] = s.label end

local win = ui.window{
  title = "Bus Inspector",
  ui.split{ ratio = 0.3,
    ui.list{ items = names, id = "sections", on_select = function(w, i) show(i) end },
    ui.column{
      ui.text{ "", id = "title", style = "title" },
      ui.text{ "", id = "help", style = "dim", wrap = true },
      ui.list{ items = {}, id = "out", grow = 1, on_activate = function(w, i, item) activate(i) end },
      ui.field{ placeholder = "Send a line (Enter)", id = "send", hidden = true,
                on_submit = function(w, text) send(text) w:set_text("") end },
      ui.text{ "", id = "status", style = "small", wrap = true },
    },
  },
}
local W = { title = win:find("title"), help = win:find("help"), out = win:find("out"), send = win:find("send"),
            status = win:find("status") }

local function status(t) W.status:set_text(t) end

local function err_text(e)
  e = tostring(e)
  return (e:gsub("^[^:]*:%d+: ", ""))
end

-- ---- GPIO --------------------------------------------------------------------------------------

local function pin_lines()
  local out = {}
  for i, p in ipairs(gpio.pins()) do
    local mine = pins[p.name]
    local what
    if mine then
      what = MODES[mine.mode] .. " = " .. mine.h:read()
    elseif p.state == "free" then
      what = "free"
    else
      what = p.state == "bus" and "in use by a bus" or "in use by another app"
    end
    local tags = (p.adc and " adc" or "") .. (p.strapping and " strap" or "")
    out[i] = p.name .. tags .. "\t" .. what
  end
  return out
end

local pin_list = gpio.pins()

local function set_pin_mode(name, mode)
  local p = pins[name]
  if p then p.h:close() pins[name] = nil end
  if not mode then return end
  local opts = ({ { mode = "in" }, { mode = "in", pull = "up" }, { mode = "out", value = 0 },
                  { mode = "out", value = 1 } })[mode]
  local ok, h, warn = pcall(gpio.open, name, opts)
  if not ok then status(err_text(h)) return end
  pins[name] = { h = h, mode = mode }
  if warn then status(warn) end
end

-- ---- monitor -----------------------------------------------------------------------------------

local function mon_close()
  if mon then mon.h:close() mon = nil end
  W.send:hide(true)
end

local function mon_push(line)
  table.insert(mon.lines, 1, os.date("%H:%M:%S  ") .. line)
  if #mon.lines > 200 then table.remove(mon.lines) end
  if SECTIONS[cur] == mon.sec then W.out:set_items(mon.lines) end
end

local function mon_open(sec)
  mon_close()
  local ok, h, warn
  if sec.kind == "rs485" then
    ok, h = pcall(rs485.open, { baud = BAUDS[baud_i] })
  else
    ok, h, warn = pcall(uart.open, sec.port, { baud = BAUDS[baud_i] })
  end
  if not ok then status(err_text(h)) return end
  mon = { h = h, sec = sec, lines = {} }
  h:on_line(function(n, line)
    local shown = (line or ""):gsub("[%c\128-\255]", "."):sub(1, 200)
    mon_push("< " .. shown)
  end)
  W.send:show()
  status((warn and (warn .. ". ") or "") .. string.format("Open at %d 8N1. Type a line and press Enter to send.", BAUDS[baud_i]))
end

function send(text)
  if not mon then return end
  mon.h:write(text .. "\r\n")
  mon_push("> " .. text)
end

-- ---- sections ----------------------------------------------------------------------------------

function show(i)
  cur = i
  local sec = SECTIONS[i]
  W.title:set_text(sec.label)
  W.send:hide(not (mon and mon.sec == sec))
  if sec.kind == "i2c" then
    W.help:set_text("S scans 0x08-0x77" .. (sec.bus == "porta" and "." or " (system addresses are skipped)."))
    W.out:set_items(scans[sec.bus] or { "Not scanned yet" })
  elseif sec.kind == "gpio" then
    W.help:set_text("Enter cycles a pin: input, input pull-up, output low, output high, released. R reads again.")
    W.out:set_items(pin_lines())
  else
    W.help:set_text(string.format("O opens or closes the monitor, B changes the baud rate (now %d).%s", BAUDS[baud_i],
      sec.kind == "rs485" and " Termination is the DIP switch by the connector." or ""))
    W.out:set_items(mon and mon.sec == sec and mon.lines or { "Closed" })
  end
  status("")
end

function activate(i)
  local sec = SECTIONS[cur]
  if sec.kind ~= "gpio" then return end
  local p = pin_list[i]
  if not p then return end
  local mine = pins[p.name]
  local nextm = mine and (mine.mode < #MODES and mine.mode + 1 or nil) or 1
  set_pin_mode(p.name, nextm)
  W.out:set_items(pin_lines())
  W.out:select(i)
end

local function scan()
  local sec = SECTIONS[cur]
  if sec.kind ~= "i2c" then return end
  status("Scanning i2c." .. sec.bus .. "...")
  local ok, list, err = pcall(i2c.scan, sec.bus)
  if not ok then status(err_text(list)) return end
  if not list then status("Scan failed: " .. err) return end
  local lines = {}
  for _, a in ipairs(list) do lines[#lines + 1] = string.format("0x%02x\tanswers", a) end
  if #lines == 0 then lines[1] = "No devices" end
  scans[sec.bus] = lines
  if SECTIONS[cur] == sec then W.out:set_items(lines) end
  status(string.format("%d device%s at %s", #list, #list == 1 and "" or "s", os.date("%H:%M:%S")))
end

win:on_key("s", scan)
win:on_key("o", function()
  local sec = SECTIONS[cur]
  if sec.kind ~= "uart" and sec.kind ~= "rs485" then return end
  if mon and mon.sec == sec then mon_close() show(cur) else mon_open(sec) show(cur) end
end)
win:on_key("b", function()
  baud_i = baud_i % #BAUDS + 1
  local sec = SECTIONS[cur]
  if mon and mon.sec == sec then mon_open(sec) end
  show(cur)
end)
win:on_key("r", function() if SECTIONS[cur].kind == "gpio" then W.out:set_items(pin_lines()) end end)

show(1)
timer.every(500, function()
  if SECTIONS[cur].kind == "gpio" and next(pins) then W.out:set_items(pin_lines()) end
end)

-- ---- self-check: the inspector's own paths ---------------------------------------------------------

function on_command(id)
  if id ~= "selfcheck" then return end
  mon_close()
  for name in pairs(pins) do set_pin_mode(name, nil) end
  check.run{
    { "pins_listed", function()
        local n, has35 = 0, false
        for _, p in ipairs(gpio.pins()) do
          n = n + 1
          if p.gpio == 35 then has35 = true end
        end
        if has35 then return "FAIL", "G35 is offered" end
        return n >= 20 and "PASS" or "FAIL", n .. " pins, G35 not offered"
      end },
    { "scan_every_bus", function()
        local out = {}
        for _, bus in ipairs(i2c.buses()) do
          local list, err = i2c.scan(bus)
          if not list then return "FAIL", bus .. ": " .. err end
          out[#out + 1] = bus .. "=" .. #list
        end
        return "PASS", table.concat(out, " ")
      end },
    { "gpio_cycle", function()
        for m = 1, #MODES do set_pin_mode("ext.G49", m) end
        local level = pins["ext.G49"].h:read()
        set_pin_mode("ext.G49", nil)
        return level == 1 and "PASS" or "FAIL", "ext.G49 through every mode, out high reads " .. level
      end },
    { "monitor_open", function()
        mon_open(SECTIONS[5])
        local ok = mon ~= nil
        mon_close()
        return ok and "PASS" or "FAIL", "UART debug monitor opened and closed"
      end },
  }
  show(cur)
end
