--!nonstrict
-- Bluetooth Status desktop widget.
--
-- Shows an iOS-style battery ring for every connected Bluetooth device:
-- a circular gauge with the device glyph centered inside it and the
-- remaining percentage underneath. Data comes from BlueZ (with a UPower
-- fallback) over busctl, so no root access or extra daemon is required.
--
-- Test hooks:
--   noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all refresh
--   noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo
--   noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo off

local bluez = require("./lib/bluez.luau")

local state = {
  adapterPresent = false,
  adapterPowered = false,
  adapterName = "",
  devices = {},
  loaded = false,
  busy = false,
  error = "",
}

local demoDevices = nil
local lastLoggedError = ""

local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

local function colorSetting(key, fallback)
  local value = noctalia.getConfig(key)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return fallback
end

local function readSettings()
  local sort = noctalia.getConfig("sort")
  if sort ~= "battery" and sort ~= "name" then
    sort = "kind"
  end

  return {
    refreshSeconds = clamp(tonumber(noctalia.getConfig("refresh_seconds")) or 15, 5, 300),
    showTitle = noctalia.getConfig("show_title") == true,
    showNames = noctalia.getConfig("show_names") == true,
    showWithoutBattery = noctalia.getConfig("show_without_battery") == true,
    hideWhenEmpty = noctalia.getConfig("hide_when_empty") == true,
    ringSize = clamp(math.floor(tonumber(noctalia.getConfig("ring_size")) or 64), 32, 200),
    ringThickness = clamp(math.floor(tonumber(noctalia.getConfig("ring_thickness")) or 5), 1, 24),
    iconSize = clamp(math.floor(tonumber(noctalia.getConfig("icon_size")) or 26), 10, 96),
    percentSize = clamp(math.floor(tonumber(noctalia.getConfig("percent_size")) or 15), 8, 48),
    nameSize = clamp(math.floor(tonumber(noctalia.getConfig("name_size")) or 11), 8, 28),
    lowThreshold = clamp(math.floor(tonumber(noctalia.getConfig("low_threshold")) or 20), 0, 100),
    color = colorSetting("color", "primary"),
    lowColor = colorSetting("low_color", "error"),
    trackColor = colorSetting("track_color", "surface_container_highest"),
    iconColor = colorSetting("icon_color", "on_surface"),
    sort = sort,
    maxDevices = clamp(math.floor(tonumber(noctalia.getConfig("max_devices")) or 0), 0, 16),
    includeUsbPeripherals = noctalia.getConfig("include_usb_peripherals") == true,
  }
end

local function activeDevices()
  if demoDevices ~= nil then
    return demoDevices
  end
  return state.devices
end

local function visibleDevices(settings)
  local list = {}
  for _, device in ipairs(activeDevices()) do
    if device.battery ~= nil or settings.showWithoutBattery then
      table.insert(list, device)
    end
  end
  bluez.sortDevices(list, settings.sort)

  local hiddenCount = 0
  if settings.maxDevices > 0 and #list > settings.maxDevices then
    hiddenCount = #list - settings.maxDevices
    while #list > settings.maxDevices do
      table.remove(list)
    end
  end
  return list, hiddenCount
end

local function renderDevice(device, settings)
  local ringSize = settings.ringSize
  local iconSize = settings.iconSize
  local percent = device.battery
  local low = percent ~= nil and percent <= settings.lowThreshold
  local ringColor = low and settings.lowColor or settings.color
  local textColor = low and settings.lowColor or "on_surface"
  local progress = percent ~= nil and (percent / 100.0) or 0.0
  local percentText = percent ~= nil and (tostring(percent) .. "%") or noctalia.tr("battery_unknown")
  local cellWidth = settings.showNames and (ringSize + 24) or ringSize

  local children = {
    -- The ring and the glyph share one fixed-size square: the glyph is laid
    -- out below the ring and pulled back over its center with a paint-only
    -- translate, while `clip` keeps the cell exactly ring-sized.
    ui.column({ width = ringSize, height = ringSize, align = "center", clip = true }, {
      ui.ring({
        width = ringSize,
        height = ringSize,
        thickness = settings.ringThickness,
        progress = progress,
        fill = ringColor,
        track = settings.trackColor,
      }),
      ui.glyph({
        name = device.glyph or "bluetooth",
        size = iconSize,
        width = iconSize,
        height = iconSize,
        color = settings.iconColor,
        translateY = -(ringSize + iconSize) / 2,
      }),
    }),
    ui.label({
      text = percentText,
      fontSize = settings.percentSize,
      fontWeight = "bold",
      color = textColor,
      textAlign = "center",
      maxWidth = cellWidth,
    }),
  }

  if settings.showNames then
    table.insert(children, ui.label({
      text = device.name or "",
      fontSize = settings.nameSize,
      color = "on_surface_variant",
      textAlign = "center",
      maxWidth = cellWidth,
      maxLines = 1,
    }))
  end

  return ui.column({
    width = cellWidth,
    gap = settings.showNames and 2 or 4,
    align = "center",
  }, children)
end

