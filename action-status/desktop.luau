--!nonstrict
-- Action Status desktop widget.
--
-- Shows currently running gitea and github Actions pipelines in one column.
-- Repositories are discovered automatically through gt/gh: all non-archived
-- repositories are watched, with no per-repository configuration.
-- Data comes from the gt and gh CLIs; if neither is installed the widget
-- explains that both are required, but it stays quiet when only one is missing.
--
-- Test hooks:
--   noctalia msg plugin shdwsl/action-status:status all refresh
--   noctalia msg plugin shdwsl/action-status:status all status

local REPO_LIST_TTL_MS = 60 * 1000
local RUN_CACHE_TTL_MS = 2 * 60 * 1000
local REPO_LIST_TIMEOUT_MS = 20000
local RUN_LIST_TIMEOUT_MS = 20000
local RUN_VIEW_TIMEOUT_MS = 20000
local REPO_FETCH_CONCURRENCY = 6
local DETAIL_FETCH_CONCURRENCY = 4
local LIST_LIMIT = 50

local state = {
  hasGt = false,
  hasGh = false,
  loaded = false,
  busy = false,
  generation = 0,
  pipelines = {},
  repoCount = 0,
  error = "",
}

local cache = {
  gh = { repos = {}, fetchedAt = 0, loaded = false },
  gt = { repos = {}, fetchedAt = 0, loaded = false },
  runs = {},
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

local function nowMs()
  if type(noctalia.nowMs) == "function" then
    local ok, value = pcall(noctalia.nowMs)
    if ok and type(value) == "number" then
      return value
    end
  end
  return os.time() * 1000
end

local function isActiveStatus(status)
  return status ~= "" and not TERMINAL_STATUS[status]
end

local function isIgnorableError(message)
  local text = lower(message)
  return string.find(text, "404", 1, true) ~= nil
    or string.find(text, "not found", 1, true) ~= nil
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

local function readSettings()
  return {
    refreshSeconds = clamp(tonumber(noctalia.getConfig("refresh_seconds")) or 15, 5, 300),
    showCompleted = noctalia.getConfig("show_completed") == true,
    maxPipelines = clamp(math.floor(tonumber(noctalia.getConfig("max_pipelines")) or 5), 1, 20),
    width = clamp(math.floor(tonumber(noctalia.getConfig("width")) or 300), 180, 520),
    fontSize = clamp(math.floor(tonumber(noctalia.getConfig("font_size")) or 12), 9, 20),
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

-- Runs asynchronous tasks with a bounded number in flight at once.
local function runPool(tasks, limit, worker, onDone)
  local total = #tasks
  if total == 0 then
    onDone()
    return
  end

  local nextIndex = 0
  local active = 0
  local completed = 0
  local pumping = false
  local needsPump = false
  local finished = false
  local pump

  local function finishAll()
    if not finished and completed == total then
      finished = true
      onDone()
    end
  end

  local function onTaskDone()
    active = active - 1
    completed = completed + 1
    if completed == total then
      finishAll()
      return
    end
    if pumping then
      needsPump = true
    else
      pump()
    end
  end

  pump = function()
    if pumping then
      needsPump = true
      return
    end
    pumping = true
    while active < limit and nextIndex < total and not finished do
      nextIndex = nextIndex + 1
      local task = tasks[nextIndex]
      active = active + 1
      local done = false
      worker(task, function()
        if done then
          return
        end
        done = true
        onTaskDone()
      end)
    end
    pumping = false
    if needsPump and not finished then
      needsPump = false
      pump()
    end
  end

  pump()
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

local function fetchRepos(provider, callback)
  local argv
  if provider == "github" then
    argv = {
      "gh", "repo", "list",
      "--limit", "1000",
      "--no-archived",
      "--json", "nameWithOwner,pushedAt",
    }
  else
    argv = {
      "gt", "repo", "list",
      "--limit", "1000",
      "--no-archived",
      "--json", "full_name,actions_enabled,updated_at",
    }
  end

  runJson(argv, REPO_LIST_TIMEOUT_MS, function(decoded, errorMessage)
    if decoded == nil then
      callback(nil, errorMessage)
      return
    end

    local repos = {}
    if type(decoded) == "table" then
      for _, raw in ipairs(decoded) do
        if type(raw) == "table" then
          if provider == "github" then
            local name = trim(raw.nameWithOwner)
            if name ~= "" then
              table.insert(repos, {
                repo = name,
                version = tostring(raw.pushedAt or ""),
              })
            end
          else
            local name = trim(raw.full_name)
            if name ~= "" and raw.actions_enabled ~= false then
              table.insert(repos, {
                repo = name,
                version = tostring(raw.updated_at or ""),
              })
            end
          end
        end
      end
    end
    callback(repos, nil)
  end)
end

local function fetchRuns(provider, repo, showCompleted, callback)
  local argv
  if provider == "github" then
    argv = {
      "gh", "run", "list",
      "-R", repo,
      "--limit", tostring(LIST_LIMIT),
      "--json", "databaseId,number,status,conclusion,workflowName,displayTitle,createdAt,startedAt,url",
    }
  else
    argv = {
      "gt", "run", "list",
      "-R", repo,
      "--limit", tostring(LIST_LIMIT),
      "--json", "id,run_number,status,conclusion,workflow,title,created_at,started_at,url",
    }
  end

  runJson(argv, RUN_LIST_TIMEOUT_MS, function(decoded, errorMessage)
    if decoded == nil then
      callback(nil, errorMessage)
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

local function fetchRunDetail(run, callback)
  local argv
  if run.provider == "github" then
    argv = {
      "gh", "run", "view", run.id,
      "-R", run.repo,
      "--json", "status,conclusion,jobs",
    }
  else
    argv = {
      "gt", "run", "view", run.id,
      "-R", run.repo,
      "--json", "status,conclusion,jobs",
    }
  end

  runJson(argv, RUN_VIEW_TIMEOUT_MS, function(decoded, errorMessage)
    if decoded == nil then
      callback(errorMessage)
      return
    end

    local status = lower(decoded.status)
    if status ~= "" then
      run.status = status
    end
    local conclusion = lower(decoded.conclusion)
    if conclusion ~= "" then
      run.conclusion = conclusion
    end

    if isRunActive(run) then
      local jobs = decoded.jobs
      if type(jobs) ~= "table" then
        jobs = decoded
      end
      run.step = extractCurrentStep(jobs)
    else
      run.step = ""
    end
    callback(nil)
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
  local providerGlyph = run.provider == "github" and "brand-github" or "brand-git"
  local topChildren = {
    ui.glyph({
      name = providerGlyph,
      size = math.max(12, fontSize + 1),
      color = providerColor,
    }),
    ui.label({
      text = "#" .. tostring(run.number),
      fontSize = fontSize,
      fontWeight = "bold",
      color = "on_surface",
      maxLines = 1,
    }),
    ui.label({
      text = run.repo,
      fontSize = math.max(9, fontSize - 1),
      color = "on_surface_variant",
      maxLines = 1,
      flexGrow = 1,
    }),
  }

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

  local rowChildren = {
    ui.row({
      gap = 6,
      align = "center",
    }, topChildren),
  }
  if run.workflow ~= "" then
    table.insert(rowChildren, ui.label({
      text = run.workflow,
      fontSize = math.max(8, fontSize - 2),
      color = "on_surface_variant",
      maxLines = 1,
      maxWidth = math.max(80, settings.width - 24),
    }))
  end
  table.insert(rowChildren, ui.row({
    gap = 4,
    align = "center",
  }, bottomChildren))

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
  }, rowChildren)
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
  elseif #state.pipelines == 0 and state.error ~= "" then
    content = renderMessage(
      "alert-circle",
      noctalia.tr("read_error"),
      state.error,
      settings
    )
  elseif state.repoCount == 0 then
    content = renderMessage(
      "folder-search",
      noctalia.tr("no_repos"),
      noctalia.tr("no_repos_hint"),
      settings
    )
  elseif #state.pipelines == 0 then
    content = renderMessage("circle-check", noctalia.tr("no_running"), "", settings)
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

local function selectPipelines(repoSpecs, settings)
  local activeRuns = {}
  local completedRuns = {}

  for _, spec in ipairs(repoSpecs) do
    local entry = cache.runs[spec.provider .. ":" .. spec.repo]
    if type(entry) == "table" and type(entry.runs) == "table" then
      for _, run in ipairs(entry.runs) do
        if isRunActive(run) then
          table.insert(activeRuns, run)
        elseif settings.showCompleted then
          table.insert(completedRuns, run)
        end
      end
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
  return selected
end

local function finishRefresh(pipelines, errors, targetCount)
  state.busy = false
  state.loaded = true
  state.pipelines = pipelines
  state.repoCount = targetCount or 0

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
    state.repoCount = 0
    state.error = ""
    render()
    return
  end

  state.busy = true
  state.generation = state.generation + 1
  local generation = state.generation
  local now = nowMs()
  local errors = {}

  local discoveryTasks = {}
  if state.hasGh and (not cache.gh.loaded or now - cache.gh.fetchedAt >= REPO_LIST_TTL_MS) then
    table.insert(discoveryTasks, "github")
  end
  if state.hasGt and (not cache.gt.loaded or now - cache.gt.fetchedAt >= REPO_LIST_TTL_MS) then
    table.insert(discoveryTasks, "gitea")
  end

  local function collectRepoSpecs()
    local specs = {}
    if state.hasGh then
      for _, repo in ipairs(cache.gh.repos) do
        table.insert(specs, {
          provider = "github",
          repo = repo.repo,
          version = repo.version,
        })
      end
    end
    if state.hasGt then
      for _, repo in ipairs(cache.gt.repos) do
        table.insert(specs, {
          provider = "gitea",
          repo = repo.repo,
          version = repo.version,
        })
      end
    end
    return specs
  end

  local function afterDiscovery()
    if generation ~= state.generation then
      return
    end

    local repoSpecs = collectRepoSpecs()
    local fetchTasks = {}
    for _, spec in ipairs(repoSpecs) do
      local key = spec.provider .. ":" .. spec.repo
      local entry = cache.runs[key]
      local changed = entry ~= nil and spec.version ~= "" and entry.version ~= spec.version
      local expired = entry == nil or (now - entry.fetchedAt >= RUN_CACHE_TTL_MS)
      if entry == nil or changed or expired then
        table.insert(fetchTasks, spec)
      end
    end

    local function afterRunLists()
      if generation ~= state.generation then
        return
      end

      local activeRuns = {}
      for _, spec in ipairs(repoSpecs) do
        local entry = cache.runs[spec.provider .. ":" .. spec.repo]
        if type(entry) == "table" and type(entry.runs) == "table" then
          for _, run in ipairs(entry.runs) do
            if isRunActive(run) then
              table.insert(activeRuns, run)
            end
          end
        end
      end

      runPool(activeRuns, DETAIL_FETCH_CONCURRENCY, function(run, done)
        fetchRunDetail(run, function(errorMessage)
          if generation ~= state.generation then
            done()
            return
          end
          if errorMessage ~= nil and errorMessage ~= "" then
            noctalia.log("action status: " .. run.provider .. " run " .. run.id .. ": " .. errorMessage)
          end
          done()
        end)
      end, function()
        if generation ~= state.generation then
          return
        end
        local selected = selectPipelines(repoSpecs, settings)
        finishRefresh(selected, errors, #repoSpecs)
      end)
    end

    runPool(fetchTasks, REPO_FETCH_CONCURRENCY, function(spec, done)
      local key = spec.provider .. ":" .. spec.repo
      fetchRuns(spec.provider, spec.repo, settings.showCompleted, function(runs, errorMessage)
        if generation ~= state.generation then
          done()
          return
        end

        local errorText = errorMessage
        if errorText ~= nil and errorText ~= "" then
          if isIgnorableError(errorText) then
            errorText = nil
          else
            table.insert(errors, errorText)
          end
        end

        local previous = cache.runs[key]
        cache.runs[key] = {
          fetchedAt = now,
          version = spec.version,
          runs = runs or (previous ~= nil and previous.runs) or {},
          error = errorText or "",
        }
        done()
      end)
    end, afterRunLists)
  end

  if #discoveryTasks == 0 then
    afterDiscovery()
    return
  end

  runPool(discoveryTasks, 2, function(provider, done)
    fetchRepos(provider, function(repos, errorMessage)
      if generation ~= state.generation then
        done()
        return
      end
      local slot = provider == "github" and cache.gh or cache.gt
      if repos ~= nil then
        slot.repos = repos
        slot.fetchedAt = now
        slot.loaded = true
      elseif errorMessage ~= nil and errorMessage ~= "" and not slot.loaded then
        table.insert(errors, errorMessage)
      end
      done()
    end)
  end, afterDiscovery)
end

function onIpc(event, payload)
  if event == "refresh" then
    state.generation = state.generation + 1
    state.busy = false
    cache.runs = {}
    cache.gh.fetchedAt = 0
    cache.gt.fetchedAt = 0
    refresh()
  elseif event == "status" then
    noctalia.log(string.format(
      "action status: gh=%s gt=%s pipelines=%d repos=%d busy=%s error=%s",
      tostring(state.hasGh),
      tostring(state.hasGt),
      #state.pipelines,
      state.repoCount,
      tostring(state.busy),
      state.error
    ))
  end
end

function onConfigChanged()
  state.generation = state.generation + 1
  state.busy = false
  cache.runs = {}
  cache.gh.fetchedAt = 0
  cache.gt.fetchedAt = 0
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
