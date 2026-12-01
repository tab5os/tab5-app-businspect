-- Bus Inspector: every bus and pin on the ports, from the keyboard.
--   Up/Down (left)  pick a bus (Ctrl+Up/Down from anywhere)    Tab  move between the panes
--   I2C:           S scans; Enter on an address dumps registers 0x00-0x0F
--   UART / RS-485: O opens or closes the monitor, B next baud rate, type + Enter sends a line,
--                  Ctrl+S saves the log
--   GPIO:          Enter on a pin cycles  input -> input pull-up -> output low -> output high -> released
--                  R reads every pin again, A reads the ADC, X releases every pin
--   USB devices:   Enter shows a device's descriptors (Enter again: back to the tree), R refreshes
--   USB capture:   O starts / stops a capture (developer mode), Ctrl+S saves it as a pcap
--   Everywhere:    Ctrl+K clears, Ctrl+Aa+S shows the last saved file in Files
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local gpio  = require "tb.gpio"
local adc   = require "tb.adc"
local uart  = require "tb.uart"
local rs485 = require "tb.rs485"
local timer = require "tb.timer"
local fs    = require "tb.fs"
local apps  = require "tb.apps"
local check = require "selfcheck"
local usb   = require "tb.usb"

-- `side`: the sidebar label (short), `title`: the pane heading.
local SECTIONS = {
  { kind = "i2c", bus = "porta", side = "I2C Port A", title = "I2C · Port A (Grove)" },
  { kind = "i2c", bus = "sys", side = "I2C M5-Bus", title = "I2C · M5-Bus (system bus)" },
  { kind = "i2c", bus = "kbd", side = "I2C side", title = "I2C · side header" },
  { kind = "uart", port = "bus", side = "UART G37/G38", title = "UART · M5-Bus G37/G38" },
  { kind = "uart", port = "debug", side = "UART G6/G7", title = "UART · M5-Bus G6/G7" },
  { kind = "uart", port = "porta", side = "UART Port A", title = "UART · Port A (Grove)" },
  { kind = "rs485", port = "rs485", side = "RS-485", title = "RS-485" },
  { kind = "gpio", side = "GPIO", title = "GPIO · every port pin" },
  { kind = "usb", side = "USB devices", title = "USB · devices" },
  { kind = "usblog", side = "USB capture", title = "USB · capture" },
}
local BAUDS = { 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600 }
local MODES = { "in", "in pull-up", "out low", "out high" }
local SCROLLBACK = 200

local cur = 1
local scans = {}            -- bus -> { lines = {...}, addrs = {...} }
local mon = nil             -- { h, sec, lines, dirty }
local baud_i = 5
local pins = {}             -- name -> { h, mode index }
local last_saved = nil      -- path of the last file written (Show in Files)
local compact = false
local per_row = 16          -- hex bytes per row: 16, 8 or 4, by the pane's width
local suspended = false

local names = {}
for i, s in ipairs(SECTIONS) do names[i] = s.side end

local win = ui.window{
  title = "Bus Inspector",
  on_resize = function(w, width, height) on_resize(width, height) end,
  ui.split{ ratio = 0.27, id = "split",
    ui.list{ items = names, id = "sections", on_select = function(w, i) if i ~= cur then show(i) end end },
    ui.column{ grow = 1,
      ui.row{
        ui.text{ "", id = "title", style = "title", grow = 1 },
        ui.text{ "Ctrl+Up/Down: bus", id = "navhint", style = "small", hidden = true },
      },
      ui.text{ "", id = "help", style = "dim", wrap = true },
      ui.list{ items = {}, id = "out", grow = 1, on_activate = function(w, i, item) activate(i) end },
      ui.text{ "", id = "detail", style = "mono", hidden = true },
      ui.field{ placeholder = "Type a line, Enter sends it", id = "send", hidden = true,
                on_submit = function(w, text) send(text) w:set_text("") end },
      ui.row{ id = "btns",
        ui.button{ "Scan", id = "b_scan", hint = "S", on_press = function() scan() end },
        ui.button{ "Open monitor", id = "b_open", hint = "O", on_press = function() toggle_open() end },
        ui.button{ "Baud 115200", id = "b_baud", hint = "B", on_press = function() next_baud() end },
        ui.button{ "Refresh", id = "b_refresh", hint = "R", on_press = function() refresh() end },
        ui.button{ "Read ADC", id = "b_adc", hint = "A", on_press = function() read_adc() end },
        ui.button{ "Release all", id = "b_release", hint = "X", on_press = function() release_all() end },
        ui.button{ "Save pcap", id = "b_save", hint = "Ctrl+S", on_press = function() save() end },
        ui.button{ "Show in Files", id = "b_reveal", on_press = function() reveal() end },
      },
      ui.text{ "", id = "status", style = "small" },
    },
  },
}
local W = {}
for _, id in ipairs{ "split", "sections", "title", "navhint", "help", "out", "detail", "send", "status", "b_scan", "b_open",
                     "b_baud", "b_refresh", "b_adc", "b_release", "b_save", "b_reveal" } do
  W[id] = win:find(id)