local function renderEmpty(settings)
  local glyph = "bluetooth"
  local text = noctalia.tr("no_devices")
  local detail = ""

  if not state.loaded then
    text = noctalia.tr("loading")
  elseif state.error ~= "" then
    glyph = "bluetooth-off"
    text = noctalia.tr("read_error")
    detail = state.error
  elseif not state.adapterPresent then
    glyph = "bluetooth-off"
    text = noctalia.tr("no_adapter")
  elseif not state.adapterPowered then
    glyph = "bluetooth-off"
    text = noctalia.tr("bluetooth_off")
  end

  local children = {
    ui.glyph({
      name = glyph,
      size = math.max(28, math.floor(settings.ringSize * 0.5)),
      color = "on_surface_variant",
    }),
    ui.label({
      text = text,
      fontSize = math.max(11, settings.percentSize - 2),
      color = "on_surface_variant",
      textAlign = "center",
      maxWidth = math.max(150, settings.ringSize * 2.2),
    }),
  }

  if detail ~= "" then
    table.insert(children, ui.label({
      text = detail,
      fontSize = 10,
      color = "on_surface_variant",
      textAlign = "center",
      maxWidth = math.max(180, settings.ringSize * 2.6),
      maxLines = 3,
    }))
  end

  return ui.column({ gap = 6, align = "center", paddingV = 2 }, children)
end

local function render()
  local settings = readSettings()
  local list, hiddenCount = visibleDevices(settings)

  if settings.hideWhenEmpty then
    desktopWidget.setVisible(#list > 0 or not state.loaded)
  else
    desktopWidget.setVisible(true)
  end

  local content
  if #list == 0 then
    content = renderEmpty(settings)
  else
    local cells = {}
    for _, device in ipairs(list) do
      table.insert(cells, renderDevice(device, settings))
    end
    if hiddenCount > 0 then
      table.insert(cells, ui.label({
        text = noctalia.tr("more", { count = hiddenCount }),
        fontSize = settings.percentSize,
        fontWeight = "bold",
        color = "on_surface_variant",
      }))
    end

    local body = {}
    if settings.showTitle then
      table.insert(body, ui.label({
        text = noctalia.tr("title"),
        fontSize = math.max(10, math.floor(settings.ringSize * 0.18)),
        fontWeight = "medium",
        color = "on_surface_variant",
      }))
    end
    table.insert(body, ui.row({
      gap = math.max(12, math.floor(settings.ringSize * 0.28)),
      align = "center",
      justify = "start",
    }, cells))
    content = ui.column({ gap = settings.showTitle and 6 or 0, align = "start" }, body)
  end

  desktopWidget.render(ui.column({ align = "start", onClick = "onClick" }, { content }))
end

local function finish()
  state.busy = false
  state.loaded = true
  render()
end

local function applyBlueZ(bluezState, errorMessage, settings)
  if bluezState == nil then
    state.busy = false
    state.loaded = true
    state.error = errorMessage or "unknown error"
    if state.error ~= lastLoggedError then
      noctalia.log("bluetooth status: " .. state.error)
      lastLoggedError = state.error
    end
    render()
    return
  end

  state.adapterPresent = bluezState.adapterPresent
  state.adapterPowered = bluezState.adapterPowered
  state.adapterName = bluezState.adapterName or ""
  state.devices = bluezState.devices or {}
  state.error = ""
  lastLoggedError = ""

  local needUPower = settings.includeUsbPeripherals or #state.devices > 0
  local missingBattery = false
  for _, device in ipairs(state.devices) do
    if device.battery == nil then
      missingBattery = true
    end
  end

  if needUPower and (missingBattery or settings.includeUsbPeripherals) then
    bluez.fetchUPower(function(upowerDevices, upowerError)
      if upowerDevices ~= nil then
        bluez.mergeUPower(state.devices, upowerDevices, settings.includeUsbPeripherals)
      elseif upowerError ~= nil then
        noctalia.log("bluetooth status: UPower: " .. upowerError)
      end
      finish()
    end)
  else
    finish()
  end
end

local function refresh()
  if state.busy then
    return
  end
  state.busy = true
  local settings = readSettings()
  bluez.fetchBlueZ(function(bluezState, errorMessage)
    applyBlueZ(bluezState, errorMessage, settings)
  end)
end

local function demoList()
  return {
    { name = "iPhone", glyph = "device-mobile", rank = 10, battery = 78 },
    { name = "Pixel Buds Pro", glyph = "device-airpods", rank = 25, battery = 42 },
    { name = "Watch", glyph = "device-watch", rank = 20, battery = 91 },
  }
end

function onClick()
  if demoDevices ~= nil then
    demoDevices = nil
  end
  refresh()
end

function onIpc(event, payload)
  if event == "refresh" then
    demoDevices = nil
    refresh()
  elseif event == "demo" then
    local value = tostring(payload or "")
    if value == "off" then
      demoDevices = nil
    elseif value == "on" then
      demoDevices = demoList()
    else
      demoDevices = demoDevices == nil and demoList() or nil
    end
    state.loaded = true
    render()
  elseif event == "status" then
    noctalia.log(string.format(
      "bluetooth status: adapter=%s powered=%s devices=%d",
      tostring(state.adapterPresent),
      tostring(state.adapterPowered),
      #state.devices
    ))
  end
end

function onConfigChanged()
  noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
  render()
  refresh()
end

function update()
  noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
  refresh()
end

noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
render()
refresh()
