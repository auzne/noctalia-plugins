--!nonstrict
-- Video Wallpaper picker panel.
-- Browse videos across all configured directories, choose a target output,
-- switch between sequence and shuffle modes, configure the slideshow interval
-- in seconds, skip/go back, open plugin settings directly, and toggle between
-- paginated and full-list views.

local videosLib = require("./lib/videos.luau")

local PANEL_WIDTH = 920
local PANEL_PADDING = 28
local COLUMNS = 4
local COLUMN_GAP = 12
local PAGE_SIZE = 24
local THUMB_MAX_CONCURRENT = 4
local TILE_RADIUS = 12
local THUMB_DIR = videosLib.THUMB_DIR
local STATE_DIR = videosLib.STATE_DIR
local PANEL_STATE_FILE = STATE_DIR .. "/panel.json"

local closeButton = true
local panelOpen = false
local ffmpegAvailable = nil

local videos = {}          -- { { path=, name=, dir=, ext= }, ... }
local duplicateNames = {}  -- filename -> true when the same name appears in multiple dirs
local page = 1
local showAllVideos = false
local outputsList = {}
local selectedConnectorName = "" -- empty = all outputs
local available = true
local errorMessage = ""
local cmdNonce = 0

local slideshowSeconds = 0
local slideshowMode = "sequence" -- "sequence" | "shuffle"
local intervalDraft = "0"
local intervalInputRev = 1

local thumbPaths = {}   -- path -> cached downscaled jpg path
local thumbPending = {} -- path -> true while generating
local thumbQueued = {}  -- path -> true while waiting in thumbQueue
local thumbQueue = {}
local thumbActive = 0
local thumbJobNonce = 0

local render

local function tr(key)
  return noctalia.tr(key)
end

-- ── Panel UI State Persistence ─────────────────────────────────────────────

local function loadPanelPrefs()
  local content = noctalia.readFile(PANEL_STATE_FILE)
  if type(content) == "string" and content ~= "" then
    local decoded = noctalia.json.decode(content)
    if type(decoded) == "table" and type(decoded.showAllVideos) == "boolean" then
      showAllVideos = decoded.showAllVideos
    end
  end
end

local function savePanelPrefs()
  noctalia.mkdirAll(STATE_DIR)
  noctalia.writeFile(PANEL_STATE_FILE, noctalia.json.encode({
    showAllVideos = showAllVideos,
  }) or "")
end

-- ── Shared State Helpers ───────────────────────────────────────────────────

local function refreshAvailability()
  available = noctalia.state.get("available") ~= false
end

local function assignmentFor(connector)
  local assignments = noctalia.state.get("assignments")
  if type(assignments) == "table" then
    return assignments[connector]
  end
  return nil
end

local function hasActiveVideo()
  local assignments = noctalia.state.get("assignments")
  if type(assignments) ~= "table" then return false end

  if selectedConnectorName == "" then
    for _, v in pairs(assignments) do
      if v ~= nil then return true end
    end
    return false
  end
  return assignments[selectedConnectorName] ~= nil or assignments["*"] ~= nil
end

local function isPausedForSelection()
  local paused = noctalia.state.get("paused")
  if type(paused) ~= "table" then return false end

  if selectedConnectorName == "" then
    for _, v in pairs(paused) do
      if v == true then return true end
    end
    return false
  end
  return paused[selectedConnectorName] == true or paused["*"] == true
end

local function isWildcardOnly()
  if selectedConnectorName == "" then return false end
  return assignmentFor(selectedConnectorName) == nil and assignmentFor("*") ~= nil
end

local function sendCommand(action, extra)
  cmdNonce += 1
  local payload = { action = action, nonce = cmdNonce }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      payload[k] = v
    end
  end
  noctalia.state.set("command", payload)
end

local function applyVideo(path)
  local target = selectedConnectorName == "" and "*" or selectedConnectorName
  sendCommand("set", { connector = target, path = path })
  render()
end

local function stopSelected()
  if selectedConnectorName == "" then
    sendCommand("clear-all")
  else
    sendCommand("clear", { connector = selectedConnectorName })
  end
  render()
end

local function toggleSelected()
  local action = isPausedForSelection() and "thaw" or "freeze"
  sendCommand(action, { connector = selectedConnectorName })
  render()
end

local function stepSelected(action)
  sendCommand(action, { connector = selectedConnectorName })
  render()
end

-- ── Interval & Playback Mode ───────────────────────────────────────────────

