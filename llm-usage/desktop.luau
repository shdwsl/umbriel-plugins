--!nonstrict
-- Minimal, crisp desktop widget showing remaining limits for all enabled
-- AI providers in one clean view:
--   - Subscription providers (Codex, Synthetic, Google AI Pro, OpenCode Go): label + % + progress bar
--   - OpenRouter: just the dollar balance

local STATE_SNAPSHOT = "llm_usage.snapshot"
local STATE_CMD = "llm_usage.cmd"

local snapshot = noctalia.state.get(STATE_SNAPSHOT) or {
  busy = false,
  proxyError = "",
  proxyLabel = "",
  updatedAt = 0,
  providers = {},
}

local function clamp(val, lo, hi)
  return math.max(lo, math.min(hi, val))
end

local function readViewSettings()
  local w = clamp(math.floor(tonumber(noctalia.getConfig("widget_width")) or 260), 180, 520)
  local fs = clamp(math.floor(tonumber(noctalia.getConfig("font_size")) or 13), 10, 18)
  local compact = noctalia.getConfig("compact") == true
  local showDetails = noctalia.getConfig("show_details") == true
  return {
    width = w,
    fontSize = compact and math.max(10, fs - 1) or fs,
    compact = compact,
    showDetails = showDetails,
  }
end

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

local function resetText(win, cfg)
  local ts = tonumber(win.resetAt) or 0
  if win.hasReset == false or ts <= 0 then
    return nil
  end

  local diff = ts - os.time()
  if diff <= 0 then
    return "Ожидаем обновления данных"
  end

  local minutes = math.ceil(diff / 60)
  local duration
  if diff < 60 then
    duration = "менее минуты"
  elseif minutes < 60 then
    duration = string.format("%d мин", minutes)
  elseif minutes < 1440 then
    duration = string.format("%d ч", math.floor(minutes / 60))
    if minutes % 60 > 0 then
      duration = duration .. string.format(" %d мин", minutes % 60)
    end
  else
    duration = string.format("%d д %d ч", math.floor(minutes / 1440), math.floor(minutes / 60) % 24)
  end

  local label = win.resetIsFull == false and "Пополнение" or "Сброс"
  local text = label .. (diff < 60 and " — осталось " or " через ") .. duration
  if cfg.showDetails then
    text = text .. " · " .. os.date("%d.%m %H:%M", ts)
  end
  return text
end

local function shortLabel(provId, rawLabel)
  local label = tostring(rawLabel or "")
  if provId == "codex" then
    label = label:gsub("^Codex%s*·%s*", "")
  elseif provId == "synthetic" then
    label = label:gsub("^Synthetic%s*·%s*", "")
  elseif provId == "opencode_go" then
    label = label:gsub("^OpenCode Go%s*·%s*", "")
  end
  return label
end

local function renderBarRow(provId, win, stale, cfg)
  local rem = tonumber(win.remaining) or 0
  local progress = clamp(rem / 100.0, 0, 1)
  local color = remainingColor(rem, stale)
  local fs = cfg.fontSize

  local items = {
    ui.row({ width = cfg.width, align = "center", justify = "space_between", gap = 6 }, {
      ui.label({
        text = shortLabel(provId, win.label),
        fontSize = fs,
        color = "on_surface",
        maxWidth = cfg.width - 70,
        maxLines = 1,
        flexGrow = 1,
      }),
      ui.label({
        text = formatRemaining(win, stale),
        fontSize = fs,
        fontWeight = "bold",
        color = color,
        maxLines = 1,
      }),
    }),
    ui.progress({
      width = cfg.width,
      progress = progress,
      fill = color,
      track = "surface_container_highest",
      height = cfg.compact and 5 or 6,
      radius = 3,
    }),
  }
  local reset = resetText(win, cfg)
  if reset then
    table.insert(items, ui.label({
      text = reset,
      fontSize = math.max(10, fs - 2),
      color = "on_surface_variant",
      maxWidth = cfg.width,
      maxLines = cfg.showDetails and 3 or 2,
    }))
  end
  return ui.column({ width = cfg.width, gap = cfg.compact and 3 or 4, align = "stretch" }, items)
end

local function renderOpenRouterRow(prov, cfg)
  local stale = prov.stale == true
  local windows = type(prov.windows) == "table" and prov.windows or {}
  local win = windows[1]
  local fs = cfg.fontSize

  if win then
    return ui.row({ width = cfg.width, align = "center", justify = "space_between", gap = 8 }, {
      ui.label({
        text = "OpenRouter",
        fontSize = fs,
        fontWeight = "bold",
        color = "on_surface",
        maxLines = 1,
        flexGrow = 1,
      }),
      ui.label({
        text = formatRemaining(win, stale),
        fontSize = fs + 2,
        fontWeight = "bold",
        color = stale and "on_surface_variant" or "primary",
        maxLines = 1,
      }),
    })
  end

  return ui.row({ width = cfg.width, align = "center", justify = "space_between", gap = 8 }, {
    ui.label({
      text = "OpenRouter",
      fontSize = fs,
      fontWeight = "bold",
      color = "on_surface",
      maxLines = 1,
    }),
    ui.label({
      text = tostring(prov.error or "—"),
      fontSize = math.max(10, fs - 2),
      color = "error",
      maxWidth = cfg.width - 100,
      maxLines = 1,
    }),
  })