end

-- One short sentence; never a list of shortcuts (those live in the palette).
local function status(t) W.status:set_text(t or "") end

local function err_text(e)
  e = tostring(e)
  return (e:gsub("^.-:%d+: ", ""))
end

local function sec_now() return SECTIONS[cur] end

-- Hex rows: "00  12 34 ..." with 16 (or 8 in a narrow pane) bytes a row, an
-- extra space after every 8. `t` is a string or a table of byte values.
local function hex_rows(t, base)
  local per = per_row
  local n = #t
  local function byte(i) return type(t) == "string" and t:byte(i) or t[i] end
  local rows = {}
  for off = 0, n - 1, per do
    local parts = {}
    for k = 0, per - 1 do
      local i = off + k + 1
      if i > n then break end
      parts[#parts + 1] = string.format("%02X", byte(i))
      if k == 7 and per == 16 and i < n then parts[#parts] = parts[#parts] .. " " end
    end
    rows[#rows + 1] = string.format("%02X  %s", (base or 0) + off, table.concat(parts, " "))
  end
  return rows
end

local regs = nil            -- { bus, addr, raw } of the last register dump (redrawn on resize)

local function set_detail(text)
  if text and text ~= "" then
    W.detail:set_text(text)
    W.detail:show()
  else
    W.detail:hide(true)
  end
end

-- ---- GPIO --------------------------------------------------------------------------------------

local pin_list = gpio.pins()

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
      what = p.state == "bus" and "used by a bus" or "used by another app"
    end
    local tags = (p.adc and "  ADC" or "") .. (p.strapping and "  strap" or "")
    out[i] = p.name .. tags .. "\t" .. what
  end
  return out
end

local last_pins = ""
local function pins_refresh(force)
  local lines = pin_lines()
  local key = table.concat(lines, "\n")
  if force or key ~= last_pins then
    last_pins = key
    W.out:set_items(lines)
  end
end

local function set_pin_mode(name, mode)
  local p = pins[name]
  if p then p.h:close() pins[name] = nil end
  if not mode then return end
  local opts = ({ { mode = "in" }, { mode = "in", pull = "up" }, { mode = "out", value = 0 },
                  { mode = "out", value = 1 } })[mode]
  local ok, h, warn = pcall(gpio.open, name, opts)
  if not ok then status(err_text(h)) return end
  pins[name] = { h = h, mode = mode }
  status(warn or (name .. " set to " .. MODES[mode]))
end

-- ---- monitor -----------------------------------------------------------------------------------

local flush_tmr = nil       -- one 4 Hz timer flushes the monitor and the capture log

local function mon_close()
  if mon then mon.h:close() mon = nil end
  W.send:hide(true)
end

local function mon_push(line)
  table.insert(mon.lines, 1, os.date("%H:%M:%S  ") .. line)
  if #mon.lines > SCROLLBACK then table.remove(mon.lines) end
  mon.dirty = true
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
  mon = { h = h, sec = sec, lines = {}, dirty = false }
  h:on_line(function(n, line)
    local shown = (line or ""):gsub("[%c\128-\255]", "."):sub(1, 200)
    mon_push("< " .. shown)
  end)
  status(warn or string.format("Monitor open at %d 8N1", BAUDS[baud_i]))
end

function send(text)
  if not mon then return end
  mon.h:write(text .. "\r\n")
  mon_push("> " .. text)
end

-- ---- USB (M8) ----------------------------------------------------------------------------------

local usbv = { mode = "tree", rows = {}, desc = nil, hooked = false }
local cap = { h = nil, lines = {}, path = nil, dirty = false }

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
    local hint = compact and d.vidpid
                 or string.format("%s  %s, %s%s", d.vidpid, d.kind, d.speed, d.hub_port > 0 and (", port " .. d.hub_port) or "")
    out[#out + 1] = string.rep("   ", d.depth) .. d.name .. "\t" .. hint
    rows[#rows + 1] = d
    for _, c in ipairs(devs) do if c.parent_addr == d.addr and c.depth == d.depth + 1 then add(c) end end
  end
  for _, d in ipairs(devs) do if d.depth == 0 then add(d) end end
  for _, d in ipairs(devs) do add(d) end
  return out, rows
end

-- Decoded descriptor lines (label \t value) and the raw bytes as mono hex rows.
local function usb_desc_lines(d)
  local ds = usb.descriptors(d)
  if not ds then return { "Device is gone\tEnter: back" }, "" end
  local out = {
    "Device\t" .. string.format("%04x:%04x  %s %s", ds.vid, ds.pid, ds.maker, ds.product),
    "Serial\t" .. (ds.serial ~= "" and ds.serial or "none"),
    "USB / EP0\t" .. string.format("%s, %d bytes, version %s", ds.usb, ds.mps0, ds.version),
    "Class\t" .. string.format("%02x/%02x/%02x", ds.class, ds.subclass, ds.protocol),
    "Power\t" .. string.format("%d mA%s%s", ds.power_ma or 0, ds.self_powered and ", self-powered" or "",
                                ds.remote_wakeup and ", wake-up" or ""),
  }
  for _, i in ipairs(ds.interfaces or {}) do
    out[#out + 1] = string.format("Interface %d.%d\t%s  %02x/%02x/%02x", i.number, i.alt, i.kind, i.class,
                                  i.subclass, i.protocol)
    for _, e in ipairs(i.endpoints) do
      out[#out + 1] = string.format("   EP %02x %s\t%s, %d bytes%s", e.address, e.dir, e.type, e.mps,
                                    e.interval > 0 and (", every " .. e.interval) or "")
    end
  end
  local hex = { "Device descriptor" }
  for _, r in ipairs(hex_rows(ds.device or "")) do hex[#hex + 1] = r end
  local c = ds.config or ""
  if #c > 0 then
    hex[#hex + 1] = "Configuration (" .. #c .. " bytes)"
    local max = per_row * 6
    for _, r in ipairs(hex_rows(c:sub(1, max))) do hex[#hex + 1] = r end
    if #c > max then hex[#hex + 1] = "..." end
  end
  return out, table.concat(hex, "\n"), #hex
end

local function usb_refresh()
  if sec_now().kind ~= "usb" then return end
  if usbv.mode == "tree" then
    local lines
    lines, usbv.rows = usb_tree_lines()
    W.out:set_items(#lines > 0 and lines or { "Nothing on USB-A; plug a device in" })
    set_detail(nil)
    W.help:set_text(#lines > 0 and "Enter shows the descriptors." or "Devices show up here when plugged in.")
  else
    local lines, hex = usb_desc_lines(usbv.desc)
    W.out:set_items(lines)
    set_detail(hex)
    W.help:set_text("Enter goes back to the list.")
  end
end

local function usb_hook()
  if usbv.hooked then return end
  usb.on("attach", function() usb_refresh() end)
  usb.on("detach", function(d)
    if usbv.desc and usbv.desc.id == d.id then usbv.mode = "tree" end
    usb_refresh()
  end)
  usbv.hooked = true
end

local function cap_line(t)
  local line = string.format("%8.3f %s %-9s ep %02x dev %d len %d%s%s%s", (t.t_ms % 100000) / 1000, t.kind, t.type,
                             t.ep, t.addr, t.len, t.status ~= 0 and t.status ~= -115 and (" status " .. t.status) or "",
                             t.setup and ("  setup " .. t.setup) or "", t.data ~= "" and ("  " .. t.data) or "")
  table.insert(cap.lines, 1, line)
  if #cap.lines > SCROLLBACK then table.remove(cap.lines) end
  cap.dirty = true
end

local function cap_running() return cap.h ~= nil and cap.h:stats().running end

local function size_text(n)
  if n < 1024 then return n .. " B" end
  if n < 1048576 then return string.format("%.1f KB", n / 1024) end
  return string.format("%.1f MB", n / 1048576)
end

local function cap_items()
  if #cap.lines > 0 then return cap.lines end
  if cap_running() then return { "Waiting for USB traffic..." } end
  if cap.h then return { "No transfers captured" } end
  return { "Press O to start a capture" }
end

local function cap_start(kb, snap)
  if cap.h then return true end
  local ok, h, err = pcall(usb.capture, { buffer_kb = kb or 1024, snaplen = snap or 256 })
  if not ok then
    h, err = nil, err_text(h)
    if err:find("not declared", 1, true) then err = "unavailable, usb.raw can't be granted" end
  end
  if not h then status("Capture: " .. tostring(err)) return nil, err end
  cap.h = h
  cap.lines = {}
  h:on_transfer(cap_line)
  status("Capturing; the file keeps every transfer")
  return true
end

local function cap_stop()
  if not cap.h then return end
  cap.h:stop()
  local st = cap.h:stats()
  status(string.format("Stopped: %d transfers, %s, %d dropped", st.records, size_text(st.bytes), st.dropped))
  return st
end

local function cap_save(path)
  if not cap.h then status("Nothing captured yet") return end
  local bytes, real = cap.h:save(path or "data:/usb.pcap")
  cap.path = real
  if bytes then
    last_saved = path or "data:/usb.pcap"
    status(string.format("Saved %s (%s)", last_saved, size_text(bytes)))
  else
    status("Save failed: " .. tostring(real))
  end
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

-- ---- throttled refresh (≤ 4 list rebuilds a second; nothing while suspended) ---------------------

local function flush()
  local sec = sec_now()
  if mon and mon.dirty and mon.sec == sec then
    mon.dirty = false
    W.out:set_items(mon.lines)
  end
  if cap.dirty and sec.kind == "usblog" then
    cap.dirty = false
    W.out:set_items(cap_items())
  end
  if sec.kind == "gpio" and next(pins) then pins_refresh() end
end

local function timers_update()
  local want = not suspended and (mon ~= nil or cap.h ~= nil or next(pins) ~= nil)
  if want and not flush_tmr then
    flush_tmr = timer.every(250, flush)
  elseif not want and flush_tmr then
    timer.cancel(flush_tmr)
    flush_tmr = nil
  end
end

-- ---- sections ----------------------------------------------------------------------------------

local function buttons(list)
  local on = {}
  for _, id in ipairs(list) do on[id] = true end
  for _, id in ipairs{ "b_scan", "b_open", "b_baud", "b_refresh", "b_adc", "b_release", "b_save", "b_reveal" } do
    W[id]:hide(not on[id])
  end
end

-- The rows for an I2C bus; while there are none, the list's empty text says why.
local function i2c_items(sec)
  local sc = scans[sec.bus]
  W.out:set_empty(not sc and "Press S to scan the bus" or "No device answered")
  return sc and sc.lines or {}
end

function show(i, keep_status)
  cur = i
  local sec = SECTIONS[i]
  W.title:set_text(compact and sec.side or sec.title)
  local open_here = mon and mon.sec == sec
  W.send:hide(not open_here)
  set_detail(nil)
  W.out:set_empty("")
  if sec.kind == "i2c" then
    W.help:set_text(sec.bus == "porta" and "Scans 0x08-0x77. Enter on an address reads its registers."
                    or "Scans free addresses; system devices are skipped.")
    W.out:set_items(i2c_items(sec))
    buttons{ "b_scan" }
  elseif sec.kind == "gpio" then
    W.help:set_text("Enter cycles a pin: in, pull-up, out low, out high, off.")
    pins_refresh(true)
    W.b_adc:set_text(compact and "ADC" or "Read ADC")
    W.b_release:set_text(compact and "Release" or "Release all")
    buttons{ "b_refresh", "b_adc", "b_release" }
  elseif sec.kind == "usb" then
    buttons{ "b_refresh" }
    local ok, e = pcall(function() usb_hook() usb_refresh() end)
    if not ok then
      W.help:set_text("Needs access to the USB-A port.")
      W.out:set_items{ "USB access was denied; allow it in Settings > Apps" }
      if not keep_status then status(err_text(e)) end
      return
    end
  elseif sec.kind == "usblog" then
    W.help:set_text("Every USB transfer, saved as a pcap (developer mode).")
    W.out:set_items(cap_items())
    W.b_open:set_text(cap_running() and (compact and "Stop" or "Stop capture") or (compact and "Start" or "Start capture"))
    W.b_save:set_text(compact and "Save" or "Save pcap")
    local b = { "b_open" }
    if cap.h then b[#b + 1] = "b_save" end
    if (last_saved or ""):find("%.pcap$") then b[#b + 1] = "b_reveal" end
    buttons(b)
  else
    W.help:set_text(sec.kind == "rs485" and "Half duplex. Termination is the DIP switch by the connector."
                    or "Received lines; the ones you send start with >.")
    W.out:set_items(open_here and (#mon.lines > 0 and mon.lines or { "Listening..." })
                    or { "Press O to open the monitor" })
    W.b_open:set_text(compact and (open_here and "Close" or "Open") or (open_here and "Close monitor" or "Open monitor"))
    W.b_baud:set_text(compact and tostring(BAUDS[baud_i]) or ("Baud " .. BAUDS[baud_i]))
    local b = { "b_open", "b_baud" }
    if last_saved and last_saved:find("%.log$") then b[#b + 1] = "b_reveal" end
    buttons(b)
  end
  if not keep_status then status("") end
end

function show_regs()
  if not regs or sec_now().bus ~= regs.bus then return end
  local head = ({ [4] = "    00 01 02 03", [8] = "    00 01 02 03 04 05 06 07" })[per_row]
               or "    00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F"
  set_detail(string.format("0x%02X registers 0x00-0x0F\n%s\n%s", regs.addr, head, table.concat(hex_rows(regs.raw), "\n")))
end

function activate(i)
  local sec = sec_now()
  if sec.kind == "i2c" then
    local sc = scans[sec.bus]
    local addr = sc and sc.addrs[i]
    if not addr then return end
    local ok, dev = pcall(i2c.open, sec.bus, addr)
    if not ok or not dev then status(string.format("0x%02X: %s", addr, err_text(dev))) return end
    local raw, err = dev:writeread({ 0x00 }, 16)
    dev:close()
    if not raw then status(string.format("0x%02X register read: %s", addr, tostring(err))) return end
    regs = { bus = sec.bus, addr = addr, raw = raw }
    show_regs()
    status(string.format("Read 16 bytes from 0x%02X at %s", addr, os.date("%H:%M:%S")))
    return
  end
  if sec.kind == "usb" then
    if usbv.mode == "tree" and usbv.rows[i] then
      usbv.mode, usbv.desc = "desc", usbv.rows[i]
    else
      usbv.mode = "tree"
    end
    usb_refresh()
    W.out:select(1)
    return
  end
  if sec.kind ~= "gpio" then return end
  local p = pin_list[i]
  if not p then return end
  local mine = pins[p.name]
  local nextm = mine and (mine.mode < #MODES and mine.mode + 1 or nil) or 1
  set_pin_mode(p.name, nextm)
  if not nextm then status(p.name .. " released") end
  pins_refresh(true)
  W.out:select(i)
  timers_update()
end

function scan()
  local sec = sec_now()
  if sec.kind ~= "i2c" then return end
  status("Scanning i2c." .. sec.bus .. "...")
  local ok, list, err = pcall(i2c.scan, sec.bus)
  if not ok then status(err_text(list)) return end
  if not list then status("Scan failed: " .. tostring(err)) return end
  local lines, addrs = {}, {}
  for _, a in ipairs(list) do
    lines[#lines + 1] = string.format("0x%02X\tanswers", a)
    addrs[#addrs + 1] = a
  end
  scans[sec.bus] = { lines = lines, addrs = addrs }
  regs = nil
  if sec_now() == sec then W.out:set_items(i2c_items(sec)) set_detail(nil) end
  status(string.format("%d device%s at %s", #list, #list == 1 and "" or "s", os.date("%H:%M:%S")))
end

function toggle_open()
  local sec = sec_now()
  if sec.kind == "usblog" then
    if cap_running() then cap_stop() else
      if cap.h then cap.h:close(); cap.h = nil end
      cap_start()
    end
    show(cur, true)
  elseif sec.kind == "uart" or sec.kind == "rs485" then
    if mon and mon.sec == sec then
      mon_close()
      show(cur)
      status("Monitor closed")
    else
      mon_open(sec)
      show(cur, true)
      if mon then W.send:focus() end
    end
  end
  timers_update()
end

function next_baud()
  local sec = sec_now()
  if sec.kind ~= "uart" and sec.kind ~= "rs485" then return end
  baud_i = baud_i % #BAUDS + 1
  local reopen = mon and mon.sec == sec
  if reopen then mon_open(sec) end
  show(cur)
  status(reopen and string.format("Reopened at %d 8N1", BAUDS[baud_i]) or ("Baud rate " .. BAUDS[baud_i]))
  timers_update()
end

function refresh()
  local k = sec_now().kind
  if k == "gpio" then pins_refresh(true) status("Read every pin at " .. os.date("%H:%M:%S"))
  elseif k == "usb" then show(cur) end
end

function read_adc()
  if sec_now().kind ~= "gpio" then return end
  local p = pin_list[W.out:selected() or 0]
  if not p then return end
  if not p.adc then status(p.name .. " has no ADC") return end
  local ok, mv, raw = pcall(adc.read, p.name, 16)
  if not ok then mv, raw = nil, mv end
  status(mv and string.format("%s: %d mV (raw %d)", p.name, mv, raw) or ("ADC: " .. err_text(raw)))
end

function release_all()
  for name in pairs(pins) do set_pin_mode(name, nil) end
  if sec_now().kind == "gpio" then pins_refresh(true) end
  status("Released every pin")
  timers_update()
end

function save()
  local sec = sec_now()
  if sec.kind == "usblog" then
    cap_save()
  elseif (sec.kind == "uart" or sec.kind == "rs485") and mon and mon.sec == sec and #mon.lines > 0 then
    local path = string.format("data:/%s-%s.log", sec.port, os.date("%Y%m%d-%H%M%S"))
    local rev = {}
    for k = #mon.lines, 1, -1 do rev[#rev + 1] = mon.lines[k] end
    local ok, err = fs.write(path, table.concat(rev, "\n") .. "\n")
    if ok then last_saved = path status("Saved " .. path) else status("Save failed: " .. tostring(err)) end
  else
    status("Nothing to save here")
    return
  end
  show(cur, true)
end

function reveal()
  if not last_saved then status("Nothing saved yet") return end
  local ok, err = apps.open(last_saved, "com.tab5os.files")
  if not ok and err ~= "cancelled" then
    ok, err = apps.open((last_saved:gsub("[^/]+$", "")))
  end
  if not ok and err ~= "cancelled" then status("Files: " .. tostring(err)) end
end

local function clear()
  local sec = sec_now()
  if sec.kind == "usblog" then cap.lines = {} cap.dirty = false
  elseif sec.kind == "i2c" then scans[sec.bus] = nil regs = nil
  elseif mon and mon.sec == sec then mon.lines = {} mon.dirty = false end
  show(cur)
end

local function step_section(d)
  local i = (cur - 1 + d) % #SECTIONS + 1
  W.sections:select(i)
  show(i)
end

function on_resize(width, height)
  W.help:hide(height < 320)          -- an overlay corner: the list matters more
  local c = width < 720
  -- The right pane is ~73% of the window with the sidebar, all of it without.
  local pane = c and width or width * 0.73
  local chars = (pane - 24) // 15           -- mono glyphs are ~14.5 px wide
  local per = chars >= 54 and 16 or chars >= 28 and 8 or 4
  if c == compact and per == per_row then return end
  local entering = c and not compact
  compact, per_row = c, per
  W.split.left:hide(c)
  W.navhint:hide(not c or width < 560)
  show(cur, true)
  if entering and width < 560 then status("Ctrl+Up/Down switches the bus") end
  if sec_now().kind == "i2c" then show_regs() end
end

win:command{ id = "scan", title = "Scan I2C bus", keys = "s", fn = scan }
win:command{ id = "open", title = "Open / close monitor or capture", keys = "o", fn = toggle_open }
win:command{ id = "baud", title = "Next baud rate", keys = "b", fn = next_baud }
win:command{ id = "refresh", title = "Refresh", keys = "r", fn = refresh }
win:command{ id = "adc", title = "Read ADC on the selected pin", keys = "a", fn = read_adc }
win:command{ id = "release", title = "Release all GPIO pins", keys = "x", fn = release_all }
win:command{ id = "save", title = "Save log / pcap", keys = "Ctrl+S", fn = save }
win:command{ id = "reveal", title = "Show in Files", keys = "Ctrl+Aa+S", fn = reveal }
win:command{ id = "clear", title = "Clear", keys = "Ctrl+K", fn = clear }
win:command{ id = "next_section", title = "Next bus", keys = "Ctrl+Down", fn = function() step_section(1) end }
win:command{ id = "prev_section", title = "Previous bus", keys = "Ctrl+Up", fn = function() step_section(-1) end }

function on_suspend() suspended = true timers_update() end
function on_resume() suspended = false timers_update() flush() end

show(1)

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
          for _, d in ipairs(rows) do
            local lines, _, nhex = usb_desc_lines(d)
            n = n + #lines + (nhex or 0)
          end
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
  timers_update()
  show(cur)
end
