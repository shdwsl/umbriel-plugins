--!nonstrict
-- Interactive panel for managing KWallet secrets (proxy password, OpenRouter Management Key)
-- and testing the mandatory proxy connection. Desktop widgets cannot take keyboard focus,
-- so text input lives in this panel.

local STATE_PANEL_STATUS = "llm_usage.panel_status"
local STATE_CMD = "llm_usage.cmd"

local TARGET_OPTIONS = { "Codex", "Synthetic", "Google AI Pro", "OpenRouter" }
local TARGET_IDS = { "codex", "synthetic", "google", "openrouter" }

local closeButton = true
local targetIndex = 0
local proxyPasswordDraft = ""
local openRouterKeyDraft = ""
local status = noctalia.state.get(STATE_PANEL_STATUS) or { busy = false, ok = true, message = "" }

local function proxySummary()
  local ptype = string.upper(tostring(noctalia.getConfig("proxy_type") or "http"))
  local host = tostring(noctalia.getConfig("proxy_host") or "")
  local port = tonumber(noctalia.getConfig("proxy_port")) or 0
  local user = tostring(noctalia.getConfig("proxy_username") or "")
  if host == "" or port < 1 or port > 65535 then
    return "Прокси не настроен (задайте хост и порт в настройках плагина)."
  end
  local base = ptype .. " " .. host .. ":" .. tostring(math.floor(port))
  if user ~= "" then
    return base .. " (логин: " .. user .. ")"
  end
  return base .. " (без авторизации)"
end

local function section(title, control)
  return ui.column({ gap = 6, align = "stretch" }, {
    ui.label({ text = title, fontWeight = "medium", fontSize = 12, color = "on_surface_variant" }),
    control,
  })
end

local function render()
  local header = {
    ui.label({
      text = "Прокси и ключи (KWallet)",
      fontSize = 16,
      fontWeight = "bold",
      color = "on_surface",
      flexGrow = 1,
    }),
  }
  if closeButton then
    table.insert(header, ui.button({ glyph = "close", variant = "ghost", onClick = "onClose" }))
  end

  local body = {
    ui.column({
      fill = "surface_container",
      radius = 8,
      padding = 10,
      gap = 4,
      align = "stretch",
    }, {
      ui.label({ text = "Текущий прокси", fontSize = 11, color = "on_surface_variant" }),
      ui.label({ text = proxySummary(), fontSize = 12, fontWeight = "medium", color = "on_surface" }),
    }),

    section("Проверка прокси (без прямого подключения)", ui.row({ gap = 8, align = "center" }, {
      ui.select({
        options = TARGET_OPTIONS,
        selectedIndex = targetIndex,
        onChange = "onTargetChanged",
      }),
      ui.button({
        text = "Проверить",
        variant = "primary",
        enabled = not status.busy,
        onClick = "onTestProxy",
      }),
    })),

    section("Пароль прокси → KWallet (папка KDE AI Usage)", ui.column({ gap = 6, align = "stretch" }, {
      ui.input({
        key = "proxy_password",
        placeholder = "Введите пароль прокси…",
        onChange = "onProxyPasswordChanged",
        onSubmit = "onSaveProxyPassword",
      }),
      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Сохранить пароль",
          variant = "secondary",
          enabled = not status.busy,
          onClick = "onSaveProxyPassword",
        }),
      }),
    })),

    section("OpenRouter Management Key → KWallet", ui.column({ gap = 6, align = "stretch" }, {
      ui.input({
        key = "openrouter_key",
        placeholder = "sk-or-v1-… (Management Key)",
        onChange = "onOpenRouterKeyChanged",
        onSubmit = "onSaveOpenRouterKey",
      }),
      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Удалить ключ",
          variant = "destructive",
          enabled = not status.busy,
          onClick = "onClearOpenRouterKey",
        }),
        ui.button({
          text = "Сохранить ключ",
          variant = "secondary",
          enabled = not status.busy,
          onClick = "onSaveOpenRouterKey",
        }),
      }),
    })),
  }

  if type(status.message) == "string" and status.message ~= "" then
    table.insert(body, ui.column({
      fill = status.ok and "surface_container" or "error_container",
      radius = 8,
      padding = 8,
      align = "stretch",
    }, {
      ui.label({
        text = status.message,
        fontSize = 12,
        color = status.ok and "primary" or "on_error_container",
      }),
    }))
  end

  table.insert(body, ui.row({ gap = 8, justify = "end" }, {
    ui.button({
      text = "Обновить лимиты сейчас",
      variant = "primary",
      enabled = not status.busy,
      onClick = "onRefreshNow",
    }),
  }))

  panel.render(ui.column({ flexGrow = 1, gap = 14, align = "stretch" }, {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, header),
    ui.scroll({ flexGrow = 1, gap = 14 }, body),
  }))
end

noctalia.state.watch(STATE_PANEL_STATUS, function(value)
  if type(value) == "table" then
    status = value
    render()
  end
end)

function onOpen(_context)
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  render()
end

function onClose()
  panel.close()
end

function onTargetChanged(value)
  local idx = tonumber(value)
  if idx ~= nil then
    targetIndex = math.max(0, math.min(#TARGET_IDS - 1, math.floor(idx)))
    render()
  end
end

function onProxyPasswordChanged(value)
  proxyPasswordDraft = tostring(value or "")
end

function onOpenRouterKeyChanged(value)
  openRouterKeyDraft = tostring(value or "")
end

function onTestProxy()
  local target = TARGET_IDS[targetIndex + 1] or "codex"
  noctalia.state.set(STATE_CMD, { action = "test_proxy", target = target, nonce = os.clock() })
end

function onSaveProxyPassword()
  noctalia.state.set(STATE_CMD, {
    action = "save_proxy_password",
    password = proxyPasswordDraft,
    nonce = os.clock(),
  })
end

function onSaveOpenRouterKey()
  noctalia.state.set(STATE_CMD, {
    action = "save_openrouter_key",
    apiKey = openRouterKeyDraft,
    nonce = os.clock(),
  })
end

function onClearOpenRouterKey()
  noctalia.state.set(STATE_CMD, { action = "clear_openrouter_key", nonce = os.clock() })
end

function onRefreshNow()
  noctalia.state.set(STATE_CMD, { action = "refresh", nonce = os.clock() })
end

render()
