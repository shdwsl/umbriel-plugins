--!nonstrict
-- Headless service for shdwsl/llm-usage.
-- Owns persisted settings (pluginDataDir()/settings.json), polling, and
-- secret/proxy actions via backend/usage_runner.py.
-- All network access goes strictly through the configured proxy; no direct fallback.

local STATE_SNAPSHOT = "llm_usage.snapshot"
local STATE_PANEL_STATUS = "llm_usage.panel_status"
local STATE_CODEX_AUTH = "llm_usage.codex_auth"
local STATE_CONFIG = "llm_usage.config"
local STATE_CMD = "llm_usage.cmd"

local busy = false
local actionBusy = false
local codexAuth = {
  authorizing = false,
  userCode = "",
  deviceAuthId = "",
  url = "",
  pollSeconds = 5,
  deadline = 0,
  polling = false,
  message = "",
}
local lastProviders = {}
local currentSnapshot = {
  busy = false,
  proxyError = "",
  proxyLabel = "",
  updatedAt = 0,
  providers = {},
}

local function pluginDir()
  if type(noctalia.pluginDir) == "function" then
    return noctalia.pluginDir()
  end
  return tostring(noctalia.pluginDir or "")
end

local function settingsPath()
  if type(noctalia.pluginDataDir) == "function" then
    local dir = noctalia.pluginDataDir()
    if type(dir) == "string" and dir ~= "" then
      return dir .. "/settings.json"
    end
  end
  return nil
end

