--!nonstrict
-- Unified desktop widget showing remaining limits for all enabled AI providers
-- (Codex, Synthetic, Google AI Pro, OpenRouter) in a single widget.

local STATE_SNAPSHOT = "llm_usage.snapshot"
local STATE_CMD = "llm_usage.cmd"

local snapshot = noctalia.state.get(STATE_SNAPSHOT) or {
  busy = false,
  proxyError = "",
  proxyLabel = "",
  updatedAt = 0,
  providers = {},
}

local compact = noctalia.getConfig("compact") == true
local showDetails = noctalia.getConfig("show_details") ~= false

local function remainingColor(pct, stale)
  if stale then
    return "on_surface_variant"
  end
  if pct < 20 then
    return "error"
  elseif pct < 50 then
    return "secondary"
  end
  return "primary"
end

local function formatRemaining(win, stale)
  local prefix = stale and "~" or ""
  if type(win.displayValue) == "string" and win.displayValue ~= "" then
    return prefix .. win.displayValue
  end
  local rem = tonumber(win.remaining) or 0
  if rem > 0 and rem < 1 then
    return prefix .. "<1%"
  end
  return prefix .. tostring(math.floor(rem + 0.5)) .. "%"
end

local function formatReset(win)
  if win.hasReset == false then
    return ""
  end
  local ts = tonumber(win.resetAt) or 0
  local label = (type(win.resetLabel) == "string" and win.resetLabel ~= "") and win.resetLabel or "Сброс"
  if ts <= 0 then
    return "Время сброса неизвестно"
  end
  local now = os.time()
  local diff = ts - now
  if diff <= 0 then
    return label .. ": скоро"
  end
  local hours = math.floor(diff / 3600)
  local mins = math.floor((diff % 3600) / 60)
  if diff < 3600 then
    return string.format("%s через %d мин", label, math.max(1, mins))
  elseif diff < 86400 then
    return string.format("%s через %d ч %d м (%s)", label, hours, mins, os.date("%H:%M", ts))
  else
    local days = math.floor(diff / 86400)
    local remHours = math.floor((diff % 86400) / 3600)
    return string.format("%s через %d д %d ч (%s)", label, days, remHours, os.date("%d.%m %H:%M", ts))
  end
end

local function renderWindow(win, stale)
  local rem = tonumber(win.remaining) or 0
  local progress = math.max(0, math.min(1, rem / 100.0))
  local color = remainingColor(rem, stale)
  local labelSize = compact and 11 or 12
  local detailSize = compact and 10 or 11

  local items = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.label({
        text = tostring(win.label or ""),
        fontSize = labelSize,
        color = "on_surface",
        flexGrow = 1,
      }),
      ui.label({
        text = formatRemaining(win, stale),
        fontSize = labelSize,
        fontWeight = "bold",
        color = color,
      }),
    }),
    ui.progress({
      progress = progress,
      fill = color,
      height = compact and 4 or 6,
      radius = 3,
    }),
  }

  if showDetails then
    local parts = {}
    if type(win.detail) == "string" and win.detail ~= "" then
      table.insert(parts, win.detail)
    end
    local resetText = formatReset(win)
    if resetText ~= "" then
      table.insert(parts, resetText)
    end
    if #parts > 0 then
      table.insert(items, ui.label({
        text = table.concat(parts, " · "),
        fontSize = detailSize,
        color = "on_surface_variant",
      }))
    end
  end

  return ui.column({ gap = compact and 2 or 4, align = "stretch" }, items)
end

