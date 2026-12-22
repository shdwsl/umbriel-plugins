--!nonstrict
-- Action Status desktop widget.
--
-- Shows currently running gitea and github Actions pipelines in one column.
-- Data comes from the gt and gh CLIs; if neither is installed the widget
-- explains that both are required, but it stays quiet when only one is missing.
--
-- Test hooks:
--   noctalia msg plugin shdwsl/action-status:status all refresh
--   noctalia msg plugin shdwsl/action-status:status all status

local state = {
  hasGt = false,
  hasGh = false,
  loaded = false,
  busy = false,
  generation = 0,
  pipelines = {},
  error = "",
}

local lastLoggedError = ""

local TERMINAL_STATUS = {
  completed = true,
  success = true,
  failure = true,
  cancelled = true,
  canceled = true,
  skipped = true,
  timed_out = true,
  neutral = true,
  stale = true,
  startup_failure = true,
}

local function trim(value)
  return noctalia.string.trim(tostring(value or ""))
end

local function lower(value)
  return string.lower(tostring(value or ""))
end

local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

local function firstLine(value)
  local text = trim(value)
  local line = text:match("^[^\n]+")
  return line or text
end

local function isActiveStatus(status)
  return status ~= "" and not TERMINAL_STATUS[status]
end

local function parseIsoTime(value)
  local text = tostring(value or "")
  local year, month, day, hour, minute, second = text:match(
    "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)"
  )
  if year == nil then
    return 0
  end
  local ok, result = pcall(os.time, {
    year = tonumber(year),
    month = tonumber(month),
    day = tonumber(day),
    hour = tonumber(hour),
    min = tonumber(minute),
    sec = tonumber(second),
    isdst = false,
  })
  if ok and type(result) == "number" then
    return result
  end
  return 0
end

local function readStringList(key)
  local value = noctalia.getConfig(key)
  local list = {}
  local seen = {}

  local function add(item)
    if type(item) ~= "string" then
      return
    end
    local text = trim(item)
    if text ~= "" and not seen[text] then
      seen[text] = true
      table.insert(list, text)
    end
  end

  if type(value) == "table" then
    for _, item in ipairs(value) do
      add(item)
    end
  elseif type(value) == "string" then
    for item in string.gmatch(value, "[^\n,]+") do
      add(item)
    end
  end

  return list
end

local function readSettings()
  return {
    refreshSeconds = clamp(tonumber(noctalia.getConfig("refresh_seconds")) or 15, 5, 300),
    showCompleted = noctalia.getConfig("show_completed") == true,
    maxPipelines = clamp(math.floor(tonumber(noctalia.getConfig("max_pipelines")) or 5), 1, 20),
    width = clamp(math.floor(tonumber(noctalia.getConfig("width")) or 300), 180, 520),
    fontSize = clamp(math.floor(tonumber(noctalia.getConfig("font_size")) or 12), 9, 20),
    githubRepos = readStringList("github_repos"),
    giteaRepos = readStringList("gitea_repos"),
  }
end

local function commandExists(name)
  if type(noctalia.commandExists) ~= "function" then
    return false
  end
  local ok, exists = pcall(noctalia.commandExists, name)
  return ok and exists == true
end

local function detectTools()
  state.hasGh = commandExists("gh")
  state.hasGt = commandExists("gt")
end

local function hasConfiguredTargets(settings)
  if state.hasGh and #settings.githubRepos > 0 then
    return true
  end
  if state.hasGt and #settings.giteaRepos > 0 then
    return true
  end
  return false
end

local function openUrl(url)
  if type(url) ~= "string" or url == "" then
    return
  end
  if string.sub(url, 1, 7) ~= "http://" and string.sub(url, 1, 8) ~= "https://" then
    return
  end
  noctalia.runAsync({ "xdg-open", url })
end

local function runJson(argv, timeoutMs, callback)
  local accepted = noctalia.runAsync(argv, function(result)
    if type(result) ~= "table" then
      callback(nil, "no result from " .. argv[1])
      return
    end
    if result.timedOut == true then
      callback(nil, argv[1] .. " timed out")
      return
    end
    if result.exitCode ~= 0 then
      local message = firstLine(result.stderr)
      if message == "" then
        message = argv[1] .. " exited with code " .. tostring(result.exitCode)
      end
      callback(nil, message)
      return
    end
    local raw = trim(result.stdout)
    if raw == "" then
      callback(nil, "empty response from " .. argv[1])
      return
    end
    local ok, decoded, decodeError = pcall(noctalia.json.decode, raw)
    if not ok then
      callback(nil, tostring(decoded))
      return
    end
    if type(decoded) ~= "table" then
      callback(nil, tostring(decodeError or "invalid JSON"))
      return
    end
    callback(decoded, nil)
  end, timeoutMs)

  if not accepted then
    callback(nil, "could not start " .. argv[1])
  end
