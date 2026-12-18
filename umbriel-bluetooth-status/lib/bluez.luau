--!nonstrict
-- BlueZ / UPower readers for the Bluetooth Status desktop widget.
--
-- BlueZ is the primary source: org.bluez.Device1 gives the connection state,
-- alias and icon, while org.bluez.Battery1 gives the battery percentage.
-- UPower is the fallback for devices whose battery only shows up there, and
-- optionally adds wireless peripherals connected through a USB receiver.

local M = {}

local DEVICE_IFACE = "org.bluez.Device1"
local BATTERY_IFACE = "org.bluez.Battery1"
local ADAPTER_IFACE = "org.bluez.Adapter1"
local UPOWER_DEVICE_IFACE = "org.freedesktop.UPower.Device"

local function unwrap(value)
  if type(value) == "table" and value.type ~= nil then
    return value.data
  end
  return value
end

local function trimmed(value, fallback)
  local text = noctalia.string.trim(tostring(value or ""))
  if text == "" then
    return fallback or ""
  end
  return text
end

--- Sort rank + glyph for a BlueZ Icon property. Audio names are inspected
--- because BlueZ reports most headsets and earbuds as "audio-headset".
local function classifyBluetooth(icon, name)
  local lowerName = string.lower(name or "")
  local lowerIcon = string.lower(icon or "")

  if lowerIcon == "audio-card" or lowerIcon == "audio-speakers" then
    return "speaker", "device-speaker", 40
  end

  if lowerIcon == "audio-headset" or lowerIcon == "audio-headphones" then
    if string.find(lowerName, "buds", 1, true)
        or string.find(lowerName, "airpods", 1, true)
        or string.find(lowerName, "earbud", 1, true)
        or string.find(lowerName, "wf-", 1, true) then
      return "earbuds", "device-airpods", 25
    end
    if lowerIcon == "audio-headphones"
        or string.find(lowerName, "wh-", 1, true)
        or string.find(lowerName, "headphone", 1, true) then
      return "headphones", "headphones", 33
    end
    return "headset", "headset", 30
  end

  if lowerIcon == "phone" then
    return "phone", "device-mobile", 10
  end
  if lowerIcon == "watch" then
    return "watch", "device-watch", 20
  end
  if lowerIcon == "input-keyboard" then
    return "keyboard", "keyboard", 50
  end
  if lowerIcon == "input-mouse" then
    return "mouse", "mouse-2", 60
  end
  if lowerIcon == "input-gaming" then
    return "gamepad", "device-gamepad-2", 70
  end
  if lowerIcon == "input-tablet" then
    return "tablet", "device-tablet", 80
  end
  if lowerIcon == "computer" then
    return "computer", "device-laptop", 90
  end
  if lowerIcon == "video-display" then
    return "tv", "device-tv", 85
  end
  if lowerIcon == "printer" then
    return "printer", "printer", 95
  end
  if lowerIcon == "camera-photo" then
    return "camera", "camera", 97
  end
  if lowerIcon == "camera-video" then
    return "camera", "video", 97
  end
  if lowerIcon == "network-wireless" then
    return "network", "wifi", 99
  end
  if lowerIcon == "modem" then
    return "modem", "device-desktop", 99
  end
  return "other", "bluetooth", 100
end

--- UPower device type enum (org.freedesktop.UPower.Device.Type).
local function classifyUPower(deviceType)
  if deviceType == 5 then
    return "mouse", "mouse-2", 60
  elseif deviceType == 6 then
    return "keyboard", "keyboard", 50
  elseif deviceType == 8 then
    return "phone", "device-mobile", 10
  elseif deviceType == 10 then
    return "tablet", "device-tablet", 80
  elseif deviceType == 11 then
    return "computer", "device-laptop", 90
  elseif deviceType == 12 then
    return "gamepad", "device-gamepad-2", 70
  elseif deviceType == 13 or deviceType == 14 then
    return "pen", "pencil", 88
  elseif deviceType == 17 then
    return "headset", "headset", 30
  elseif deviceType == 18 then
    return "speaker", "device-speaker", 40
  elseif deviceType == 19 then
    return "headphones", "headphones", 33
  elseif deviceType == 22 then
    return "remote", "device-remote", 92
  elseif deviceType == 23 then
    return "printer", "printer", 95
  elseif deviceType == 25 then
    return "camera", "camera", 97
  elseif deviceType == 26 then
    return "wearable", "device-watch", 20
  elseif deviceType == 27 then
    return "toy", "device-gamepad-2", 70
  end
  return "other", "bluetooth", 100