local function renderProviderCard(prov)
  local stale = prov.stale == true
  local titleSize = compact and 12 or 13
  local headerChildren = {
    ui.label({
      text = tostring(prov.title or prov.provider or ""),
      fontSize = titleSize,
      fontWeight = "bold",
      color = "on_surface",
      flexGrow = 1,
    }),
  }

  if type(prov.plan) == "string" and prov.plan ~= "" then
    table.insert(headerChildren, ui.label({
      text = prov.plan,
      fontSize = 10,
      color = "on_surface_variant",
    }))
  end

  if stale then
    table.insert(headerChildren, ui.label({
      text = "устарело",
      fontSize = 10,
      color = "error",
    }))
  end

  local body = {
    ui.row({ align = "center", justify = "space_between", gap = 6 }, headerChildren),
  }

  local windows = type(prov.windows) == "table" and prov.windows or {}
  for _, win in ipairs(windows) do
    table.insert(body, renderWindow(win, stale))
  end

  if type(prov.message) == "string" and prov.message ~= "" then
    table.insert(body, ui.label({
      text = prov.message,
      fontSize = 11,
      color = "on_surface_variant",
    }))
  end

  if type(prov.error) == "string" and prov.error ~= "" then
    table.insert(body, ui.label({
      text = prov.error,
      fontSize = 11,
      color = "error",
    }))
  end

  return ui.box({
    fill = "surface_container",
    border = "outline_variant",
    borderWidth = 1,
    radius = 10,
    padding = compact and 8 or 10,
  }, {
    ui.column({ gap = compact and 6 or 8, align = "stretch" }, body),
  })
end

local function render()
  local proxyText = (type(snapshot.proxyLabel) == "string" and snapshot.proxyLabel ~= "")
    and ("Прокси: " .. snapshot.proxyLabel)
    or "Прокси не настроен"

  local rows = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.column({ gap = 2, flexGrow = 1 }, {
        ui.label({
          text = "AI Лимиты",
          fontSize = compact and 14 or 16,
          fontWeight = "bold",
          color = "on_surface",
        }),
        ui.label({
          text = proxyText,
          fontSize = 10,
          color = snapshot.proxyError ~= "" and "error" or "on_surface_variant",
        }),
      }),
      ui.row({ gap = 4, align = "center" }, {
        ui.button({
          glyph = "key",
          variant = "ghost",
          controlSize = "sm",
          onClick = "onOpenSecrets",
        }),
        ui.button({
          glyph = "refresh",
          variant = "ghost",
          controlSize = "sm",
          enabled = not snapshot.busy,
          onClick = "onRefresh",
        }),
      }),
    }),
  }

  if type(snapshot.proxyError) == "string" and snapshot.proxyError ~= "" then
    table.insert(rows, ui.box({
      fill = "error_container",
      radius = 8,
      padding = 8,
    }, {
      ui.label({
        text = snapshot.proxyError,
        fontSize = 11,
        color = "on_error_container",
      }),
    }))
  end

  local providers = type(snapshot.providers) == "table" and snapshot.providers or {}
  if #providers == 0 and (snapshot.proxyError == nil or snapshot.proxyError == "") then
    table.insert(rows, ui.label({
      text = snapshot.busy and "Загрузка лимитов через прокси…" or "Нет включённых провайдеров.",
      fontSize = 12,
      color = "on_surface_variant",
    }))
  else
    for _, prov in ipairs(providers) do
      table.insert(rows, renderProviderCard(prov))
    end
  end

  local updatedAt = tonumber(snapshot.updatedAt) or 0
  local footerText = snapshot.busy
    and "Обновление через прокси…"
    or (updatedAt > 0 and ("Обновлено: " .. os.date("%H:%M:%S", updatedAt)) or "Ожидание данных")

  table.insert(rows, ui.label({
    text = footerText,
    fontSize = 10,
    color = "on_surface_variant",
  }))

  desktopWidget.render(ui.box({
    width = compact and 300 or 340,
    padding = compact and 10 or 12,
    radius = 14,
    fill = "surface",
    border = "outline_variant",
    borderWidth = 1,
  }, {
    ui.column({ gap = compact and 8 or 10, align = "stretch" }, rows),
  }))
end

noctalia.state.watch(STATE_SNAPSHOT, function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

function onConfigChanged()
  compact = noctalia.getConfig("compact") == true
  showDetails = noctalia.getConfig("show_details") ~= false
  render()
end

function onRefresh()
  noctalia.state.set(STATE_CMD, { action = "refresh", nonce = os.clock() })
end

function onOpenSecrets()
  noctalia.togglePanel("secrets")
end

render()
