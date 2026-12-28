--!nonstrict
-- Bar widget for Video Wallpaper.
-- Left-click toggles the picker panel; right-click opens the quick context menu
-- (reveal file location, copy path, playback controls). Optionally expands to
-- display the current video's filename, playback timestamp/total, and pause state.

local videosLib = require("./lib/videos.luau")

local glyph = "movie"
local expandable = false
local showFilename = true
local showExtension = false
local maxFilenameLength = 24
local timestampFormat = "elapsed_total"
local showPauseIndicator = true
local hideWhenIdle = true

local currentIntervalMs = 0
local lastPlaybackHeartbeatMs = 0

local function tr(key)
  return noctalia.tr(key)
end

local function readConfig()
  local g = noctalia.getConfig("glyph")
  glyph = (type(g) == "string" and g ~= "") and g or "movie"

  expandable = noctalia.getConfig("expandable") == true

  local sf = noctalia.getConfig("show_filename")
  showFilename = sf ~= false

  showExtension = noctalia.getConfig("show_extension") == true

  local ml = noctalia.getConfig("max_filename_length")
  maxFilenameLength = (type(ml) == "number" and ml >= 0) and math.floor(ml) or 24

  local tf = noctalia.getConfig("timestamp_format")
  if tf == "none" or tf == "elapsed_total" or tf == "elapsed" or tf == "remaining" or tf == "total" then
    timestampFormat = tf
  else
    timestampFormat = "elapsed_total"
  end

  local sp = noctalia.getConfig("show_pause_indicator")
  showPauseIndicator = sp ~= false

  local hi = noctalia.getConfig("hide_when_idle")
  hideWhenIdle = hi ~= false
end

local function currentOutputName()
  if type(barWidget.outputName) == "function" then
    local name = barWidget.outputName()
    if type(name) == "string" then
      return name
    end
  elseif type(barWidget.outputName) == "string" then
    return barWidget.outputName
  end
  return ""
end

local function isVerticalBar()
  if type(barWidget.isVertical) == "function" then
    return barWidget.isVertical() == true
  end
  return false
end

local function setIntervalIfChanged(ms)
  if currentIntervalMs ~= ms then
    currentIntervalMs = ms
    noctalia.setUpdateInterval(ms)
  end
end

local function touchPlaybackHeartbeat(needs, nowMs)
  if needs and (nowMs - lastPlaybackHeartbeatMs) >= 15000 then
    lastPlaybackHeartbeatMs = nowMs
    noctalia.state.set("widgetNeedsPlaybackAt", nowMs)
  end
end

local function formatTimestamp(elapsed, duration, mode)
  if mode == "none" then
    return nil
  elseif mode == "elapsed_total" then
    local eStr = videosLib.formatTime(elapsed)
    local dStr = videosLib.formatTime(duration)
    if eStr and dStr then
      return eStr .. " / " .. dStr
    end
    return eStr or dStr
  elseif mode == "elapsed" then
    return videosLib.formatTime(elapsed)
  elseif mode == "remaining" then
    if type(elapsed) == "number" and type(duration) == "number" and duration > 0 then
      local rem = math.max(0, duration - elapsed)
      local rStr = videosLib.formatTime(rem)
      if rStr then
        return "-" .. rStr
      end
    end
    return nil
  elseif mode == "total" then
    return videosLib.formatTime(duration)
  end
  return nil
end

local function buildTooltip(entry, elapsed, duration)
  if type(entry) ~= "table" or type(entry.path) ~= "string" or entry.path == "" then
    return {
      { tr("title"), tr("no_active_video") },
    }
  end

  local rows = {
    { tr("tooltip_video"), videosLib.baseName(entry.path) },
  }

  local eStr = videosLib.formatTime(elapsed)
  local dStr = videosLib.formatTime(duration)
  if eStr and dStr then
    table.insert(rows, { tr("tooltip_time"), eStr .. " / " .. dStr })
  elseif dStr then
    table.insert(rows, { tr("tooltip_time"), dStr })
  end

  local statusText = tr("status_playing")
  if entry.manualPaused == true then
    statusText = tr("status_paused")
  elseif entry.autoPaused == true or entry.paused == true then
    statusText = tr("status_auto_paused")
  end
  table.insert(rows, { tr("tooltip_status"), statusText })

  local dir = videosLib.parentDir(entry.path)
  if dir then
    table.insert(rows, { tr("tooltip_folder"), dir })
  end

  return rows
end

local function render()
  local info = noctalia.state.get("playbackInfo")
  local assignments = noctalia.state.get("assignments")
  local pausedMap = noctalia.state.get("paused")
  local _, entry = videosLib.resolvePlaybackEntry(info, assignments, pausedMap, currentOutputName())

  local nowMs = noctalia.nowMs()
  local hasVideo = type(entry) == "table" and type(entry.path) == "string" and entry.path ~= ""
  local elapsed, duration = nil, nil
  if hasVideo then
    elapsed, duration = videosLib.computePlaybackPosition(entry, nowMs)
  end

  local vertical = isVerticalBar()
  local wantsLiveClock = expandable
    and not vertical
    and hasVideo
    and (timestampFormat == "elapsed_total" or timestampFormat == "elapsed" or timestampFormat == "remaining")

  touchPlaybackHeartbeat(wantsLiveClock and entry.paused ~= true, nowMs)
  if wantsLiveClock and entry.paused ~= true then
    setIntervalIfChanged(1000)
  else
    setIntervalIfChanged(5000)
  end

  barWidget.setGlyph(glyph)

  if not expandable or vertical then
    barWidget.setText("")
  elseif not hasVideo then
    barWidget.setText(hideWhenIdle and "" or tr("widget_idle"))
  else
    local parts = {}

    if showFilename then
      local rawName = showExtension and videosLib.baseName(entry.path) or videosLib.stemName(entry.path)
      local displayName = videosLib.truncateUtf8(rawName, maxFilenameLength)
      if displayName ~= "" then
        table.insert(parts, displayName)
      end
    end

    local timeStr = formatTimestamp(elapsed, duration, timestampFormat)
    if timeStr and timeStr ~= "" then
      table.insert(parts, timeStr)
    end

    local text = table.concat(parts, " · ")
    if showPauseIndicator and entry.paused == true then
      text = text ~= "" and ("⏸ " .. text) or "⏸"
    end

    barWidget.setText(text)
  end

  barWidget.setTooltip(buildTooltip(entry, elapsed, duration))
end

function update()
  render()
end

function onConfigChanged()
  readConfig()
  render()
end

function onClick()
  noctalia.togglePanel("auzne/video-wallpaper:picker")
end

function onRightClick()
  noctalia.state.set("menuOutput", currentOutputName())
  noctalia.togglePanel("auzne/video-wallpaper:menu")
end

noctalia.state.watch("playbackInfo", function(_)
  render()
end)

noctalia.state.watch("assignments", function(_)
  render()
end)

noctalia.state.watch("paused", function(_)
  render()
end)

readConfig()
render()