end

local function addressKey(address)
  return string.lower((tostring(address or ""):gsub(":", "_")))
end

local function clampPercent(value)
  local percent = tonumber(value)
  if percent == nil then
    return nil
  end
  return math.max(0, math.min(100, math.floor(percent + 0.5)))
end

local function parseBlueZ(raw)
  local decoded, decodeError = noctalia.json.decode(raw)
  if type(decoded) ~= "table" then
    return nil, decodeError or "invalid BlueZ JSON"
  end

  local root = decoded.data
  if type(root) == "table" and type(root[1]) == "table" then
    root = root[1]
  end
  if type(root) ~= "table" then
    return nil, "unexpected BlueZ payload"
  end

  local state = {
    adapterPresent = false,
    adapterPowered = false,
    adapterName = "",
    devices = {},
  }

  for _, interfaces in pairs(root) do
    if type(interfaces) == "table" then
      local adapter = interfaces[ADAPTER_IFACE]
      if type(adapter) == "table" then
        state.adapterPresent = true
        state.adapterPowered = unwrap(adapter.Powered) == true
        state.adapterName = trimmed(unwrap(adapter.Alias) or unwrap(adapter.Name))
      end

      local device = interfaces[DEVICE_IFACE]
      if type(device) == "table" and unwrap(device.Connected) == true then
        local address = trimmed(unwrap(device.Address))
        local name = trimmed(unwrap(device.Alias) or unwrap(device.Name), address)
        local icon = trimmed(unwrap(device.Icon))
        local kind, glyph, rank = classifyBluetooth(icon, name)
        local batteryIface = interfaces[BATTERY_IFACE]
        local battery = nil
        if type(batteryIface) == "table" then
          battery = clampPercent(unwrap(batteryIface.Percentage))
        end

        table.insert(state.devices, {
          address = address,
          name = name,
          icon = icon,
          kind = kind,
          glyph = glyph,
          rank = rank,
          battery = battery,
          batterySource = battery ~= nil and "bluez" or nil,
        })
      end
    end
  end

  return state
end

local function parseUPower(raw)
  local decoded, decodeError = noctalia.json.decode(raw)
  if type(decoded) ~= "table" then
    return nil, decodeError or "invalid UPower JSON"
  end

  local root = decoded.data
  if type(root) == "table" and type(root[1]) == "table" then
    root = root[1]
  end
  if type(root) ~= "table" then
    return nil, "unexpected UPower payload"
  end

  local devices = {}
  for path, interfaces in pairs(root) do
    local device = type(interfaces) == "table" and interfaces[UPOWER_DEVICE_IFACE] or nil
    if type(device) == "table" and not string.find(tostring(path), "DisplayDevice", 1, true) then
      local deviceType = tonumber(unwrap(device.Type)) or 0
      -- Types 1-4 are line power, the machine battery, a UPS, and a monitor;
      -- 5-28 are the peripheral classes we care about.
      if deviceType >= 5 and deviceType <= 28 then
        table.insert(devices, {
          path = tostring(path),
          type = deviceType,
          name = trimmed(unwrap(device.Model) or unwrap(device.NativePath)),
          nativePath = trimmed(unwrap(device.NativePath)),
          percentage = clampPercent(unwrap(device.Percentage)),
          present = unwrap(device.IsPresent) ~= false,
        })
      end
    end
  end

  return devices
end