local function parseSeconds(text)
  local trimmed = noctalia.string.trim(tostring(text or ""))
  if trimmed == "" then return 0 end
  if not trimmed:match("^%d+$") then return nil end
  local n = tonumber(trimmed)
  if n == nil or n < 0 then return nil end
  return math.floor(n)
end

local function commitInterval(text)
  local parsed = parseSeconds(text)
  if parsed == nil then return false end
  slideshowSeconds = parsed
  intervalDraft = tostring(parsed)
  sendCommand("set-interval", { interval = parsed })
  return true
end

local function flushPendingInterval()
  local parsed = parseSeconds(intervalDraft)
  if parsed ~= nil and parsed ~= slideshowSeconds then
    commitInterval(intervalDraft)
  end
end

local function setMode(mode)
  slideshowMode = mode
  sendCommand("set-mode", { mode = mode })
  render()
end

-- ── Thumbnails (pre-scaled 428x240 JPEG cache across sessions) ─────────────

local function hasFfmpeg()
  if ffmpegAvailable == nil then
    ffmpegAvailable = noctalia.commandExists("ffmpeg")
  end
  return ffmpegAvailable == true
end

local function visibleIndexRange()
  if #videos == 0 then return 1, 0 end
  local first = showAllVideos and 1 or ((page - 1) * PAGE_SIZE + 1)
  local last = showAllVideos and #videos or math.min(first + PAGE_SIZE - 1, #videos)
  return first, last
end

local function isVideoCurrentlyVisible(path)
  if showAllVideos then return true end
  local first, last = visibleIndexRange()
  for i = first, last do
    if videos[i] and videos[i].path == path then
      return true
    end
  end
  return false
end

local function pumpThumbQueue()
  while thumbActive < THUMB_MAX_CONCURRENT and #thumbQueue > 0 do
    local path = table.remove(thumbQueue, 1)
    thumbQueued[path] = nil
    if thumbPaths[path] == nil and not thumbPending[path] then
      local dest = videosLib.thumbPath(path)
      if noctalia.fileExists(dest) then
        thumbPaths[path] = dest
        if panelOpen and isVideoCurrentlyVisible(path) then
          render()
        end
      else
        thumbPending[path] = true
        thumbActive += 1
        thumbJobNonce += 1
        local cmd = videosLib.thumbCommand(path, dest, hasFfmpeg(), "p" .. tostring(thumbJobNonce), false)
        noctalia.runAsync(cmd, function(result)
          thumbActive -= 1
          thumbPending[path] = nil
          if result and noctalia.fileExists(dest) then
            thumbPaths[path] = dest
            if panelOpen and isVideoCurrentlyVisible(path) then
              render()
            end
          end
          pumpThumbQueue()
        end, 20000)
      end
    end
  end
end

local function refreshThumbCacheFromDisk(queueMissing)
  noctalia.mkdirAll(THUMB_DIR)
  local cachedSet = videosLib.cachedThumbSet()
  local anyNewVisible = false
  local visibleMissing = {}
  local deferredMissing = {}
  local first, last = visibleIndexRange()

  for i, video in ipairs(videos) do
    local path = video.path
    local fileName = videosLib.thumbFileName(path)
    if cachedSet[fileName] then
      if thumbPaths[path] == nil then
        thumbPaths[path] = videosLib.thumbPath(path)
        if i >= first and i <= last then
          anyNewVisible = true
        end
      end
    else
      thumbPaths[path] = nil
      if queueMissing and not thumbPending[path] then
        if i >= first and i <= last then
          table.insert(visibleMissing, path)
        else
          table.insert(deferredMissing, path)
        end
      end
    end
  end

  if queueMissing then
    thumbQueue = {}
    thumbQueued = {}
    for _, path in ipairs(visibleMissing) do
      if not thumbQueued[path] then
        thumbQueued[path] = true
        table.insert(thumbQueue, path)
      end
    end
    for _, path in ipairs(deferredMissing) do
      if not thumbQueued[path] then
        thumbQueued[path] = true
        table.insert(thumbQueue, path)
      end
    end
    pumpThumbQueue()
  end

  return anyNewVisible
end

-- ── Loading ────────────────────────────────────────────────────────────────