end

local function renderProvider(prov, cfg)
  local provId = tostring(prov.provider or "")
  if provId == "openrouter" then
    return renderOpenRouterRow(prov, cfg)
  end

  local stale = prov.stale == true
  local windows = type(prov.windows) == "table" and prov.windows or {}
  local fs = cfg.fontSize

  local headerChildren = {
    ui.label({
      text = tostring(prov.title or provId),
      fontSize = math.max(10, fs - 1),
      fontWeight = "bold",
      color = "on_surface_variant",
      maxLines = 1,
      flexGrow = 1,
    }),
  }
  if stale then
    table.insert(headerChildren, ui.label({
      text = "~",
      fontSize = fs,
      fontWeight = "bold",
      color = "error",
    }))
  end

  local body = {
    ui.row({ width = cfg.width, align = "center", justify = "space_between", gap = 6 }, headerChildren),
  }

  for _, win in ipairs(windows) do
    table.insert(body, renderBarRow(provId, win, stale, cfg))
  end

  if #windows == 0 then
    local errText = (type(prov.error) == "string" and prov.error ~= "")
      and prov.error
      or (type(prov.message) == "string" and prov.message ~= "" and prov.message or "Нет данных")
    table.insert(body, ui.label({
      text = errText,
      fontSize = math.max(10, fs - 2),
      color = "error",
      maxWidth = cfg.width,
      maxLines = 2,
    }))
  end

  return ui.column({ width = cfg.width, gap = cfg.compact and 5 or 7, align = "stretch" }, body)
end

local function divider(width)
  return ui.box({ width = width, height = 1, fill = "outline_variant/0.35" })
end

local function render()
  local cfg = readViewSettings()
  local fs = cfg.fontSize
  local updatedAt = tonumber(snapshot.updatedAt) or 0
  local statusText = snapshot.busy
    and "…"
    or (updatedAt > 0 and os.date("%H:%M", updatedAt) or "")

  local titleGroup = {
    ui.label({
      text = "AI Лимиты",
      fontSize = fs + 1,
      fontWeight = "bold",
      color = "on_surface",
      maxLines = 1,
    }),
  }
  if statusText ~= "" then
    table.insert(titleGroup, ui.label({
      text = statusText,
      fontSize = math.max(10, fs - 2),
      color = "on_surface_variant",
      maxLines = 1,
    }))
  end

  local rows = {
    ui.row({ width = cfg.width, align = "center", justify = "space_between", gap = 6 }, {
      ui.row({ gap = 6, align = "center", flexGrow = 1 }, titleGroup),
      ui.row({ gap = 2, align = "center" }, {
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
    table.insert(rows, ui.column({
      width = cfg.width,
      fill = "error_container",
      radius = 6,
      padding = 6,
      align = "stretch",
    }, {
      ui.label({
        text = snapshot.proxyError,
        fontSize = math.max(10, fs - 2),
        color = "on_error_container",
        maxWidth = cfg.width - 12,
        maxLines = 2,
      }),
    }))
  end

  local providers = type(snapshot.providers) == "table" and snapshot.providers or {}
  if #providers == 0 and (snapshot.proxyError == nil or snapshot.proxyError == "") then
    table.insert(rows, ui.label({
      text = snapshot.busy and "Загрузка…" or "Настройте прокси (иконка ключа)",
      fontSize = fs - 1,
      color = "on_surface_variant",
      maxWidth = cfg.width,
      maxLines = 2,
    }))
  else
    for i, prov in ipairs(providers) do
      if i > 1 then
        table.insert(rows, divider(cfg.width))
      end
      table.insert(rows, renderProvider(prov, cfg))
    end
  end

  desktopWidget.render(ui.column({
    width = cfg.width,
    gap = cfg.compact and 7 or 9,
    align = "stretch",
  }, rows))
end

noctalia.state.watch(STATE_SNAPSHOT, function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

-- Keep countdowns current without polling providers more often.
function update()
  render()
end

noctalia.setUpdateInterval(60000)

function onConfigChanged()
  render()
end

function onRefresh()
  noctalia.state.set(STATE_CMD, { action = "refresh", nonce = os.clock() })
end

function onOpenSecrets()
  noctalia.togglePanel("shdwsl/llm-usage:secrets")
end

render()