local function shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function stringConfig(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "string" then
    return noctalia.string.trim(v)
  end
  return fallback
end

local function intConfig(key, fallback)
  local v = tonumber(noctalia.getConfig(key))
  if v == nil then
    return fallback
  end
  return math.floor(v)
end

local function boolConfig(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "boolean" then
    return v
  end
  return fallback
end

local function defaultSettings()
  return {
    proxy_type = stringConfig("proxy_type", "http"),
    proxy_host = stringConfig("proxy_host", "127.0.0.1"),
    proxy_port = intConfig("proxy_port", 0),
    proxy_username = stringConfig("proxy_username", ""),
    refresh_minutes = intConfig("refresh_minutes", 5),
    enable_codex = boolConfig("enable_codex", true),
    enable_synthetic = boolConfig("enable_synthetic", true),
    enable_google = boolConfig("enable_google", true),
    enable_opencode_go = boolConfig("enable_opencode_go", true),
    enable_openrouter = boolConfig("enable_openrouter", true),
  }
end

local function loadSettings()
  local cfg = defaultSettings()
  local path = settingsPath()
  if path and type(noctalia.readFile) == "function" then
    local raw = noctalia.readFile(path)
    if type(raw) == "string" and raw ~= "" then
      local ok, saved = pcall(noctalia.json.decode, raw)
      if ok and type(saved) == "table" then
        if saved.proxy_type == "http" or saved.proxy_type == "socks5" then
          cfg.proxy_type = saved.proxy_type
        end
        if type(saved.proxy_host) == "string" then
          cfg.proxy_host = noctalia.string.trim(saved.proxy_host)
        end
        if tonumber(saved.proxy_port) ~= nil then
          cfg.proxy_port = math.floor(tonumber(saved.proxy_port))
        end
        if type(saved.proxy_username) == "string" then
          cfg.proxy_username = saved.proxy_username
        end
        if tonumber(saved.refresh_minutes) ~= nil then
          cfg.refresh_minutes = math.max(1, math.min(120, math.floor(tonumber(saved.refresh_minutes))))
        end
        if type(saved.enable_codex) == "boolean" then
          cfg.enable_codex = saved.enable_codex
        end
        if type(saved.enable_synthetic) == "boolean" then
          cfg.enable_synthetic = saved.enable_synthetic
        end
        if type(saved.enable_google) == "boolean" then
          cfg.enable_google = saved.enable_google
        end
        if type(saved.enable_opencode_go) == "boolean" then
          cfg.enable_opencode_go = saved.enable_opencode_go
        end
        if type(saved.enable_openrouter) == "boolean" then
          cfg.enable_openrouter = saved.enable_openrouter
        end
      end
    end
  end
  return cfg
end

local settings = loadSettings()

local function saveSettings()
  local path = settingsPath()
  if not path or type(noctalia.writeFile) ~= "function" then
    return false
  end
  local encoded = noctalia.json.encode(settings)
  if type(encoded) ~= "string" then
    return false
  end
  noctalia.writeFile(path, encoded)
  return true
end

local function publishConfig()
  noctalia.state.set(STATE_CONFIG, settings)
end

local function enabledProviders()
  local list = {}
  if settings.enable_codex then
    table.insert(list, "codex")
  end
  if settings.enable_synthetic then
    table.insert(list, "synthetic")
  end
  if settings.enable_google then
    table.insert(list, "google")
  end
  if settings.enable_opencode_go then
    table.insert(list, "opencode_go")
  end
  if settings.enable_openrouter then
    table.insert(list, "openrouter")
  end
  return list
end

local function baseRequest(action, override)
  local src = type(override) == "table" and override or settings
  return {
    action = action,
    proxy_type = tostring(src.proxy_type or settings.proxy_type or "http"),
    proxy_host = tostring(src.proxy_host or settings.proxy_host or ""),
    proxy_port = tonumber(src.proxy_port) or settings.proxy_port or 0,
    proxy_username = tostring(src.proxy_username ~= nil and src.proxy_username or settings.proxy_username or ""),
    providers = enabledProviders(),
  }
end

local function proxyLabelFromConfig()
  local ptype = string.upper(tostring(settings.proxy_type or "http"))
  local host = tostring(settings.proxy_host or "")
  local port = tonumber(settings.proxy_port) or 0
  if host == "" or port < 1 or port > 65535 then
    return ""
  end
  return ptype .. " " .. host .. ":" .. tostring(math.floor(port))
end

local function publishSnapshot()
  noctalia.state.set(STATE_SNAPSHOT, currentSnapshot)
end

local function publishPanelStatus(isBusy, ok, message)
  noctalia.state.set(STATE_PANEL_STATUS, {
    busy = isBusy,
    ok = ok,
    message = message or "",
  })
end

local function publishCodexAuth()
  noctalia.state.set(STATE_CODEX_AUTH, {
    authorizing = codexAuth.authorizing,
    userCode = codexAuth.userCode,
    url = codexAuth.url,
    message = codexAuth.message,
  })
end

local function runRunner(payloadTable, timeoutSec, callback)
  local scriptPath = pluginDir() .. "/backend/usage_runner.py"
  local jsonPayload = noctalia.json.encode(payloadTable)
  local marker = "__LLM_USAGE_EXIT__"
  local cmd = "printf '%s' "
    .. shellQuote(jsonPayload)
    .. " | timeout --kill-after=5s "
    .. tostring(timeoutSec)
    .. "s python3 "
    .. shellQuote(scriptPath)
    .. " 2>/dev/null; code=$?; printf '\\n"
    .. marker
    .. "%s\\n' \"$code\""

  if type(noctalia.runStream) == "function" then
    local doc = ""
    local completed = false
    noctalia.runStream(cmd, function(line)
      if completed then
        return
      end
      line = tostring(line or "")
      local code = tonumber(line:match("^" .. marker .. "(%d+)%s*$"))
      if code then
        completed = true
        local cb = callback
        local out = doc
        doc = ""
        callback = nil
        local ok, parsed = pcall(noctalia.json.decode, out)
        if ok and type(parsed) == "table" then
          cb(parsed, code)
        else
          cb(nil, code)
        end
      elseif line:match("^%s*{") then
        doc = line
      end
    end)
  else
    noctalia.runAsync(cmd, function(res)
      local stdout = tostring(res and res.stdout or "")
      local line = stdout:match("(%b{})") or ""
      local ok, parsed = pcall(noctalia.json.decode, line)
      if ok and type(parsed) == "table" then
        callback(parsed, res and res.exitCode or 0)
      else
        callback(nil, res and res.exitCode or 1)
      end
    end, math.min(timeoutSec * 1000, 60000))
  end
end

local function mergeProviderResults(incomingProviders)
  local merged = {}
  local enabled = enabledProviders()
  local byId = {}
  for _, p in ipairs(incomingProviders or {}) do
    if type(p) == "table" and type(p.provider) == "string" then
      byId[p.provider] = p
    end
  end

  for _, id in ipairs(enabled) do
    local p = byId[id]
    if p and p.ok then
      p.stale = false
      lastProviders[id] = p
      table.insert(merged, p)
    elseif p then
      local cached = lastProviders[id]
      if cached and type(cached.windows) == "table" and #cached.windows > 0 then
        table.insert(merged, {
          provider = cached.provider,
          title = cached.title,
          plan = cached.plan,
          windows = cached.windows,
          ok = false,
          stale = true,
          error = p.error or "Ошибка обновления.",
          message = "",
          updatedAt = cached.updatedAt or 0,
        })
      else
        p.stale = false
        p.windows = p.windows or {}
        table.insert(merged, p)
      end
    end
  end

  return merged
end

local function applyInterval()
  if codexAuth.authorizing then
    noctalia.setUpdateInterval(math.max(5, codexAuth.pollSeconds) * 1000)
    return
  end
  local minutes = tonumber(settings.refresh_minutes) or 5
  if minutes < 1 then
    minutes = 1
  end
  noctalia.setUpdateInterval(math.floor(minutes) * 60 * 1000)
end

local function cancelCodexAuth(message)
  codexAuth.authorizing = false
  codexAuth.userCode = ""
  codexAuth.deviceAuthId = ""
  codexAuth.url = ""
  codexAuth.polling = false
  codexAuth.deadline = 0
  codexAuth.message = message or ""
  applyInterval()
  publishCodexAuth()
end

local function refreshAll()
  if busy then
    return
  end
  busy = true
  currentSnapshot.busy = true
  currentSnapshot.proxyLabel = proxyLabelFromConfig()
  publishSnapshot()

  local req = baseRequest("fetch_all")
  runRunner(req, 120, function(parsed, _code)
    busy = false
    if not parsed then
      currentSnapshot.busy = false
      currentSnapshot.proxyError = "Не удалось запустить backend проверки лимитов."
      publishSnapshot()
      return
    end

    if parsed.proxyError and parsed.proxyError ~= "" then
      local staleList = {}
      for _, id in ipairs(enabledProviders()) do
        local cached = lastProviders[id]
        if cached then
          table.insert(staleList, {
            provider = cached.provider,
            title = cached.title,
            plan = cached.plan,
            windows = cached.windows or {},
            ok = false,
            stale = true,
            error = "",
            message = "",
            updatedAt = cached.updatedAt or 0,
          })
        end
      end
      currentSnapshot = {
        busy = false,
        proxyError = parsed.proxyError,
        proxyLabel = proxyLabelFromConfig(),
        updatedAt = currentSnapshot.updatedAt,
        providers = staleList,
      }
      publishSnapshot()
      return
    end

    currentSnapshot = {
      busy = false,
      proxyError = "",
      proxyLabel = parsed.proxyLabel or proxyLabelFromConfig(),
      updatedAt = parsed.updatedAt or os.time(),
      providers = mergeProviderResults(parsed.providers),
    }
    publishSnapshot()
  end)
end

local function applyIncomingSettings(incoming)
  if type(incoming) ~= "table" then
    return
  end
  if incoming.proxy_type == "http" or incoming.proxy_type == "socks5" then
    settings.proxy_type = incoming.proxy_type
  end
  if type(incoming.proxy_host) == "string" then
    settings.proxy_host = noctalia.string.trim(incoming.proxy_host)
  end
  if tonumber(incoming.proxy_port) ~= nil then
    settings.proxy_port = math.max(0, math.min(65535, math.floor(tonumber(incoming.proxy_port))))
  end
  if type(incoming.proxy_username) == "string" then
    settings.proxy_username = incoming.proxy_username
  end
  if tonumber(incoming.refresh_minutes) ~= nil then
    settings.refresh_minutes = math.max(1, math.min(120, math.floor(tonumber(incoming.refresh_minutes))))
  end
  if type(incoming.enable_codex) == "boolean" then
    settings.enable_codex = incoming.enable_codex
  end
  if type(incoming.enable_synthetic) == "boolean" then
    settings.enable_synthetic = incoming.enable_synthetic
  end
  if type(incoming.enable_google) == "boolean" then
    settings.enable_google = incoming.enable_google
  end
  if type(incoming.enable_opencode_go) == "boolean" then
    settings.enable_opencode_go = incoming.enable_opencode_go
  end
  if type(incoming.enable_openrouter) == "boolean" then
    settings.enable_openrouter = incoming.enable_openrouter
  end
  saveSettings()
  applyInterval()
  publishConfig()
  currentSnapshot.proxyLabel = proxyLabelFromConfig()
  publishSnapshot()
end

local function pollCodexDevice()
  if not codexAuth.authorizing or codexAuth.polling then
    return
  end
  if codexAuth.deadline > 0 and os.time() >= codexAuth.deadline then
    cancelCodexAuth("")
    publishPanelStatus(false, false, "Время входа истекло. Запросите новый код.")
    return
  end
  codexAuth.polling = true
  local req = baseRequest("codex_device_poll")
  req.deviceAuthId = codexAuth.deviceAuthId
  req.userCode = codexAuth.userCode
  runRunner(req, 35, function(parsed, _code)
    codexAuth.polling = false
    if not codexAuth.authorizing then
      return
    end
    if not parsed then
      return
    end
    if parsed.ok == true and parsed.pending == true then
      return
    end
    if parsed.ok == true and parsed.pending == false then
      cancelCodexAuth("")
      publishPanelStatus(false, true, parsed.message or "Вход в Codex выполнен.")
      refreshAll()
      return
    end
    cancelCodexAuth("")
    publishPanelStatus(false, false, parsed.message or "Ошибка подтверждения входа Codex.")
  end)
end

local function handleAction(cmd)
  if type(cmd) ~= "table" or type(cmd.action) ~= "string" then
    return
  end
  if cmd.action == "refresh" then
    refreshAll()
    return
  end
  if cmd.action == "codex_login_cancel" then
    cancelCodexAuth("")
    publishPanelStatus(false, true, "Вход по коду отменён.")
    return
  end
  if cmd.action == "save_settings" then
    applyIncomingSettings(cmd.settings)
    publishPanelStatus(false, true, "Настройки прокси и провайдеров сохранены.")
    refreshAll()
    return
  end
  if actionBusy then
    return
  end
  actionBusy = true
  publishPanelStatus(true, true, "Выполняется…")

  if type(cmd.settings) == "table" then
    applyIncomingSettings(cmd.settings)
  end

  local req = baseRequest(cmd.action, cmd.settings)
  if cmd.action == "test_proxy" then
    req.target = cmd.target or "codex"
  elseif cmd.action == "save_proxy_password" then
    req.password = tostring(cmd.password or "")
  elseif cmd.action == "save_openrouter_key" or cmd.action == "save_opencode_go_key" then
    req.apiKey = tostring(cmd.apiKey or "")
  end

  runRunner(req, 40, function(parsed, _code)
    actionBusy = false
    if not parsed then
      publishPanelStatus(false, false, "Ошибка выполнения backend.")
      return
    end
    if cmd.action == "codex_device_start" then
      if parsed.ok == true and type(parsed.userCode) == "string" and parsed.userCode ~= "" then
        codexAuth.authorizing = true
        codexAuth.userCode = parsed.userCode
        codexAuth.deviceAuthId = tostring(parsed.deviceAuthId or "")
        codexAuth.url = tostring(parsed.url or "https://auth.openai.com/codex/device")
        codexAuth.pollSeconds = tonumber(parsed.pollSeconds) or 5
        codexAuth.deadline = os.time() + 15 * 60
        codexAuth.polling = false
        codexAuth.message = tostring(parsed.message or "")
        applyInterval()
        publishCodexAuth()
        publishPanelStatus(false, true, "Ожидание подтверждения кода в браузере…")
      else
        cancelCodexAuth("")
        publishPanelStatus(false, false, parsed.message or "Не удалось получить код устройства.")
      end
      return
    end
    publishPanelStatus(false, parsed.ok == true, parsed.message or "")
    if parsed.ok == true and (cmd.action == "save_proxy_password" or cmd.action == "save_openrouter_key" or cmd.action == "clear_openrouter_key" or cmd.action == "save_opencode_go_key" or cmd.action == "clear_opencode_go_key" or cmd.action == "codex_forget_login") then
      if cmd.action == "codex_forget_login" then
        cancelCodexAuth("")
        lastProviders["codex"] = nil
      elseif cmd.action == "clear_opencode_go_key" then
        lastProviders["opencode_go"] = nil
      elseif cmd.action == "clear_openrouter_key" then
        lastProviders["openrouter"] = nil
      end
      refreshAll()
    end
  end)
end

noctalia.state.watch(STATE_CMD, function(cmd)
  if type(cmd) == "table" then
    handleAction(cmd)
  end
end)

function onConfigChanged()
  settings = loadSettings()
  applyInterval()
  publishConfig()
  currentSnapshot.proxyLabel = proxyLabelFromConfig()
  publishSnapshot()
  refreshAll()
end

function update()
  if codexAuth.authorizing then
    pollCodexDevice()
  else
    refreshAll()
  end
end

function onIpc(event, _payload)
  if event == "refresh" then
    refreshAll()
  end
end

applyInterval()
publishConfig()
publishCodexAuth()
publishPanelStatus(false, true, "")
refreshAll()