end

local function normalizeGithubRun(raw, repo)
  local startedRaw = tostring(raw.startedAt or raw.createdAt or "")
  return {
    provider = "github",
    repo = repo,
    id = tostring(raw.databaseId or raw.id or ""),
    number = tonumber(raw.number) or 0,
    workflow = trim(raw.workflowName or raw.name),
    title = trim(raw.displayTitle),
    status = lower(raw.status),
    conclusion = lower(raw.conclusion),
    startedRaw = startedRaw,
    startedAt = parseIsoTime(startedRaw),
    url = trim(raw.url),
    step = "",
  }
end

local function normalizeGiteaRun(raw, repo)
  local startedRaw = tostring(raw.started_at or raw.created_at or "")
  return {
    provider = "gitea",
    repo = repo,
    id = tostring(raw.id or ""),
    number = tonumber(raw.run_number) or 0,
    workflow = trim(raw.workflow),
    title = trim(raw.title),
    status = lower(raw.status),
    conclusion = lower(raw.conclusion),
    startedRaw = startedRaw,
    startedAt = parseIsoTime(startedRaw),
    url = trim(raw.url),
    step = "",
  }
end

local function isRunActive(run)
  return isActiveStatus(run.status)
end

local function fetchRuns(provider, repo, generation, showCompleted, callback)
  local argv
  if provider == "github" then
    argv = {
      "gh", "run", "list",
      "-R", repo,
      "--limit", "100",
      "--json", "databaseId,number,status,conclusion,workflowName,displayTitle,createdAt,startedAt,url",
    }
  else
    argv = {
      "gt", "run", "list",
      "-R", repo,
      "--limit", "100",
      "--json", "id,run_number,status,conclusion,workflow,title,created_at,started_at,url",
    }
  end

  runJson(argv, 20000, function(decoded, errorMessage)
    if generation ~= state.generation then
      return
    end
    if decoded == nil then
      callback({}, errorMessage)
      return
    end

    local runs = {}
    local items = decoded
    if type(decoded) == "table" and decoded.runs ~= nil then
      items = decoded.runs
    end
    if type(items) == "table" then
      for _, raw in ipairs(items) do
        if type(raw) == "table" then
          local run
          if provider == "github" then
            run = normalizeGithubRun(raw, repo)
          else
            run = normalizeGiteaRun(raw, repo)
          end
          if isRunActive(run) or (showCompleted and run.status ~= "") then
            table.insert(runs, run)
          end
        end
      end
    end
    callback(runs, nil)
  end)
end

local function extractCurrentStep(jobs)
  if type(jobs) ~= "table" then
    return ""
  end

  local fallbackJob = ""
  for _, job in ipairs(jobs) do
    if type(job) == "table" then
      local jobStatus = lower(job.status)
      local steps = job.steps
      if type(steps) == "table" then
        for _, step in ipairs(steps) do
          if type(step) == "table" then
            local stepStatus = lower(step.status)
            if stepStatus == "in_progress" or stepStatus == "running" then
              return trim(step.name)
            end
          end
        end
      end
      if fallbackJob == "" and isActiveStatus(jobStatus) then
        fallbackJob = trim(job.name)
      end
    end
  end

  return fallbackJob
end

local function fetchCurrentStep(run, generation, callback)
  local argv
  if run.provider == "github" then
    argv = { "gh", "run", "view", run.id, "-R", run.repo, "--json", "jobs" }
  else
    argv = { "gt", "run", "view", run.id, "-R", run.repo, "--json", "jobs" }
  end

  runJson(argv, 20000, function(decoded, errorMessage)
    if generation ~= state.generation then
      return
    end
    if decoded == nil then
      callback("", errorMessage)
      return
    end
    local jobs = decoded.jobs
    if type(jobs) ~= "table" then
      jobs = decoded
    end
    callback(extractCurrentStep(jobs), nil)
  end)
end

local RESULT_STATUS = {
  success = { glyph = "circle-check", color = "primary", key = "status.success" },
  failure = { glyph = "circle-x", color = "error", key = "status.failure" },
  startup_failure = { glyph = "circle-x", color = "error", key = "status.failure" },
  timed_out = { glyph = "circle-x", color = "error", key = "status.failure" },
  cancelled = { glyph = "circle-minus", color = "on_surface_variant", key = "status.cancelled" },
  canceled = { glyph = "circle-minus", color = "on_surface_variant", key = "status.cancelled" },
  skipped = { glyph = "circle-minus", color = "on_surface_variant", key = "status.skipped" },
  neutral = { glyph = "circle-minus", color = "on_surface_variant", key = "status.skipped" },
  stale = { glyph = "circle-minus", color = "on_surface_variant", key = "status.cancelled" },
  action_required = { glyph = "clock", color = "secondary", key = "status.waiting" },
  completed = { glyph = "circle-check", color = "primary", key = "status.completed" },
}

