--!nonstrict
-- Interactive panel for configuring mandatory proxy settings, enabled providers,
-- KWallet secrets (proxy password, OpenRouter Management Key), and proxy testing.

local STATE_PANEL_STATUS = "llm_usage.panel_status"
local STATE_CODEX_AUTH = "llm_usage.codex_auth"
local STATE_CONFIG = "llm_usage.config"
local STATE_CMD = "llm_usage.cmd"

local PROXY_TYPE_OPTIONS = { "HTTP CONNECT", "SOCKS5 (DNS на прокси)" }
local PROXY_TYPE_VALUES = { "http", "socks5" }

local TARGET_OPTIONS = { "Codex", "Synthetic", "Google AI Pro", "OpenCode Go", "OpenRouter" }
local TARGET_IDS = { "codex", "synthetic", "google", "opencode_go", "openrouter" }

local INTERVAL_OPTIONS = { "1 мин", "3 мин", "5 мин", "10 мин", "15 мин", "30 мин", "60 мин" }
local INTERVAL_VALUES = { 1, 3, 5, 10, 15, 30, 60 }

local closeButton = true
local targetIndex = 0
local inputRevision = 0

local draft = {
  proxy_type = "http",
  proxy_host = "127.0.0.1",
  proxy_port = "0",
  proxy_username = "",
  refresh_minutes = 5,
  enable_codex = true,
  enable_synthetic = true,
  enable_google = true,
  enable_opencode_go = true,
  enable_openrouter = true,
}

local proxyPasswordDraft = ""
local openCodeGoKeyDraft = ""
local openRouterKeyDraft = ""
local status = noctalia.state.get(STATE_PANEL_STATUS) or { busy = false, ok = true, message = "" }
local codexAuth = noctalia.state.get(STATE_CODEX_AUTH) or { authorizing = false, userCode = "", url = "", message = "" }

local function syncDraftFromConfig(cfg)
  if type(cfg) ~= "table" then
    return
  end
  draft.proxy_type = (cfg.proxy_type == "socks5") and "socks5" or "http"
  draft.proxy_host = tostring(cfg.proxy_host or "")
  local port = tonumber(cfg.proxy_port) or 0
  draft.proxy_port = port > 0 and tostring(math.floor(port)) or ""
  draft.proxy_username = tostring(cfg.proxy_username or "")
  draft.refresh_minutes = tonumber(cfg.refresh_minutes) or 5
  draft.enable_codex = cfg.enable_codex ~= false
  draft.enable_synthetic = cfg.enable_synthetic ~= false
  draft.enable_google = cfg.enable_google ~= false
  draft.enable_opencode_go = cfg.enable_opencode_go ~= false
  draft.enable_openrouter = cfg.enable_openrouter ~= false
  inputRevision = inputRevision + 1
end

local function proxyTypeIndex()
  return draft.proxy_type == "socks5" and 1 or 0
end

local function intervalIndex()
  for i, val in ipairs(INTERVAL_VALUES) do
    if val == draft.refresh_minutes then
      return i - 1
    end
  end
  return 2 -- 5 мин
end

local function buildSettingsPayload()
  local portNum = tonumber(draft.proxy_port) or 0
  return {
    proxy_type = draft.proxy_type,
    proxy_host = noctalia.string.trim(draft.proxy_host),
    proxy_port = math.max(0, math.min(65535, math.floor(portNum))),
    proxy_username = draft.proxy_username,
    refresh_minutes = draft.refresh_minutes,
    enable_codex = draft.enable_codex,
    enable_synthetic = draft.enable_synthetic,
    enable_google = draft.enable_google,
    enable_opencode_go = draft.enable_opencode_go,
    enable_openrouter = draft.enable_openrouter,
  }
end

local function section(title, control)
  return ui.column({ gap = 6, align = "stretch" }, {
    ui.label({ text = title, fontWeight = "medium", fontSize = 12, color = "on_surface_variant" }),
    control,
  })
end

local function providerToggleRow(label, checked, onChange)
  return ui.row({ gap = 10, align = "center", justify = "space_between" }, {
    ui.label({ text = label, fontSize = 12, color = "on_surface", flexGrow = 1 }),
    ui.toggle({ checked = checked, onChange = onChange }),
  })
end