local function totalPages()
  return math.max(1, math.ceil(#videos / PAGE_SIZE))
end

local function loadVideos()
  local collected = videosLib.collectVideos()
  videos = collected
  errorMessage = #videos == 0 and tr("empty") or ""

  local nameCounts = {}
  duplicateNames = {}
  for _, video in ipairs(videos) do
    nameCounts[video.name] = (nameCounts[video.name] or 0) + 1
    if nameCounts[video.name] > 1 then
      duplicateNames[video.name] = true
    end
  end

  page = math.min(math.max(1, page), totalPages())
  refreshThumbCacheFromDisk(true)
end

local function refreshOutputs()
  outputsList = noctalia.outputs() or {}
  if selectedConnectorName ~= "" then
    for _, output in ipairs(outputsList) do
      if output.name == selectedConnectorName then
        return
      end
    end
    noctalia.log("video-wallpaper: selected output is no longer available: " .. selectedConnectorName)
    selectedConnectorName = ""
  end
end

-- ── Rendering ──────────────────────────────────────────────────────────────

local function outputOptions()
  local options = { tr("all_outputs") }
  for _, output in ipairs(outputsList) do
    table.insert(options, output.name)
  end
  return options
end

local function selectedOutputIndex()
  if selectedConnectorName == "" then
    return 0
  end
  for i, output in ipairs(outputsList) do
    if output.name == selectedConnectorName then
      return i
    end
  end
  return 0
end

local function columnWidth()
  return math.floor(((PANEL_WIDTH - PANEL_PADDING) - COLUMN_GAP * (COLUMNS - 1)) / COLUMNS)
end

local function tileSize()
  local width = columnWidth()
  return width, math.floor(width * 9 / 16)
end

local function isAssignedToSelection(path)
  if assignmentFor("*") == path then
    return true
  end

  if selectedConnectorName == "" then
    for _, output in ipairs(outputsList) do
      if assignmentFor(output.name) == path then
        return true
      end
    end
    return false
  end
  return assignmentFor(selectedConnectorName) == path
end

local function tileDisplayName(video)
  if duplicateNames[video.name] then
    local folder = video.dir:match("([^/]+)$")
    if folder and folder ~= "" then
      return folder .. "/" .. video.name
    end
  end
  return video.name
end

local function videoTile(video)
  local frameWidth, frameHeight = tileSize()
  local path = video.path
  local selected = isAssignedToSelection(path)
  local thumb = thumbPaths[path]
  local onClick = function()
    applyVideo(path)
  end

  local preview
  if thumb ~= nil then
    preview = ui.image({
      width = frameWidth,
      height = frameHeight,
      path = thumb,
      fit = "cover",
      radius = TILE_RADIUS,
      border = selected and "primary" or "outline_variant",
      borderWidth = selected and 3 or 1,
      tooltip = path,
      onClick = onClick,
    })
  else
    preview = ui.box({
      width = frameWidth,
      height = frameHeight,
      fill = "surface_container",
      radius = TILE_RADIUS,
      border = selected and "primary" or "outline_variant",
      borderWidth = selected and 3 or 1,
      tooltip = path,
      onClick = onClick,
    })
  end

  return ui.column({ gap = 4, key = video.path, flexGrow = 1, align = "center" }, {
    preview,
    ui.label({
      text = tileDisplayName(video),
      fontSize = 11,
      color = selected and "primary" or "on_surface_variant",
      maxLines = 1,
      maxWidth = frameWidth,
      textAlign = "center",
    }),
  })
end

local function videoGrid()
  if #videos == 0 then
    return ui.label({ text = errorMessage ~= "" and errorMessage or tr("empty"), color = "on_surface_variant" })
  end

  local first = showAllVideos and 1 or ((page - 1) * PAGE_SIZE + 1)
  local last = showAllVideos and #videos or math.min(first + PAGE_SIZE - 1, #videos)

  local frameWidth = columnWidth()
  local rows = {}
  local row = {}
  for i = first, last do
    table.insert(row, videoTile(videos[i]))
    if #row == COLUMNS or i == last then
      -- Pad incomplete last row so tiles keep uniform width and column alignment.
      while #row < COLUMNS do
        table.insert(row, ui.spacer({ width = frameWidth, flexGrow = 1 }))
      end
      table.insert(rows, ui.row({ gap = COLUMN_GAP, align = "stretch" }, row))
      row = {}
    end
  end
  return ui.column({ gap = 12, align = "stretch" }, rows)
end

render = function()
  refreshAvailability()
  refreshOutputs()
  local options = outputOptions()
  local selectedIndex = selectedOutputIndex()

  local headerContent = {
    ui.label({ text = tr("title"), fontSize = 16, fontWeight = "bold", color = "on_surface", flexGrow = 1 }),
    ui.button({
      glyph = "settings",
      variant = "ghost",
      tooltip = tr("open_settings"),
      onClick = "onOpenSettings",
    }),
  }
  if closeButton then
    table.insert(headerContent, ui.button({ glyph = "close", onClick = "onCloseClicked" }))
  end

  if not available then
    panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
      ui.row({ align = "center", justify = "space_between", gap = 8 }, headerContent),
      ui.column({ flexGrow = 1, gap = 12, align = "center", justify = "center" }, {
        ui.glyph({ name = "movie-off", size = 48, color = "on_surface_variant" }),
        ui.label({ text = tr("not_installed"), color = "error", textAlign = "center" }),
      }),
    }))
    return
  end

  local paused = isPausedForSelection()
  local pauseBtnText = paused and tr("resume") or tr("pause")
  local pauseBtnGlyph = paused and "player-play" or "player-pause"
  local hasVideo = hasActiveVideo()
  local wildcardOnly = isWildcardOnly()
  local pauseEnabled = hasVideo and not wildcardOnly
  local stopEnabled = hasVideo and not wildcardOnly
  local stepEnabled = hasVideo and not wildcardOnly and #videos > 1
  local selectEnabled = assignmentFor("*") == nil

  local parsedDraft = parseSeconds(intervalDraft)
  local draftValid = parsedDraft ~= nil
  local draftDirty = draftValid and parsedDraft ~= slideshowSeconds

  local intervalStatusText
  local intervalStatusColor = "on_surface_variant"
  if not draftValid then
    intervalStatusText = tr("interval_invalid")
    intervalStatusColor = "error"
  elseif slideshowSeconds <= 0 then
    intervalStatusText = tr("slideshow_off")
  else
    intervalStatusText = tostring(slideshowSeconds) .. "s"
  end

  local playbackRow = ui.row({ gap = 8, align = "center" }, {
    ui.label({ text = tr("output"), fontSize = 12, color = "on_surface_variant" }),
    ui.select({
      key = "output",
      options = options,
      selectedIndex = selectedIndex,
      onChange = "onOutputChange",
      flexGrow = 1,
      enabled = selectEnabled,
    }),
    ui.button({
      glyph = "player-skip-back",
      variant = "outline",
      tooltip = tr("previous"),
      onClick = "onPrevVideo",
      enabled = stepEnabled,
    }),
    ui.button({
      text = pauseBtnText,
      glyph = pauseBtnGlyph,
      variant = "outline",
      onClick = "onToggle",
      enabled = pauseEnabled,
    }),
    ui.button({
      glyph = "player-skip-forward",
      variant = "outline",
      tooltip = tr("next"),
      onClick = "onNextVideo",
      enabled = stepEnabled,
    }),
    ui.button({
      text = tr("stop"),
      glyph = "player-stop",
      variant = "outline",
      onClick = "onStop",
      enabled = stopEnabled,
    }),
  })

  local slideshowRow = ui.row({ gap = 8, align = "center" }, {
    ui.label({ text = tr("order"), fontSize = 12, color = "on_surface_variant" }),
    ui.button({
      text = tr("sequence"),
      glyph = "repeat",
      variant = slideshowMode == "sequence" and "primary" or "outline",
      selected = slideshowMode == "sequence",
      onClick = "onSelectSequence",
    }),
    ui.button({
      text = tr("shuffle"),
      glyph = "arrows-shuffle",
      variant = slideshowMode == "shuffle" and "primary" or "outline",
      selected = slideshowMode == "shuffle",
      onClick = "onSelectShuffle",
    }),
    ui.spacer({ flexGrow = 1 }),
    ui.label({ text = tr("interval_seconds"), fontSize = 12, color = "on_surface_variant" }),
    ui.input({
      key = "interval_" .. tostring(intervalInputRev),
      width = 88,
      value = intervalDraft,
      placeholder = "0",
      onChange = "onIntervalChange",
      onSubmit = "onIntervalSubmit",
    }),
    ui.button({
      glyph = "check",
      variant = draftDirty and "primary" or "outline",
      tooltip = tr("apply_interval"),
      enabled = draftDirty,
      onClick = "onApplyInterval",
    }),
    ui.label({
      text = intervalStatusText,
      fontSize = 12,
      color = intervalStatusColor,
      width = 48,
      textAlign = "end",
    }),
  })

  local footerChildren = {
    ui.row({ align = "center", gap = 8 }, {
      ui.toggle({
        key = "show_all_toggle",
        checked = showAllVideos,
        onChange = "onShowAllToggle",
      }),
      ui.label({
        text = `{tr("show_all")} ({#videos})`,
        fontSize = 12,
        color = "on_surface_variant",
      }),
    }),
  }

  if not showAllVideos then
    table.insert(footerChildren, ui.row({ align = "center", gap = 8 }, {
      ui.button({ glyph = "chevron-left", variant = "ghost", onClick = "onPrevPage", enabled = page > 1 }),
      ui.label({ text = `{page} / {totalPages()}`, color = "on_surface_variant" }),
      ui.button({ glyph = "chevron-right", variant = "ghost", onClick = "onNextPage", enabled = page < totalPages() }),
    }))
  end

  local mainChildren = {
    ui.row({ align = "center", justify = "space_between", gap = 8 }, headerContent),
    playbackRow,
    slideshowRow,
    ui.scroll({ flexGrow = 1, gap = 12 }, {
      videoGrid(),
    }),
    ui.row({ align = "center", justify = "space_between", gap = 8 }, footerChildren),
  }

  panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, mainChildren))