local function stepText(run)
  if run.step ~= "" then
    return run.step
  end
  local status = lower(run.status)
  if status == "queued" or status == "waiting" or status == "pending"
      or status == "requested" or status == "blocked" then
    return noctalia.tr("queued")
  end
  if status == "in_progress" or status == "running" then
    return noctalia.tr("starting")
  end
  return noctalia.tr("running")
end

local function bottomInfo(run)
  if isRunActive(run) then
    return {
      glyph = nil,
      color = "on_surface_variant",
      text = stepText(run),
    }
  end

  local result = lower(run.conclusion)
  if result == "" then
    result = lower(run.status)
  end
  local info = RESULT_STATUS[result]
  if info == nil then
    local statusInfo = RESULT_STATUS[lower(run.status)]
    if statusInfo ~= nil and lower(run.status) ~= "completed" then
      info = statusInfo
    else
      info = RESULT_STATUS.completed
    end
  end
  return {
    glyph = info.glyph,
    color = info.color,
    text = noctalia.tr(info.key),
  }
end

local function renderMessage(glyph, text, detail, settings)
  local children = {
    ui.glyph({
      name = glyph,
      size = math.max(26, settings.fontSize + 16),
      color = "on_surface_variant",
    }),
    ui.label({
      text = text,
      fontSize = settings.fontSize,
      fontWeight = "bold",
      color = "on_surface",
      textAlign = "center",
      maxWidth = settings.width,
      maxLines = 2,
    }),
  }

  if detail ~= "" then
    table.insert(children, ui.label({
      text = detail,
      fontSize = math.max(9, settings.fontSize - 2),
      color = "on_surface_variant",
      textAlign = "center",
      maxWidth = settings.width,
      maxLines = 3,
    }))
  end

  return ui.column({
    width = settings.width,
    gap = 6,
    align = "center",
    paddingV = 4,
  }, children)
end

local function renderPipeline(run, settings)
  local fontSize = settings.fontSize
  local providerColor = run.provider == "github" and "primary" or "secondary"
  local topChildren = {
    ui.label({
      text = run.provider,
      fontSize = math.max(8, fontSize - 3),
      fontWeight = "bold",
      color = providerColor,
      maxLines = 1,
    }),
    ui.label({
      text = "#" .. tostring(run.number),
      fontSize = fontSize,
      fontWeight = "bold",
      color = "on_surface",
      maxLines = 1,
    }),
  }

  if run.workflow ~= "" then
    table.insert(topChildren, ui.label({
      text = run.workflow,
      fontSize = math.max(8, fontSize - 2),
      color = "on_surface_variant",
      maxLines = 1,
      flexGrow = 1,
    }))
  end

  local status = bottomInfo(run)
  local bottomChildren = {}
  if status.glyph ~= nil then
    table.insert(bottomChildren, ui.glyph({
      name = status.glyph,
      size = math.max(11, fontSize - 1),
      color = status.color,
    }))
  end
  table.insert(bottomChildren, ui.label({
    text = status.text,
    fontSize = math.max(9, fontSize - 1),
    color = status.color,
    maxLines = 1,
    flexGrow = 1,
    maxWidth = math.max(80, settings.width - 40),
  }))

  return ui.column({
    key = run.provider .. ":" .. run.repo .. ":" .. run.id,
    width = settings.width,
    gap = 3,
    paddingH = 8,
    paddingV = 6,
    fill = "surface_container/0.55",
    radius = 8,
    align = "stretch",
    onClick = function()
      openUrl(run.url)
    end,
  }, {
    ui.row({
      gap = 6,
      align = "center",
    }, topChildren),
    ui.row({
      gap = 4,
      align = "center",
    }, bottomChildren),
  })
end

local function render()
  local settings = readSettings()
  local content

  if not state.loaded then
    content = renderMessage("loader", noctalia.tr("loading"), "", settings)
  elseif not state.hasGh and not state.hasGt then
    content = renderMessage(
      "alert-circle",
      noctalia.tr("missing_tools"),
      noctalia.tr("missing_tools_hint"),
      settings
    )
  elseif not hasConfiguredTargets(settings) then
    content = renderMessage(
      "settings",
      noctalia.tr("no_repos"),
      noctalia.tr("no_repos_hint"),
      settings
    )
  elseif #state.pipelines == 0 then
    if state.error ~= "" then
      content = renderMessage(
        "alert-circle",
        noctalia.tr("read_error"),
        state.error,
        settings
      )
    else
      content = renderMessage("circle-check", noctalia.tr("no_running"), "", settings)
    end
  else
    local rows = {}
    for _, run in ipairs(state.pipelines) do
      table.insert(rows, renderPipeline(run, settings))
    end
    content = ui.column({
      width = settings.width,
      gap = 6,
      align = "stretch",
    }, rows)
  end

  desktopWidget.render(ui.column({ align = "start" }, { content }))
