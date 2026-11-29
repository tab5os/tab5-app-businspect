-- Bus Inspector: every bus and pin on the ports, from the keyboard.
--   Up/Down (left)  pick a bus      Tab  move between the panes
--   I2C:   S scan
--   UART / RS-485:  O open/close the monitor, B next baud rate, type + Enter sends a line
--   GPIO:  Enter on a pin cycles  input -> input pull-up -> output low -> output high -> released
--          R reads every pin again
--   USB devices:      Enter shows a device's descriptors (Enter again: back to the tree), R refreshes
--   USB transfer log: O starts / stops a capture (developer mode), W writes it to data:/usb.pcap
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local gpio  = require "tb.gpio"
local adc   = require "tb.adc"
local uart  = require "tb.uart"
local rs485 = require "tb.rs485"
local timer = require "tb.timer"
local check = require "selfcheck"
local usb   = require "tb.usb"

local SECTIONS = {
  { kind = "i2c", bus = "porta", label = "I2C  Port A (Grove)" },
  { kind = "i2c", bus = "sys", label = "I2C  M5-Bus (system bus)" },
  { kind = "i2c", bus = "kbd", label = "I2C  side header" },
  { kind = "uart", port = "bus", label = "UART M5-Bus G37/G38" },
  { kind = "uart", port = "debug", label = "UART M5-Bus G6/G7" },
  { kind = "uart", port = "porta", label = "UART Port A" },
  { kind = "rs485", label = "RS-485" },
  { kind = "gpio", label = "GPIO every port pin" },
  { kind = "usb", label = "USB  devices" },
  { kind = "usblog", label = "USB  transfer log" },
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


-- ---- USB (M8) ----------------------------------------------------------------------------------

local usbv = { mode = "tree", rows = {}, desc = nil, hooked = false }
local cap = { h = nil, lines = {}, path = nil }

local function hexs(s, max)
  s = s or ""
  if max and #s > max then s = s:sub(1, max) end
  return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function usb_tree_lines()
  local devs = usb.devices()
  table.sort(devs, function(a, b) return a.depth < b.depth or (a.depth == b.depth and a.addr < b.addr) end)
  -- Depth-first: children right under their hub.
  local out, rows, seen = {}, {}, {}
  local function add(d)
    if seen[d.id] then return end
    seen[d.id] = true
    out[#out + 1] = string.format("%s%s %s\t%s %s, %s speed%s", string.rep("  ", d.depth), d.vidpid, d.name, d.kind,
                                  d.funcs ~= "-" and ("(" .. d.funcs .. ")") or "", d.speed,
                                  d.hub_port > 0 and (", port " .. d.hub_port) or "")
    rows[#rows + 1] = d
    for _, c in ipairs(devs) do if c.parent_addr == d.addr and c.depth == d.depth + 1 then add(c) end end
  end
  for _, d in ipairs(devs) do if d.depth == 0 then add(d) end end
  for _, d in ipairs(devs) do add(d) end
  if #out == 0 then out[1] = "Nothing on USB-A" end
  return out, rows
end

local function usb_desc_lines(d)
  local ds = usb.descriptors(d)
  if not ds then return { "Gone" } end
  local out = {
    string.format("%04x:%04x  %s %s  (serial %s)", ds.vid, ds.pid, ds.maker, ds.product, ds.serial ~= "" and ds.serial or "-"),
    string.format("USB %s, class %02x/%02x/%02x, EP0 %d bytes, version %s", ds.usb, ds.class, ds.subclass, ds.protocol,
                  ds.mps0, ds.version),
    string.format("Power %d mA%s%s", ds.power_ma or 0, ds.self_powered and ", self-powered" or "",
                  ds.remote_wakeup and ", remote wake-up" or ""),
  }
  for _, i in ipairs(ds.interfaces or {}) do
    out[#out + 1] = string.format("Interface %d alt %d: %s (%02x/%02x/%02x)", i.number, i.alt, i.kind, i.class,
                                  i.subclass, i.protocol)
    for _, e in ipairs(i.endpoints) do
      out[#out + 1] = string.format("    EP 0x%02x %s %s, %d bytes%s", e.address, e.dir, e.type, e.mps,
                                    e.interval > 0 and (", interval " .. e.interval) or "")
    end
  end
  out[#out + 1] = "Device descriptor  " .. hexs(ds.device)
  local c = ds.config or ""
  for off = 1, #c, 24 do out[#out + 1] = (off == 1 and "Configuration  " or "    ") .. hexs(c:sub(off, off + 23)) end
  out[#out + 1] = "Enter: back to the tree"
  return out
end

local function usb_refresh()
  if SECTIONS[cur].kind ~= "usb" then return end
  if usbv.mode == "tree" then
    local lines
    lines, usbv.rows = usb_tree_lines()
    W.out:set_items(lines)
  else
    W.out:set_items(usb_desc_lines(usbv.desc))
  end
end

local function usb_hook()
  if usbv.hooked then return end
  usbv.hooked = true
  usb.on("attach", function() usb_refresh() end)
  usb.on("detach", function(d)
    if usbv.desc and usbv.desc.id == d.id then usbv.mode = "tree" end
    usb_refresh()
  end)
end

local function cap_line(t)
  local line = string.format("%8.3f %s %-9s ep %02x dev %d len %d%s%s%s", (t.t_ms % 100000) / 1000, t.kind, t.type,
                             t.ep, t.addr, t.len, t.status ~= 0 and t.status ~= -115 and (" status " .. t.status) or "",
                             t.setup and ("  setup " .. t.setup) or "", t.data ~= "" and ("  " .. t.data) or "")
  table.insert(cap.lines, 1, line)
  if #cap.lines > 200 then table.remove(cap.lines) end
  if SECTIONS[cur].kind == "usblog" then W.out:set_items(cap.lines) end
end

local function cap_start(kb, snap)
  if cap.h then return true end
  local h, err = usb.capture{ buffer_kb = kb or 1024, snaplen = snap or 256 }
  if not h then status("Capture: " .. tostring(err)) return nil, err end
  cap.h = h
  cap.lines = {}
  h:on_transfer(cap_line)
  status("Capturing (the transfer log shows up to 20 a second; the file keeps them all). O stops.")
  return true
end

local function cap_stop()
  if not cap.h then return end
  cap.h:stop()
  local st = cap.h:stats()
  status(string.format("Stopped: %d transfers, %d KB, %d dropped. W writes data:/usb.pcap.", st.records,
                       st.bytes // 1024, st.dropped))
  return st
end

local function cap_save(path)
  if not cap.h then status("Nothing captured yet") return end
  local bytes, real = cap.h:save(path or "data:/usb.pcap")
  cap.path = real
  status(bytes and string.format("Wrote %d KB to %s (open it in Wireshark)", bytes // 1024, real) or ("Write failed: " .. tostring(real)))
  return bytes, real
end

-- For tbctl capture usb (tools/tbctl, through /eval): start, then stop + save.
function tbctl_usbcap(op, a, b)
  if op == "status" then
    if not cap.h then return "USBCAP idle" end
    local st = cap.h:stats()
    return string.format("USBCAP %s records=%d bytes=%d dropped=%d", st.running and "running" or "stopped",
                         st.records, st.bytes, st.dropped)
  elseif op == "start" then
    if cap.h then cap.h:close() cap.h = nil end
    return cap_start(a, b)
  elseif op == "stop" then
    local st = cap_stop()
    local bytes, real = cap_save(a)
    local s = string.format("USBCAP records=%d dropped=%d bytes=%s path=%s", st and st.records or 0,
                            st and st.dropped or 0, tostring(bytes), tostring(real))
    cap.h:close()
    cap.h = nil
    return s
  end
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
  elseif sec.kind == "usb" then
    W.help:set_text("The USB-A hub tree. Enter shows a device's descriptors; Enter again goes back. R refreshes.")
    usb_hook()
    usb_refresh()
  elseif sec.kind == "usblog" then
    W.help:set_text("O starts or stops a capture of every USB transfer (developer mode, asked each time). "
                    .. "W writes it as a pcap for Wireshark.")
    W.out:set_items(#cap.lines > 0 and cap.lines or { cap.h and "Capturing..." or "Not capturing" })
  else
    W.help:set_text(string.format("O opens or closes the monitor, B changes the baud rate (now %d).%s", BAUDS[baud_i],
      sec.kind == "rs485" and " Termination is the DIP switch by the connector." or ""))
    W.out:set_items(mon and mon.sec == sec and mon.lines or { "Closed" })
  end
  status("")
end

function activate(i)
  local sec = SECTIONS[cur]
  if sec.kind == "i2c" then
    local lines = scans[sec.bus]
    local item = lines and lines[i]
    local addr = item and tonumber(item:match("^0x(%x+)"), 16)
    if not addr then return end
    local ok, dev = pcall(i2c.open, sec.bus, addr)
    if not ok or not dev then status("Open 0x" .. string.format("%02x", addr) .. " failed: " .. err_text(dev)); return end
    local raw, err = dev:writeread({ 0x00 }, 16)
    dev:close()
    if not raw then status(string.format("0x%02x reg read: %s", addr, tostring(err))); return end
    local hex = {}
    for k, b in ipairs(raw) do hex[k] = string.format("%02X", b) end
    ui.dialog(string.format("i2c.%s 0x%02x (regs 0x00-0x0F)", sec.bus, addr), table.concat(hex, " "), { "OK" })
    return
  end
  if sec.kind == "usb" then
    if usbv.mode == "tree" and usbv.rows[i] then
      usbv.mode, usbv.desc = "desc", usbv.rows[i]
    else
      usbv.mode = "tree"
    end
    usb_refresh()
    return
  end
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

win:command{ id = "scan", title = "Scan I2C bus", keys = "s", fn = scan }
win:command{ id = "open", title = "Open / close UART, RS-485 or USB capture", keys = "o", fn = function()
  local sec = SECTIONS[cur]
  if sec.kind == "usblog" then
    if cap.h and cap.h:stats().running then cap_stop() else
      if cap.h then cap.h:close(); cap.h = nil end
      cap_start()
    end
    W.out:set_items(#cap.lines > 0 and cap.lines or { cap.h and "Capturing..." or "Not capturing" })
    return
  end
  if sec.kind ~= "uart" and sec.kind ~= "rs485" then return end
  if mon and mon.sec == sec then mon_close(); show(cur) else mon_open(sec); show(cur) end
end }
win:command{ id = "baud", title = "Cycle UART / RS-485 baud rate", keys = "b", fn = function()
  baud_i = baud_i % #BAUDS + 1
  local sec = SECTIONS[cur]
  if mon and mon.sec == sec then mon_open(sec) end
  show(cur)
end }
win:command{ id = "refresh", title = "Refresh GPIO / USB", keys = "r", fn = function()
  if SECTIONS[cur].kind == "gpio" then W.out:set_items(pin_lines()) elseif SECTIONS[cur].kind == "usb" then usb_refresh() end
end }
win:command{ id = "adc", title = "Read ADC on selected GPIO pin", keys = "a", fn = function()
  if SECTIONS[cur].kind ~= "gpio" then return end
  local p = pin_list[W.out:selected() or 0]
  if not p then return end
  if not p.adc then status(p.name .. " has no ADC"); return end
  local mv, raw = adc.read(p.name, 16)
  status(mv and string.format("%s ADC: %d mV (raw %d)", p.name, mv, raw) or ("ADC: " .. tostring(raw)))
end }
win:command{ id = "release", title = "Release all open GPIO pins", keys = "x", fn = function()
  for name in pairs(pins) do set_pin_mode(name, nil) end
  if SECTIONS[cur].kind == "gpio" then W.out:set_items(pin_lines()) end
  status("Released all GPIO pins")
end }
win:command{ id = "save", title = "Save USB pcap capture", keys = "w", fn = function()
  if SECTIONS[cur].kind == "usblog" then cap_save() end
end }

show(1)
timer.every(500, function()
  if SECTIONS[cur].kind == "gpio" and next(pins) then W.out:set_items(pin_lines()) end
end)

-- ---- self-check: the inspector's own paths ---------------------------------------------------------

function on_command(id)
  if id == "selfcheck_usb" then
    -- M8: the USB tab's own paths (usb.host must be granted; no capture: that asks every run).
    check.run{
      { "usb_tree", function()
          local lines, rows = usb_tree_lines()
          if #rows == 0 then return "SKIP", "nothing on USB-A" end
          return "PASS", #rows .. " device(s): " .. lines[1]:gsub("\t", " ")
        end },
      { "usb_descriptors", function()
          local _, rows = usb_tree_lines()
          if #rows == 0 then return "SKIP", "nothing on USB-A" end
          local n = 0
          for _, d in ipairs(rows) do n = n + #usb_desc_lines(d) end
          return n > 4 * #rows and "PASS" or "FAIL", n .. " descriptor lines for " .. #rows .. " device(s)"
        end },
    }
    return
  end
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