end

-- ── Callbacks ──────────────────────────────────────────────────────────────

function onOpen(_context)
  panelOpen = true
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  loadPanelPrefs()

  local interval = noctalia.state.get("slideshowInterval")
  if type(interval) == "number" and interval >= 0 then
    slideshowSeconds = math.floor(interval)
  else
    slideshowSeconds = 0
  end
  intervalDraft = tostring(slideshowSeconds)
  intervalInputRev += 1

  local mode = noctalia.state.get("slideshowMode")
  slideshowMode = mode == "shuffle" and "shuffle" or "sequence"

  refreshOutputs()
  loadVideos()
  render()
end

function onClose()
  panelOpen = false
  thumbQueue = {}
  thumbQueued = {}
  flushPendingInterval()
end

function onCloseClicked()
  panelOpen = false
  thumbQueue = {}
  thumbQueued = {}
  flushPendingInterval()
  panel.close()
end

function onOpenSettings()
  flushPendingInterval()
  noctalia.openSettings()
end

function onOutputChange(index, label)
  local optionIndex = tonumber(index)
  if optionIndex == nil then
    noctalia.log("video-wallpaper: invalid output selection index: " .. tostring(index))
    return
  end
  if optionIndex == 0 then
    selectedConnectorName = ""
  elseif type(label) == "string" and label ~= "" then
    selectedConnectorName = label
  else
    noctalia.log("video-wallpaper: invalid output selection label: " .. tostring(label))
    return
  end
  render()
