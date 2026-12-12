--!nonstrict
-- Minimal, adaptive desktop widget showing remaining limits for all enabled
-- AI providers in one clean view:
--   - Subscription providers (Codex, Synthetic, Google AI Pro): label + % + progress bar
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

local compact = noctalia.getConfig("compact") == true
local showDetails = noctalia.getConfig("show_details") == true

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

local function shortReset(win)
  if win.hasReset == false then
    return ""
  end
  local ts = tonumber(win.resetAt) or 0
  if ts <= 0 then
    return ""
  end
  local diff = ts - os.time()
  if diff <= 0 then
    return "скоро"
  end
  if diff < 3600 then
    return string.format("%dм", math.max(1, math.floor(diff / 60)))
  elseif diff < 86400 then
    local h = math.floor(diff / 3600)
    local m = math.floor((diff % 3600) / 60)
    return m > 0 and string.format("%dч %dм", h, m) or string.format("%dч", h)
  else
    local d = math.floor(diff / 86400)
    local h = math.floor((diff % 86400) / 3600)
    return h > 0 and string.format("%dд %dч", d, h) or string.format("%dд", d)
  end
end

local function shortLabel(provId, rawLabel)
  local label = tostring(rawLabel or "")
  if provId == "codex" then
    label = label:gsub("^Codex%s*·%s*", "")
  elseif provId == "synthetic" then
    label = label:gsub("^Synthetic%s*·%s*", "")
  end
  return label
end

local function renderBarRow(provId, win, stale)
  local rem = tonumber(win.remaining) or 0
  local progress = math.max(0, math.min(1, rem / 100.0))
  local color = remainingColor(rem, stale)
  local fontSize = compact and 11 or 12

  local rightItems = {}
  if showDetails then
    local resetStr = shortReset(win)
    if resetStr ~= "" then
      table.insert(rightItems, ui.label({
        text = resetStr,
        fontSize = compact and 9 or 10,
        color = "on_surface_variant",
      }))
    end
  end
  table.insert(rightItems, ui.label({
    text = formatRemaining(win, stale),
    fontSize = fontSize,
    fontWeight = "bold",
    color = color,
  }))

  return ui.column({ gap = compact and 2 or 3, align = "stretch" }, {
    ui.row({ align = "center", justify = "space_between", gap = 6 }, {
      ui.label({
        text = shortLabel(provId, win.label),
        fontSize = fontSize,
        color = "on_surface",
        flexGrow = 1,
      }),
      ui.row({ gap = 6, align = "center" }, rightItems),
    }),
    ui.progress({
      progress = progress,
      fill = color,
      height = compact and 4 or 5,
      radius = 3,
    }),
  })
end

local function renderOpenRouterRow(prov)
  local stale = prov.stale == true
  local windows = type(prov.windows) == "table" and prov.windows or {}
  local win = windows[1]
  local fontSize = compact and 12 or 13

  if win then
    local valueText = formatRemaining(win, stale)
    return ui.row({ align = "center", justify = "space_between", gap = 8 }, {
      ui.label({
        text = "OpenRouter",
        fontSize = fontSize,
        fontWeight = "bold",
        color = "on_surface",
        flexGrow = 1,
      }),
      ui.label({
        text = valueText,
        fontSize = compact and 13 or 14,
        fontWeight = "bold",
        color = stale and "on_surface_variant" or "primary",
      }),
    })
  end

  return ui.row({ align = "center", justify = "space_between", gap = 8 }, {
    ui.label({
      text = "OpenRouter",
      fontSize = fontSize,
      fontWeight = "bold",
      color = "on_surface",
    }),
    ui.label({
      text = tostring(prov.error or "—"),
      fontSize = 10,
      color = "error",
    }),
  })
end

local function renderProvider(prov)
  local provId = tostring(prov.provider or "")
  if provId == "openrouter" then
    return renderOpenRouterRow(prov)
  end

  local stale = prov.stale == true
  local windows = type(prov.windows) == "table" and prov.windows or {}
  local headerChildren = {
    ui.label({
      text = tostring(prov.title or provId),
      fontSize = compact and 11 or 12,
      fontWeight = "bold",
      color = "on_surface_variant",
      flexGrow = 1,
    }),
  }
  if stale then
    table.insert(headerChildren, ui.label({
      text = "~",
      fontSize = 11,
      fontWeight = "bold",
      color = "error",
    }))
  end

  local body = {
    ui.row({ align = "center", justify = "space_between", gap = 6 }, headerChildren),
  }

  for _, win in ipairs(windows) do
    table.insert(body, renderBarRow(provId, win, stale))
  end

  if #windows == 0 then
    local errText = (type(prov.error) == "string" and prov.error ~= "")
      and prov.error
      or (type(prov.message) == "string" and prov.message ~= "" and prov.message or "Нет данных")
    table.insert(body, ui.label({
      text = errText,
      fontSize = 10,
      color = "error",
    }))
  end

  return ui.column({ gap = compact and 4 or 6, align = "stretch" }, body)
end

local function divider()
  return ui.box({ height = 1, fill = "outline_variant/0.35" })
end

local function render()
  local updatedAt = tonumber(snapshot.updatedAt) or 0
  local statusText = snapshot.busy
    and "…"
    or (updatedAt > 0 and os.date("%H:%M", updatedAt) or "")

  local rows = {
    ui.row({ align = "center", justify = "space_between", gap = 6 }, {
      ui.row({ gap = 6, align = "center", flexGrow = 1 }, {
        ui.label({
          text = "AI Лимиты",
          fontSize = compact and 13 or 14,
          fontWeight = "bold",
          color = "on_surface",
        }),
        statusText ~= "" and ui.label({
          text = statusText,
          fontSize = 10,
          color = "on_surface_variant",
        }) or ui.label({ text = "", fontSize = 10 }),
      }),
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
      fill = "error_container",
      radius = 6,
      padding = 6,
      align = "stretch",
    }, {
      ui.label({
        text = snapshot.proxyError,
        fontSize = 10,
        color = "on_error_container",
      }),
    }))
  end

  local providers = type(snapshot.providers) == "table" and snapshot.providers or {}
  if #providers == 0 and (snapshot.proxyError == nil or snapshot.proxyError == "") then
    table.insert(rows, ui.label({
      text = snapshot.busy and "Загрузка…" or "Настройте прокси (иконка ключа)",
      fontSize = 11,
      color = "on_surface_variant",
    }))
  else
    for i, prov in ipairs(providers) do
      if i > 1 then
        table.insert(rows, divider())
      end
      table.insert(rows, renderProvider(prov))
    end
  end

  -- No fixed width: flexGrow = 1 + align = "stretch" adapts to any widget size.
  desktopWidget.render(ui.column({
    flexGrow = 1,
    gap = compact and 6 or 8,
    align = "stretch",
  }, rows))
end

noctalia.state.watch(STATE_SNAPSHOT, function(value)
  if type(value) == "table" then
    snapshot = value
    render()
  end
end)

function onConfigChanged()
  compact = noctalia.getConfig("compact") == true
  showDetails = noctalia.getConfig("show_details") == true
  render()
end

function onRefresh()
  noctalia.state.set(STATE_CMD, { action = "refresh", nonce = os.clock() })
end

function onOpenSecrets()
  noctalia.togglePanel("shdwsl/llm-usage:secrets")
end

render()