local function render()
  local header = {
    ui.label({
      text = "Настройки прокси и ключей",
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
    -- ── Mandatory Proxy Configuration ──
    ui.column({
      fill = "surface_container",
      border = "outline_variant",
      borderWidth = 1,
      radius = 10,
      padding = 10,
      gap = 10,
      align = "stretch",
    }, {
      ui.label({ text = "Обязательный прокси (без прямого подключения)", fontSize = 12, fontWeight = "bold", color = "on_surface" }),

      section("Тип прокси", ui.select({
        options = PROXY_TYPE_OPTIONS,
        selectedIndex = proxyTypeIndex(),
        onChange = "onProxyTypeChanged",
      })),

      ui.row({ gap = 8, align = "stretch" }, {
        ui.column({ gap = 4, flexGrow = 1, align = "stretch" }, {
          ui.label({ text = "Адрес (без http://)", fontSize = 11, color = "on_surface_variant" }),
          ui.input({
            key = "proxy_host_" .. tostring(inputRevision),
            value = draft.proxy_host,
            placeholder = "127.0.0.1",
            onChange = "onProxyHostChanged",
          }),
        }),
        ui.column({ gap = 4, width = 100, align = "stretch" }, {
          ui.label({ text = "Порт", fontSize = 11, color = "on_surface_variant" }),
          ui.input({
            key = "proxy_port_" .. tostring(inputRevision),
            value = draft.proxy_port,
            placeholder = "1080",
            onChange = "onProxyPortChanged",
          }),
        }),
      }),

      section("Логин прокси (необязательно)", ui.input({
        key = "proxy_user_" .. tostring(inputRevision),
        value = draft.proxy_username,
        placeholder = "Пусто, если без авторизации",
        onChange = "onProxyUserChanged",
      })),

      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Сохранить настройки",
          variant = "primary",
          enabled = not status.busy,
          onClick = "onSaveSettings",
        }),
      }),
    }),

    -- ── Proxy Test ──
    section("Проверка прокси", ui.row({ gap = 8, align = "center" }, {
      ui.select({
        options = TARGET_OPTIONS,
        selectedIndex = targetIndex,
        onChange = "onTargetChanged",
      }),
      ui.button({
        text = "Проверить",
        variant = "secondary",
        enabled = not status.busy,
        onClick = "onTestProxy",
      }),
    })),

    -- ── Proxy Password → KWallet ──
    section("Пароль прокси → KWallet (папка KDE AI Usage)", ui.row({ gap = 8, align = "center" }, {
      ui.input({
        key = "proxy_password",
        placeholder = "Введите пароль прокси…",
        flexGrow = 1,
        onChange = "onProxyPasswordChanged",
        onSubmit = "onSaveProxyPassword",
      }),
      ui.button({
        text = "Сохранить",
        variant = "secondary",
        enabled = not status.busy,
        onClick = "onSaveProxyPassword",
      }),
    })),

    -- ── Codex Device Login → KWallet ──
    ui.column({
      fill = "surface_container",
      border = "outline_variant",
      borderWidth = 1,
      radius = 10,
      padding = 10,
      gap = 8,
      align = "stretch",
    }, codexAuth.authorizing and {
      ui.label({ text = "Codex — Подтверждение входа", fontSize = 12, fontWeight = "bold", color = "on_surface" }),
      ui.label({
        text = tostring(codexAuth.userCode or ""),
        fontSize = 22,
        fontWeight = "bold",
        color = "primary",
        textAlign = "center",
      }),
      ui.label({
        text = "Откройте https://auth.openai.com/codex/device в браузере с прокси и введите код выше.",
        fontSize = 11,
        color = "on_surface_variant",
      }),
      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Скопировать код",
          variant = "secondary",
          onClick = "onCopyCodexCode",
        }),
        ui.button({
          text = "Отмена",
          variant = "destructive",
          onClick = "onCancelCodexLogin",
        }),
      }),
    } or {
      ui.label({ text = "Codex — Вход по коду устройства (KWallet)", fontSize = 12, fontWeight = "bold", color = "on_surface" }),
      ui.label({
        text = "Независимая OAuth-сессия через прокси с автообновлением токена.",
        fontSize = 11,
        color = "on_surface_variant",
      }),
      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Забыть вход",
          variant = "destructive",
          enabled = not status.busy,
          onClick = "onForgetCodexLogin",
        }),
        ui.button({
          text = "Войти по коду",
          variant = "primary",
          enabled = not status.busy,
          onClick = "onStartCodexLogin",
        }),
      }),
    }),

    -- ── OpenCode Go API Key → KWallet ──
    section("OpenCode Go API Key → KWallet", ui.column({ gap = 6, align = "stretch" }, {
      ui.input({
        key = "opencode_go_key",
        placeholder = "oc_sk_… (необязательно при входе в OpenCode/pi)",
        onChange = "onOpenCodeGoKeyChanged",
        onSubmit = "onSaveOpenCodeGoKey",
      }),
      ui.row({ gap = 8, justify = "end" }, {
        ui.button({
          text = "Удалить ключ",
          variant = "destructive",
          enabled = not status.busy,
          onClick = "onClearOpenCodeGoKey",
        }),
        ui.button({
          text = "Сохранить ключ",
          variant = "secondary",
          enabled = not status.busy,
          onClick = "onSaveOpenCodeGoKey",
        }),
      }),
    })),

    -- ── OpenRouter Management Key → KWallet ──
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

    -- ── Providers & Refresh Interval ──
    ui.column({
      fill = "surface_container",
      border = "outline_variant",
      borderWidth = 1,
      radius = 10,
      padding = 10,
      gap = 8,
      align = "stretch",
    }, {
      ui.label({ text = "Провайдеры в виджете", fontSize = 12, fontWeight = "bold", color = "on_surface" }),
      providerToggleRow("Codex (ChatGPT / pi)", draft.enable_codex, "onToggleCodex"),
      providerToggleRow("Synthetic (synthetic.new)", draft.enable_synthetic, "onToggleSynthetic"),
      providerToggleRow("Google AI Pro (agy)", draft.enable_google, "onToggleGoogle"),
      providerToggleRow("OpenCode Go", draft.enable_opencode_go, "onToggleOpenCodeGo"),
      providerToggleRow("OpenRouter", draft.enable_openrouter, "onToggleOpenRouter"),
      section("Интервал обновления", ui.select({
        options = INTERVAL_OPTIONS,
        selectedIndex = intervalIndex(),
        onChange = "onIntervalChanged",
      })),
    }),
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

  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, header),
    ui.scroll({ flexGrow = 1, gap = 12 }, body),
  }))