end

function onStop()
  stopSelected()
end

function onToggle()
  toggleSelected()
end

function onPrevVideo()
  stepSelected("prev")
end

function onNextVideo()
  stepSelected("next")
end

function onSelectSequence()
  setMode("sequence")
end

function onSelectShuffle()
  setMode("shuffle")
end

function onIntervalChange(value)
  intervalDraft = tostring(value or "")
  render()
end

function onIntervalSubmit(value)
  intervalDraft = tostring(value or "")
  if commitInterval(intervalDraft) then
    intervalInputRev += 1
  end
  render()
end

function onApplyInterval()
  if commitInterval(intervalDraft) then
    intervalInputRev += 1
  end
  render()
end

function onShowAllToggle(value)
  showAllVideos = value == "true"
  savePanelPrefs()
  refreshThumbCacheFromDisk(true)
  render()
end

function onPrevPage()
  if page > 1 then
    page -= 1
    refreshThumbCacheFromDisk(true)
    render()
  end
end

function onNextPage()
  if page < totalPages() then
    page += 1
    refreshThumbCacheFromDisk(true)
    render()
  end
end

-- ── State Watchers ─────────────────────────────────────────────────────────

noctalia.state.watch("assignments", function(_)
  if panelOpen then render() end
end)

noctalia.state.watch("paused", function(_)
  if panelOpen then render() end
end)

noctalia.state.watch("slideshowInterval", function(value)
  if type(value) ~= "number" then return end
  local nextVal = math.max(0, math.floor(value))
  if nextVal ~= slideshowSeconds then
    slideshowSeconds = nextVal
    intervalDraft = tostring(nextVal)
    intervalInputRev += 1
    if panelOpen then render() end
  end
end)

noctalia.state.watch("slideshowMode", function(value)
  if value ~= "sequence" and value ~= "shuffle" then return end
  if value ~= slideshowMode then
    slideshowMode = value
    if panelOpen then render() end
  end
end)

noctalia.state.watch("configRevision", function(_)
  if panelOpen then
    loadVideos()
    render()
  end
end)

noctalia.state.watch("thumbCacheRevision", function(_)
  if panelOpen and refreshThumbCacheFromDisk(false) then
    render()
  end
end)
