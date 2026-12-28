--!nonstrict
-- Video Wallpaper bar widget context menu panel.
-- Opened via right-click on the bar widget to reveal the active video in the
-- file manager, copy its path, or control playback without opening the picker.

local videosLib = require("./lib/videos.luau")

local menuOpen = false
local targetOutput = ""
local cmdNonce = 0

local render

local function tr(key)
  return noctalia.tr(key)
end

local function resolveActive()
  local info = noctalia.state.get("playbackInfo")
  local assignments = noctalia.state.get("assignments")
  local paused = noctalia.state.get("paused")
  return videosLib.resolvePlaybackEntry(info, assignments, paused, targetOutput)
end

local function sendCommand(action, connector)
  cmdNonce += 1
  local payload = {
    action = action,
    nonce = "menu_" .. tostring(noctalia.nowMs()) .. "_" .. tostring(cmdNonce),
  }
  if type(connector) == "string" and connector ~= "" and connector ~= "*" then
    payload.connector = connector
  end
  noctalia.state.set("command", payload)
end

local function formatPlaybackSubtitle(entry)
  if type(entry) ~= "table" then
    return tr("no_active_video")
  end

  local parts = {}
  local elapsed, duration = videosLib.computePlaybackPosition(entry, noctalia.nowMs())
  if elapsed ~= nil and duration ~= nil then
    local eStr = videosLib.formatTime(elapsed)
    local dStr = videosLib.formatTime(duration)
    if eStr and dStr then
      table.insert(parts, eStr .. " / " .. dStr)
    end
  elseif duration ~= nil then
    local dStr = videosLib.formatTime(duration)
    if dStr then
      table.insert(parts, dStr)
    end
  end

  if entry.manualPaused == true then
    table.insert(parts, tr("status_paused"))
  elseif entry.autoPaused == true or entry.paused == true then
    table.insert(parts, tr("status_auto_paused"))
  else
    table.insert(parts, tr("status_playing"))
  end

  return table.concat(parts, " · ")
end

render = function()
  local connector, entry = resolveActive()
  local activePath = entry and entry.path or nil
  local hasVideo = type(activePath) == "string" and activePath ~= ""
  local isManualPaused = entry and entry.manualPaused == true

  local headerTitle = hasVideo
    and videosLib.truncateUtf8(videosLib.baseName(activePath), 30)
    or tr("title")
  local subtitle = formatPlaybackSubtitle(entry)

  local pauseGlyph = isManualPaused and "player-play" or "player-pause"
  local pauseTooltip = isManualPaused and tr("resume") or tr("pause")

  panel.render(ui.column({ flexGrow = 1, gap = 6, align = "stretch" }, {
    ui.column({ gap = 2, align = "stretch" }, {
      ui.label({
        text = headerTitle,
        fontSize = 13,
        fontWeight = "semibold",
        color = "on_surface",
        maxLines = 1,
      }),
      ui.label({
        text = subtitle,
        fontSize = 11,
        color = "on_surface_variant",
        maxLines = 1,
      }),
    }),
    ui.separator({}),
    ui.button({
      text = tr("open_file_location"),
      glyph = "folder-open",
      variant = "ghost",
      contentAlign = "start",
      controlSize = "sm",
      enabled = hasVideo,
      tooltip = activePath,
      onClick = "onRevealFile",
    }),
    ui.button({
      text = tr("copy_path"),
      glyph = "copy",
      variant = "ghost",
      contentAlign = "start",
      controlSize = "sm",
      enabled = hasVideo,
      onClick = "onCopyPath",
    }),
    ui.separator({}),
    ui.row({ gap = 6, align = "center", justify = "space_between" }, {
      ui.button({
        glyph = "player-skip-back",
        variant = "outline",
        controlSize = "sm",
        flexGrow = 1,
        tooltip = tr("previous"),
        enabled = hasVideo,
        onClick = "onPrev",
      }),
      ui.button({
        glyph = pauseGlyph,
        variant = "outline",
        controlSize = "sm",
        flexGrow = 1,
        tooltip = pauseTooltip,
        enabled = hasVideo,
        onClick = "onTogglePause",
      }),
      ui.button({
        glyph = "player-skip-forward",
        variant = "outline",
        controlSize = "sm",
        flexGrow = 1,
        tooltip = tr("next"),
        enabled = hasVideo,
        onClick = "onNext",
      }),
      ui.button({
        glyph = "player-stop",
        variant = "outline",
        controlSize = "sm",
        flexGrow = 1,
        tooltip = tr("stop"),
        enabled = hasVideo,
        onClick = "onStop",
      }),
    }),
    ui.separator({}),
    ui.button({
      text = tr("open_picker"),
      glyph = "movie",
      variant = "ghost",
      contentAlign = "start",
      controlSize = "sm",
      onClick = "onOpenPicker",
    }),
    ui.button({
      text = tr("open_settings"),
      glyph = "settings",
      variant = "ghost",
      contentAlign = "start",
      controlSize = "sm",
      onClick = "onOpenSettings",
    }),
  }))
end

function onOpen(_context)
  menuOpen = true
  local out = noctalia.state.get("menuOutput")
  targetOutput = type(out) == "string" and out or ""
  noctalia.setUpdateInterval(1000)
  render()
end

function onClose()
  menuOpen = false
  noctalia.setUpdateInterval(60000)
end

function update()
  if menuOpen then
    render()
  end
end

function onRevealFile()
  local _, entry = resolveActive()
  if entry and type(entry.path) == "string" and entry.path ~= "" then
    videosLib.revealInFileManager(entry.path)
    panel.close()
  end
end

function onCopyPath()
  local _, entry = resolveActive()
  if entry and type(entry.path) == "string" and entry.path ~= "" then
    videosLib.copyToClipboard(entry.path)
    panel.close()
  end
end

function onPrev()
  local connector = resolveActive()
  if connector then
    sendCommand("prev", connector)
  end
end

function onNext()
  local connector = resolveActive()
  if connector then
    sendCommand("next", connector)
  end
end

function onTogglePause()
  local connector, entry = resolveActive()
  if connector and entry then
    local action = entry.manualPaused == true and "thaw" or "freeze"
    sendCommand(action, connector)
  end
end

function onStop()
  local connector = resolveActive()
  if connector == "*" then
    sendCommand("clear-all", nil)
  elseif connector then
    sendCommand("clear", connector)
  end
  panel.close()
end

function onOpenPicker()
  panel.close()
  noctalia.togglePanel("auzne/video-wallpaper:picker")
end

function onOpenSettings()
  panel.close()
  noctalia.openSettings()
end

noctalia.state.watch("playbackInfo", function(_)
  if menuOpen then render() end
end)

noctalia.state.watch("assignments", function(_)
  if menuOpen then render() end
end)

noctalia.state.watch("paused", function(_)
  if menuOpen then render() end
end)