end

noctalia.state.watch(STATE_PANEL_STATUS, function(value)
  if type(value) == "table" then
    status = value
    render()
  end
end)

noctalia.state.watch(STATE_CODEX_AUTH, function(value)
  if type(value) == "table" then
    codexAuth = value
    render()
  end
end)

function onOpen(_context)
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  syncDraftFromConfig(noctalia.state.get(STATE_CONFIG))
  render()
end

function onClose()
  panel.close()
end

function onProxyTypeChanged(value)
  local idx = tonumber(value)
  if idx ~= nil then
    draft.proxy_type = PROXY_TYPE_VALUES[math.floor(idx) + 1] or "http"
    render()
  end
end

function onProxyHostChanged(value)
  draft.proxy_host = tostring(value or "")
end

function onProxyPortChanged(value)
  draft.proxy_port = tostring(value or "")
end

function onProxyUserChanged(value)
  draft.proxy_username = tostring(value or "")
end

function onToggleCodex(value)
  draft.enable_codex = value == true or value == "true"
  noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
  render()
end

function onToggleSynthetic(value)
  draft.enable_synthetic = value == true or value == "true"
  noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
  render()
end

function onToggleGoogle(value)
  draft.enable_google = value == true or value == "true"
  noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
  render()
end

function onToggleOpenCodeGo(value)
  draft.enable_opencode_go = value == true or value == "true"
  noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
  render()
end

function onToggleOpenRouter(value)
  draft.enable_openrouter = value == true or value == "true"
  noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
  render()
end

function onIntervalChanged(value)
  local idx = tonumber(value)
  if idx ~= nil then
    draft.refresh_minutes = INTERVAL_VALUES[math.floor(idx) + 1] or 5
    noctalia.state.set(STATE_CMD, { action = "save_settings", settings = buildSettingsPayload(), nonce = os.clock() })
    render()
  end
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

function onOpenCodeGoKeyChanged(value)
  openCodeGoKeyDraft = tostring(value or "")
end

function onOpenRouterKeyChanged(value)
  openRouterKeyDraft = tostring(value or "")
end

function onSaveSettings()
  noctalia.state.set(STATE_CMD, {
    action = "save_settings",
    settings = buildSettingsPayload(),
    nonce = os.clock(),
  })
end

function onTestProxy()
  local target = TARGET_IDS[targetIndex + 1] or "codex"
  noctalia.state.set(STATE_CMD, {
    action = "test_proxy",
    target = target,
    settings = buildSettingsPayload(),
    nonce = os.clock(),
  })
end

function onSaveProxyPassword()
  noctalia.state.set(STATE_CMD, {
    action = "save_proxy_password",
    password = proxyPasswordDraft,
    settings = buildSettingsPayload(),
    nonce = os.clock(),
  })
end

function onSaveOpenCodeGoKey()
  noctalia.state.set(STATE_CMD, {
    action = "save_opencode_go_key",
    apiKey = openCodeGoKeyDraft,
    nonce = os.clock(),
  })
end

function onClearOpenCodeGoKey()
  noctalia.state.set(STATE_CMD, { action = "clear_opencode_go_key", nonce = os.clock() })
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

function onStartCodexLogin()
  noctalia.state.set(STATE_CMD, {
    action = "codex_device_start",
    settings = buildSettingsPayload(),
    nonce = os.clock(),
  })
end

function onCancelCodexLogin()
  noctalia.state.set(STATE_CMD, { action = "codex_login_cancel", nonce = os.clock() })
end

function onForgetCodexLogin()
  noctalia.state.set(STATE_CMD, { action = "codex_forget_login", nonce = os.clock() })
end

function onCopyCodexCode()
  local code = tostring(codexAuth.userCode or "")
  if code ~= "" and type(noctalia.runAsync) == "function" then
    local quoted = "'" .. code:gsub("'", "'\\''") .. "'"
    noctalia.runAsync("printf '%s' " .. quoted .. " | wl-copy", function() end, 3000)
  end
end

function onRefreshNow()
  noctalia.state.set(STATE_CMD, { action = "refresh", nonce = os.clock() })
end

syncDraftFromConfig(noctalia.state.get(STATE_CONFIG))
render()