end

local function finishRefresh(pipelines, errors)
  state.busy = false
  state.loaded = true
  state.pipelines = pipelines

  if #errors > 0 and #pipelines == 0 then
    state.error = errors[1]
    if state.error ~= lastLoggedError then
      noctalia.log("action status: " .. state.error)
      lastLoggedError = state.error
    end
  else
    state.error = ""
    lastLoggedError = ""
  end

  render()
end

local function refresh()
  if state.busy then
    return
  end

  detectTools()
  local settings = readSettings()

  if not state.hasGh and not state.hasGt then
    state.generation = state.generation + 1
    state.busy = false
    state.loaded = true
    state.pipelines = {}
    state.error = ""
    render()
    return
  end

  local tasks = {}
  if state.hasGh then
    for _, repo in ipairs(settings.githubRepos) do
      table.insert(tasks, { provider = "github", repo = repo })
    end
  end
  if state.hasGt then
    for _, repo in ipairs(settings.giteaRepos) do
      table.insert(tasks, { provider = "gitea", repo = repo })
    end
  end

  if #tasks == 0 then
    state.generation = state.generation + 1
    state.busy = false
    state.loaded = true
    state.pipelines = {}
    state.error = ""
    render()
    return
  end

  state.busy = true
  state.generation = state.generation + 1
  local generation = state.generation
  local remaining = #tasks
  local collected = {}
  local errors = {}

  local function sortByStart(runs)
    table.sort(runs, function(a, b)
      if a.startedAt ~= b.startedAt then
        return a.startedAt > b.startedAt
      end
      if a.startedRaw ~= b.startedRaw then
        return a.startedRaw > b.startedRaw
      end
      if a.provider ~= b.provider then
        return a.provider < b.provider
      end
      return a.id < b.id
    end)
  end

  local function startStepLookups()
    if #collected == 0 then
      finishRefresh({}, errors)
      return
    end

    local pending = #collected
    local function stepDone()
      pending = pending - 1
      if pending == 0 then
        finishRefresh(collected, errors)
      end
    end

    for _, run in ipairs(collected) do
      if not isRunActive(run) then
        stepDone()
      else
        fetchCurrentStep(run, generation, function(step, errorMessage)
          if generation ~= state.generation then
            return
          end
          if errorMessage ~= nil and errorMessage ~= "" then
            noctalia.log("action status: " .. run.provider .. " run " .. run.id .. ": " .. errorMessage)
          end
          run.step = step or ""
          stepDone()
        end)
      end
    end
  end

  local function onListDone()
    remaining = remaining - 1
    if remaining > 0 or generation ~= state.generation then
      return
    end

    local activeRuns = {}
    local completedRuns = {}
    for _, run in ipairs(collected) do
      if isRunActive(run) then
        table.insert(activeRuns, run)
      elseif settings.showCompleted then
        table.insert(completedRuns, run)
      end
    end
    sortByStart(activeRuns)
    sortByStart(completedRuns)

    local selected = {}
    for i = 1, math.min(#activeRuns, settings.maxPipelines) do
      table.insert(selected, activeRuns[i])
    end
    local slots = settings.maxPipelines - #selected
    if slots > 0 then
      for i = 1, math.min(#completedRuns, slots) do
        table.insert(selected, completedRuns[i])
      end
    end
    sortByStart(selected)
    collected = selected

    startStepLookups()
  end

  for _, task in ipairs(tasks) do
    fetchRuns(task.provider, task.repo, generation, settings.showCompleted, function(runs, errorMessage)
      if generation ~= state.generation then
        return
      end
      if errorMessage ~= nil and errorMessage ~= "" then
        table.insert(errors, errorMessage)
      end
      for _, run in ipairs(runs) do
        table.insert(collected, run)
      end
      onListDone()
    end)
  end
end

function onIpc(event, payload)
  if event == "refresh" then
    state.generation = state.generation + 1
    state.busy = false
    refresh()
  elseif event == "status" then
    noctalia.log(string.format(
      "action status: gh=%s gt=%s pipelines=%d busy=%s error=%s",
      tostring(state.hasGh),
      tostring(state.hasGt),
      #state.pipelines,
      tostring(state.busy),
      state.error
    ))
  end
end

function onConfigChanged()
  state.generation = state.generation + 1
  state.busy = false
  noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
  detectTools()
  render()
  refresh()
end

function update()
  noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
  refresh()
end

noctalia.setUpdateInterval(readSettings().refreshSeconds * 1000)
detectTools()
render()
refresh()
