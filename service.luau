--!nonstrict
-- Headless service for shdwsl/llm-usage.
-- Owns all polling and secret/proxy actions via backend/usage_runner.py.
-- All network access goes strictly through the configured proxy; no direct fallback.

local STATE_SNAPSHOT = "llm_usage.snapshot"
local STATE_PANEL_STATUS = "llm_usage.panel_status"
local STATE_CMD = "llm_usage.cmd"

local busy = false
local actionBusy = false
local lastProviders = {} -- map[providerId] -> last known good provider table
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

local function enabledProviders()
  local list = {}
  if boolConfig("enable_codex", true) then
    table.insert(list, "codex")
  end
  if boolConfig("enable_synthetic", true) then
    table.insert(list, "synthetic")
  end
  if boolConfig("enable_google", true) then
    table.insert(list, "google")
  end
  if boolConfig("enable_openrouter", true) then
    table.insert(list, "openrouter")
  end
  return list
end

local function baseRequest(action)
  return {
    action = action,
    proxy_type = stringConfig("proxy_type", "http"),
    proxy_host = stringConfig("proxy_host", ""),
    proxy_port = intConfig("proxy_port", 0),
    proxy_username = stringConfig("proxy_username", ""),
    providers = enabledProviders(),
  }
end

local function proxyLabelFromConfig()
  local ptype = string.upper(stringConfig("proxy_type", "http"))
  local host = stringConfig("proxy_host", "")
  local port = intConfig("proxy_port", 0)
  if host == "" or port < 1 or port > 65535 then
    return ""
  end
  return ptype .. " " .. host .. ":" .. tostring(port)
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
      -- Preserve last known good providers as stale when proxy fails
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

local function handleAction(cmd)
  if type(cmd) ~= "table" or type(cmd.action) ~= "string" then
    return
  end
  if cmd.action == "refresh" then
    refreshAll()
    return
  end
  if actionBusy then
    return
  end
  actionBusy = true
  publishPanelStatus(true, true, "Выполняется…")

  local req = baseRequest(cmd.action)
  if cmd.action == "test_proxy" then
    req.target = cmd.target or "codex"
  elseif cmd.action == "save_proxy_password" then
    req.password = tostring(cmd.password or "")
  elseif cmd.action == "save_openrouter_key" then
    req.apiKey = tostring(cmd.apiKey or "")
  end

  runRunner(req, 40, function(parsed, _code)
    actionBusy = false
    if not parsed then
      publishPanelStatus(false, false, "Ошибка выполнения backend.")
      return
    end
    publishPanelStatus(false, parsed.ok == true, parsed.message or "")
    if parsed.ok == true and (cmd.action == "save_proxy_password" or cmd.action == "save_openrouter_key" or cmd.action == "clear_openrouter_key") then
      refreshAll()
    end
  end)
end

local function applyInterval()
  local minutes = intConfig("refresh_minutes", 5)
  if minutes < 1 then
    minutes = 1
  end
  noctalia.setUpdateInterval(minutes * 60 * 1000)
end

noctalia.state.watch(STATE_CMD, function(cmd)
  if type(cmd) == "table" then
    handleAction(cmd)
  end
end)

function onConfigChanged()
  applyInterval()
  currentSnapshot.proxyLabel = proxyLabelFromConfig()
  publishSnapshot()
  refreshAll()
end

function update()
  refreshAll()
end

function onIpc(event, _payload)
  if event == "refresh" then
    refreshAll()
  end
end

applyInterval()
publishPanelStatus(false, true, "")
refreshAll()