local function runBusctl(bus, path, callback)
  local started = noctalia.runAsync({
    "busctl",
    "--system",
    "--json=short",
    "call",
    bus,
    path,
    "org.freedesktop.DBus.ObjectManager",
    "GetManagedObjects",
  }, function(result)
    if type(result) ~= "table" then
      callback(nil, "no result from busctl")
      return
    end
    if result.exitCode ~= 0 then
      local message = trimmed(result.stderr, "busctl exited with code " .. tostring(result.exitCode))
      callback(nil, message)
      return
    end
    callback(result.stdout, nil)
  end, 5000)

  if not started then
    callback(nil, "could not start busctl")
  end
end

--- Reads BlueZ's object tree. Callback receives (state, error).
function M.fetchBlueZ(callback)
  runBusctl("org.bluez", "/", function(raw, errorMessage)
    if raw == nil then
      callback(nil, errorMessage)
      return
    end
    local state, parseError = parseBlueZ(raw)
    callback(state, parseError)
  end)
end

--- Reads UPower's object tree. Callback receives (devices, error).
function M.fetchUPower(callback)
  runBusctl("org.freedesktop.UPower", "/org/freedesktop/UPower", function(raw, errorMessage)
    if raw == nil then
      callback(nil, errorMessage)
      return
    end
    local devices, parseError = parseUPower(raw)
    callback(devices, parseError)
  end)
end

local function findUPowerMatch(device, upowerDevices, used)
  local key = addressKey(device.address)
  local lowerName = string.lower(device.name or "")

  if key ~= "" then
    for index, upowerDevice in ipairs(upowerDevices) do
      if not used[index] then
        local nativePath = string.lower(upowerDevice.nativePath or "")
        if string.find(nativePath, key, 1, true) then
          used[index] = true
          return upowerDevice
        end
      end
    end
  end

  if lowerName ~= "" then
    for index, upowerDevice in ipairs(upowerDevices) do
      if not used[index] then
        local model = string.lower(upowerDevice.name or "")
        if model ~= "" and model == lowerName then
          used[index] = true
          return upowerDevice
        end
      end
    end
  end

  return nil
end

--- Fills missing BlueZ percentages from UPower and, when requested, appends
--- UPower-only peripherals (USB receiver mice, keyboards, headsets).
function M.mergeUPower(devices, upowerDevices, includePeripherals)
  local used = {}

  for _, device in ipairs(devices) do
    local match = findUPowerMatch(device, upowerDevices, used)
    if match ~= nil then
      if device.battery == nil and match.percentage ~= nil then
        device.battery = match.percentage
        device.batterySource = "upower"
      end
      if device.kind == "other" and device.battery ~= nil then
        local kind, glyph, rank = classifyUPower(match.type)
        device.kind = kind
        device.glyph = glyph
        device.rank = rank
      end
    end
  end

  if not includePeripherals then
    return devices
  end

  for index, upowerDevice in ipairs(upowerDevices) do
    if not used[index] and upowerDevice.present and upowerDevice.percentage ~= nil then
      local kind, glyph, rank = classifyUPower(upowerDevice.type)
      table.insert(devices, {
        address = "",
        name = upowerDevice.name ~= "" and upowerDevice.name or kind,
        kind = kind,
        glyph = glyph,
        rank = rank,
        battery = upowerDevice.percentage,
        batterySource = "upower",
        external = true,
      })
    end
  end

  return devices
end

--- Sorts a device list in place: by type, by battery level, or by name.
function M.sortDevices(devices, mode)
  if mode == "battery" then
    table.sort(devices, function(a, b)
      local aBattery = a.battery
      local bBattery = b.battery
      if aBattery == nil then
        aBattery = 101
      end
      if bBattery == nil then
        bBattery = 101
      end
      if aBattery ~= bBattery then
        return aBattery < bBattery
      end
      return string.lower(a.name) < string.lower(b.name)
    end)
  elseif mode == "name" then
    table.sort(devices, function(a, b)
      return string.lower(a.name) < string.lower(b.name)
    end)
  else
    table.sort(devices, function(a, b)
      if a.rank ~= b.rank then
        return a.rank < b.rank
      end
      return string.lower(a.name) < string.lower(b.name)
    end)
  end
  return devices
end

return M
