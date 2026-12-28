--!nonstrict
-- Video Wallpaper - headless service.
-- Supervises one mpvpaper instance per output and drives sequence/shuffle
-- playlists across multiple configured directories, seconds-based slideshow
-- timers, and instant skip/previous switching over mpv's JSON IPC socket.

local videosLib = require("./lib/videos.luau")

noctalia.setUpdateInterval(1000)
math.randomseed(math.floor(noctalia.nowMs()))

-- ==============================================================================
-- ── PATHS AND STATE ────────────────────────────────────────────────────────
-- ==============================================================================

local CACHE_DIR = videosLib.CACHE_DIR
local STATE_DIR = videosLib.STATE_DIR
local RUNTIME_DIR = (noctalia.getenv("XDG_RUNTIME_DIR") or STATE_DIR) .. "/noctalia-video-wallpaper"
local STATE_FILE = STATE_DIR .. "/assignments.json"
local PLAYBACK_FILE = STATE_DIR .. "/playback.json"

local MAX_HISTORY = 200

local assignments = {}       -- connector -> current video path ("*" for all outputs)
local lastAssignments = {}   -- connector -> last applied video path (feeds IPC "reapply")
local launchedAsSystemd = {} -- connector -> boolean
local lastPresent = {}       -- connector -> true (monitors seen last tick)
local isPaused = {}          -- connector -> true (manually paused monitors)
local autoPaused = {}        -- connector -> true (workspace-aware auto-paused monitors)
local appliedAutoPause = {}  -- connector -> last pause state applied to running mpvpaper
local autoPauseInFlight = {} -- connector -> true while an auto-pause IPC command is in flight
local autoPauseSeq = {}      -- connector -> monotonic generation invalidated on start/kill
local autoFrozen = {}        -- connector -> true when auto-paused via SIGSTOP/cgroup fallback
local pausedAtMs = {}        -- connector -> timestamp when effectively paused (preserves countdown)
local connectorState = {}    -- connector -> { history, historyPos, shuffleBag, lastSwitchMs, durationSec, durationPath, syncedPath, probeAttempts, probeInFlight }
local switchSeq = {}         -- connector -> monotonic counter for in-flight IPC switches
local endTimerSeq = {}       -- connector -> monotonic counter for sub-second end-of-video timers
local durationCache = {}     -- videoPath -> duration in seconds (cached in memory)

local available = false
local mpvpaperSupportsAutoMode = false
local python3Available = nil
local socatAvailable = nil
local ffmpegAvailable = nil
local ffprobeAvailable = nil

local THUMB_PREWARM_CONCURRENT = 2
local thumbPrewarmQueue = {}
local thumbPrewarmPending = {}
local thumbPrewarmQueued = {}
local thumbPrewarmActive = 0
local thumbPrewarmNonce = 0
local thumbPrewarmCompletedSincePublish = 0
local thumbCacheRevision = 0

local compositorName = "unknown"
local compositorSubId = nil
local compositorAutoPauseActive = false

-- Niri compositor state (active workspace + windows per output)
local niriWorkspaces = {}     -- workspaceId -> { id, output, is_active, is_focused, active_window_id }
local niriWindows = {}        -- windowId -> window table
local niriFocusSeq = 0
local niriLastFocusedSeq = {} -- windowId -> monotonic focus sequence

-- Hyprland compositor state (active workspace + clients per output)
local hyprActiveWorkspaces = {}  -- outputName -> workspaceId
local hyprSpecialWorkspaces = {} -- outputName -> workspaceId (non-zero when open)
local hyprClients = {}           -- array of client tables from `hyprctl -j clients`
local hyprRefreshInFlight = false
local hyprRefreshPending = false

local slideshowTrigger = "off"     -- "off" | "interval" | "on_end"
local slideshowIntervalSeconds = 0 -- fixed interval in seconds (when trigger == "interval")
local slideshowMinIntervalSeconds = 0 -- minimum play seconds in "on_end" mode (0 = none)
local slideshowMaxIntervalSeconds = 0 -- maximum play seconds in "on_end" mode (0 = none)
local slideshowMode = "sequence"   -- "sequence" | "shuffle"
local configRevision = 0
local lastMpvConfigSignature = ""

local desiredAutoPause
local syncAutoPauseFor
local reconcileAutoPause
local isEffectivelyPaused
local probePlaybackState
local stepConnector
local publishPlaybackInfo

local PY_IPC_PROBE_SCRIPT = [=[
import json, socket, sys
sock_path = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1.5)
s.connect(sock_path)
reqs = [
    {"command": ["get_property", "path"], "request_id": 1},
    {"command": ["get_property", "duration"], "request_id": 2},
    {"command": ["get_property", "time-pos"], "request_id": 3},
    {"command": ["get_property", "pause"], "request_id": 4},
]
for req in reqs:
    s.sendall((json.dumps(req) + "\n").encode("utf-8"))
results = {}
buf = b""
while len(results) < 4:
    chunk = s.recv(4096)
    if not chunk:
        break
    buf += chunk
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        try:
            msg = json.loads(line.decode("utf-8", "replace"))
        except Exception:
            continue
        if isinstance(msg, dict):
            rid = msg.get("request_id")
            if rid in (1, 2, 3, 4):
                results[rid] = msg
s.close()
out = {}
if results.get(1, {}).get("error") == "success":
    out["path"] = results[1].get("data")
if results.get(2, {}).get("error") == "success":
    out["duration"] = results[2].get("data")
if results.get(3, {}).get("error") == "success":
    out["time_pos"] = results[3].get("data")
if results.get(4, {}).get("error") == "success":
    out["pause"] = results[4].get("data")
print(json.dumps(out))
]=]

local PY_IPC_SCRIPT = [[
import json, socket, sys
sock_path, payload = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1.5)
s.connect(sock_path)
s.sendall((payload + "\n").encode("utf-8"))
buf = b""
while True:
    chunk = s.recv(4096)
    if not chunk:
        break
    buf += chunk
    while b"\n" in buf:
        line, buf = buf.split(b"\n", 1)
        try:
            msg = json.loads(line.decode("utf-8", "replace"))
        except Exception:
            continue
        if isinstance(msg, dict) and "error" in msg:
            s.close()
            sys.exit(0 if msg.get("error") == "success" else 2)
s.close()
sys.exit(1)
]]

-- ==============================================================================
-- ── HELPERS ────────────────────────────────────────────────────────────────
-- ==============================================================================

local function cfg(key)
  return noctalia.getConfig(key)
end

local shellQuote = videosLib.shellQuote

local function sanitizeConnector(connector)
  if connector == "*" then return "all" end
  return tostring(connector):gsub("[^%w%-]", "_")
end

local function unitNameFor(connector)
  if connector == "*" then
    return "noctalia-video-wallpaper.scope"
  end
  return "noctalia-video-wallpaper-" .. sanitizeConnector(connector) .. ".scope"
end

-- Targets the '<connector> ' token in the mpvpaper command line so DP-1 never
-- matches DP-10 or DP-11.
local function pkillPattern(connector)
  local escaped = tostring(connector):gsub("([%.%*%+%?%(%)%[%]%^%$|\\{}])", "\\%1")
  return shellQuote("(^|/)mpvpaper .* " .. escaped .. " ")
end

local function forEachOutput(connector, fn)
  if connector == "*" then
    for _, output in ipairs(noctalia.outputs()) do
      fn(output.name)
    end
  else
    fn(connector)
  end
end

local function ipcSocketPath(connector)
  return RUNTIME_DIR .. "/ipc-" .. sanitizeConnector(connector) .. ".sock"
end

local function normalizeMode(mode)
  if mode == "shuffle" then return "shuffle" end
  return "sequence"
end

local function normalizeTrigger(trigger)
  if trigger == "interval" or trigger == "on_end" then return trigger end
  return "off"
end

local function normalizeInterval(seconds)
  local n = tonumber(seconds)
  if n == nil or n <= 0 then return 0 end
  return math.floor(n)
end

local function normalizeBounds(minSeconds, maxSeconds)
  local minS = normalizeInterval(minSeconds)
  local maxS = normalizeInterval(maxSeconds)
  if maxS > 0 and minS > maxS then
    maxS = minS
  end
  return minS, maxS
end

local function cancelEndTimer(connector)
  endTimerSeq[connector] = (endTimerSeq[connector] or 0) + 1
end

local function cancelAllEndTimers()
  for connector in pairs(assignments) do
    cancelEndTimer(connector)
  end
end

local function normalizedAutoPauseMode()
  local mode = cfg("auto_pause")
  if mode == true then return "full" end
  if mode == false then return "off" end
  if type(mode) == "string" then return mode end
  return "off"
end

local function autoPauseFlag()
  -- When workspace-aware compositor auto-pause is active, do not pass
  -- mpvpaper's --auto-pause / --auto-mode flags because foreign-toplevel
  -- detection ignores workspaces and pauses when a window is maximized or
  -- fullscreen on another workspace.
  if compositorAutoPauseActive then return "" end

  local mode = normalizedAutoPauseMode()
  if mode == "off" then return "" end

  if mpvpaperSupportsAutoMode then
    if mode == "max" then return "--auto-pause --auto-mode MAX" end
    if mode == "full" then return "--auto-pause --auto-mode FULL" end
  end

  return "--auto-pause"
end

local function mpvConfigSignature()
  local parts = {
    tostring(cfg("mute")),
    tostring(cfg("hardware_decode")),
    autoPauseFlag(),
    tostring(cfg("mpv_options")),
    tostring(cfg("run_as_systemd")),
    tostring(cfg("cpu_quota")),
    tostring(cfg("allowed_cpus")),
    tostring(cfg("memory_max")),
    tostring(cfg("cpu_weight")),
    tostring(cfg("nice")),
  }
  return table.concat(parts, "\0")
end

-- ==============================================================================
-- ── STATE PERSISTENCE ──────────────────────────────────────────────────────
-- ==============================================================================

local function persist()
  noctalia.mkdirAll(STATE_DIR)
  noctalia.writeFile(STATE_FILE, noctalia.json.encode({
    assignments = assignments,
    lastAssignments = lastAssignments,
    launchedAsSystemd = launchedAsSystemd,
  }) or "")
end

local function loadAssignments()
  local content = noctalia.readFile(STATE_FILE)
  if type(content) == "string" and content ~= "" then
    local decoded = noctalia.json.decode(content)
    if type(decoded) == "table" then
      if decoded.assignments then
        assignments = decoded.assignments
        lastAssignments = decoded.lastAssignments or {}
        launchedAsSystemd = decoded.launchedAsSystemd or {}
      else
        assignments = decoded
      end
    end
  end
end

local function persistPlaybackState()
  noctalia.mkdirAll(STATE_DIR)
  noctalia.writeFile(PLAYBACK_FILE, noctalia.json.encode({
    trigger = slideshowTrigger,
    interval = slideshowIntervalSeconds,
    minInterval = slideshowMinIntervalSeconds,
    maxInterval = slideshowMaxIntervalSeconds,
    mode = slideshowMode,
  }) or "")
end

local function loadPlaybackState()
  local content = noctalia.readFile(PLAYBACK_FILE)
  if type(content) == "string" and content ~= "" then
    local decoded = noctalia.json.decode(content)
    if type(decoded) == "table" then
      if type(decoded.interval) == "number" then
        slideshowIntervalSeconds = normalizeInterval(decoded.interval)
      end
      if type(decoded.minInterval) == "number" or type(decoded.maxInterval) == "number" then
        slideshowMinIntervalSeconds, slideshowMaxIntervalSeconds =
          normalizeBounds(decoded.minInterval, decoded.maxInterval)
      end
      if type(decoded.trigger) == "string" then
        slideshowTrigger = normalizeTrigger(decoded.trigger)
        if slideshowTrigger == "interval" and slideshowIntervalSeconds <= 0 then
          slideshowTrigger = "off"
        end
      else
        slideshowTrigger = slideshowIntervalSeconds > 0 and "interval" or "off"
      end
      if type(decoded.mode) == "string" then
        slideshowMode = normalizeMode(decoded.mode)
      end
    end
  end
end

local function publishPlaybackState()
  noctalia.state.set("slideshowTrigger", slideshowTrigger)
  noctalia.state.set("slideshowInterval", slideshowIntervalSeconds)
  noctalia.state.set("slideshowMinInterval", slideshowMinIntervalSeconds)
  noctalia.state.set("slideshowMaxInterval", slideshowMaxIntervalSeconds)
  noctalia.state.set("slideshowMode", slideshowMode)
end

publishPlaybackInfo = function()
  local info = {}
  for connector, path in pairs(assignments) do
    if type(path) == "string" and path ~= "" then
      local st = connectorState[connector]
      local dur = nil
      if st and st.durationPath == path and type(st.durationSec) == "number" and st.durationSec > 0 then
        dur = st.durationSec
      elseif type(durationCache[path]) == "number" and durationCache[path] > 0 then
        dur = durationCache[path]
      end
      local anchorMs = st and st.playbackAnchorMs or (st and st.lastSwitchMs or nil)
      local effPaused = isEffectivelyPaused(connector) or (st and st.mpvPaused == true)
      local pAt = pausedAtMs[connector]
      if pAt == nil and st and st.mpvPaused == true then
        pAt = st.mpvPausedAtMs
      end
      info[connector] = {
        path = path,
        duration = dur,
        anchorMs = anchorMs,
        paused = effPaused,
        manualPaused = isPaused[connector] == true,
        autoPaused = autoPaused[connector] == true,
        pausedAtMs = pAt,
      }
    end
  end
  noctalia.state.set("playbackInfo", info)
end

local function publish()
  noctalia.state.set("assignments", assignments)
  noctalia.state.set("available", available)
  noctalia.state.set("paused", isPaused)
  publishPlaybackState()
  publishPlaybackInfo()
end

-- ==============================================================================
-- ── PLAYLIST & SHUFFLE ENGINE ──────────────────────────────────────────────
-- ==============================================================================

local function ensureConnectorState(connector, currentPath)
  local st = connectorState[connector]
  if not st then
    local now = noctalia.nowMs()
    st = {
      history = {},
      historyPos = 0,
      shuffleBag = {},
      lastSwitchMs = now,
      playbackAnchorMs = now,
      lastResyncMs = 0,
      mpvPaused = false,
      mpvPausedAtMs = nil,
    }
    connectorState[connector] = st
  end
  if type(currentPath) == "string" and currentPath ~= "" and #st.history == 0 then
    st.history = { currentPath }
    st.historyPos = 1
  end
  return st
end

local function removeFromArray(arr, value)
  for i = #arr, 1, -1 do
    if arr[i] == value then
      table.remove(arr, i)
    end
  end
end

local function buildShuffleBag(catalog, excludePath)
  local bag = {}
  for _, path in ipairs(catalog) do
    if path ~= excludePath then
      table.insert(bag, path)
    end
  end
  for i = #bag, 2, -1 do
    local j = math.random(1, i)
    bag[i], bag[j] = bag[j], bag[i]
  end
  return bag
end

local function pushHistory(st, path)
  if st.historyPos < #st.history then
    for i = #st.history, st.historyPos + 1, -1 do
      table.remove(st.history, i)
    end
  end
  if st.history[st.historyPos] ~= path then
    table.insert(st.history, path)
    if #st.history > MAX_HISTORY then
      table.remove(st.history, 1)
    end
    st.historyPos = #st.history
  end
  removeFromArray(st.shuffleBag, path)
  st.lastSwitchMs = noctalia.nowMs()
end

local function toSet(list)
  local set = {}
  for _, v in ipairs(list) do
    set[v] = true
  end
  return set
end

local function findIndex(list, value)
  for i, v in ipairs(list) do
    if v == value then return i end
  end
  return nil
end

local function popValidFromBag(st, catalog, catalogSet, excludePath, fromBack)
  while #st.shuffleBag > 0 do
    local candidate = fromBack and table.remove(st.shuffleBag) or table.remove(st.shuffleBag, 1)
    if catalogSet[candidate] and candidate ~= excludePath then
      return candidate
    end
  end
  st.shuffleBag = buildShuffleBag(catalog, excludePath)
  if #st.shuffleBag == 0 then return nil end
  return fromBack and table.remove(st.shuffleBag) or table.remove(st.shuffleBag, 1)
end

local function pickNextPath(connector)
  local catalog = videosLib.collectVideoPaths()
  if #catalog <= 1 then return nil end

  local current = assignments[connector]
  local st = ensureConnectorState(connector, current)
  local catalogSet = toSet(catalog)

  if slideshowMode == "shuffle" then
    -- Step forward through history if the user had stepped back.
    while st.historyPos < #st.history do
      st.historyPos += 1
      local candidate = st.history[st.historyPos]
      if catalogSet[candidate] and candidate ~= current then
        st.lastSwitchMs = noctalia.nowMs()
        return candidate
      end
    end

    local nextPath = popValidFromBag(st, catalog, catalogSet, current, false)
    if not nextPath then return nil end
    pushHistory(st, nextPath)
    return nextPath
  end

  -- Sequence mode: deterministic wrap-around order across all configured dirs.
  local idx = findIndex(catalog, current)
  local nextIdx = idx and ((idx % #catalog) + 1) or 1
  local nextPath = catalog[nextIdx]
  if nextPath == current then return nil end
  pushHistory(st, nextPath)
  return nextPath
end

local function pickPrevPath(connector)
  local catalog = videosLib.collectVideoPaths()
  if #catalog <= 1 then return nil end

  local current = assignments[connector]
  local st = ensureConnectorState(connector, current)
  local catalogSet = toSet(catalog)

  if slideshowMode == "shuffle" then
    local pos = st.historyPos - 1
    while pos >= 1 do
      local candidate = st.history[pos]
      if catalogSet[candidate] and candidate ~= current then
        st.historyPos = pos
        st.lastSwitchMs = noctalia.nowMs()
        return candidate
      end
      pos -= 1
    end

    -- At the start of history: pull a fresh entry from the shuffle bag and prepend it.
    local prevPath = popValidFromBag(st, catalog, catalogSet, current, true)
    if not prevPath then return nil end
    table.insert(st.history, 1, prevPath)
    if #st.history > MAX_HISTORY then
      table.remove(st.history)
    end
    st.historyPos = 1
    st.lastSwitchMs = noctalia.nowMs()
    return prevPath
  end

  -- Sequence mode: deterministic reverse wrap-around.
  local idx = findIndex(catalog, current)
  local prevIdx = idx and (((idx - 2) % #catalog) + 1) or #catalog
  local prevPath = catalog[prevIdx]
  if prevPath == current then return nil end
  pushHistory(st, prevPath)
  return prevPath
end

local function resetShuffleBags()
  for _, st in pairs(connectorState) do
    st.shuffleBag = {}
  end
end

local function resetTimers(resetSync)
  local now = noctalia.nowMs()
  for connector, path in pairs(assignments) do
    local st = ensureConnectorState(connector, path)
    st.lastSwitchMs = now
    cancelEndTimer(connector)
    if resetSync then
      st.syncedPath = nil
      st.probeAttempts = 0
    end
  end
end

local function markConnectorTrackLoaded(connector, path)
  local st = ensureConnectorState(connector, path)
  local now = noctalia.nowMs()
  st.lastSwitchMs = now
  st.playbackAnchorMs = now
  st.lastResyncMs = 0
  st.mpvPaused = false
  st.mpvPausedAtMs = nil
  st.syncedPath = nil
  st.probeAttempts = 0
  st.probeInFlight = false
  if durationCache[path] ~= nil then
    st.durationSec = durationCache[path]
    st.durationPath = path
  else
    st.durationSec = nil
    st.durationPath = nil
  end
  cancelEndTimer(connector)
  publishPlaybackInfo()
end

-- ==============================================================================
-- ── COMMAND BUILDERS ───────────────────────────────────────────────────────
-- ==============================================================================

local function mpvOptions(connector, startPaused)
  local parts = { "loop-file=inf", "panscan=1.0" }
  if cfg("mute") then table.insert(parts, "no-audio") end
  table.insert(parts, "hwdec=" .. (cfg("hardware_decode") and "auto" or "no"))
  table.insert(parts, "input-ipc-server=" .. ipcSocketPath(connector))
  if startPaused then table.insert(parts, "pause=yes") end

  local extra = cfg("mpv_options")
  if type(extra) == "string" and extra ~= "" then table.insert(parts, extra) end
  return table.concat(parts, " ")
end

local function probeAutoModeSupport(callback)
  noctalia.runAsync("mpvpaper --help", function(result)
    mpvpaperSupportsAutoMode = type(result) == "table"
      and type(result.stdout) == "string"
      and result.stdout:find("--auto%-mode") ~= nil
    if callback then callback() end
  end)
end

local function mpvpaperFlags()
  return autoPauseFlag()
end

local function systemdProperties()
  local props = {}
  local cpu_quota = cfg("cpu_quota")
  if type(cpu_quota) == "number" and cpu_quota > 0 then table.insert(props, "CPUQuota=" .. tostring(cpu_quota) .. "%") end

  local allowed_cpus = cfg("allowed_cpus")
  if type(allowed_cpus) == "string" and allowed_cpus ~= "" then table.insert(props, "AllowedCPUs=" .. allowed_cpus) end

  local memory_max = cfg("memory_max")
  if type(memory_max) == "string" and memory_max ~= "" then table.insert(props, "MemoryMax=" .. memory_max) end

  local cpu_weight = cfg("cpu_weight")
  if type(cpu_weight) == "number" and cpu_weight > 0 then table.insert(props, "CPUWeight=" .. tostring(cpu_weight)) end

  return props
end

-- ==============================================================================
-- ── MPV JSON IPC ───────────────────────────────────────────────────────────
-- ==============================================================================

local function checkIpcTransport()
  if python3Available == nil then
    python3Available = noctalia.commandExists("python3")
  end
  if not python3Available and socatAvailable == nil then
    socatAvailable = noctalia.commandExists("socat")
  end
end

local function hasIpcTransport()
  checkIpcTransport()
  return python3Available == true or socatAvailable == true
end

local function sendMpvCommand(connector, commandArgs, callback)
  local sock = ipcSocketPath(connector)
  if not noctalia.fileExists(sock) then
    callback(false)
    return
  end

  local payload = noctalia.json.encode({ command = commandArgs })
  if type(payload) ~= "string" or payload == "" then
    callback(false)
    return
  end

  checkIpcTransport()

  if python3Available then
    noctalia.runAsync({ "python3", "-c", PY_IPC_SCRIPT, sock, payload }, function(result)
      callback(type(result) == "table" and result.exitCode == 0)
    end, 2500)
    return
  end

  if socatAvailable then
    local cmd = "printf '%s\\n' " .. shellQuote(payload) ..
      " | socat -t 1 - " .. shellQuote("UNIX-CONNECT:" .. sock)
    noctalia.runAsync(cmd, function(result)
      local ok = type(result) == "table"
        and result.exitCode == 0
        and type(result.stdout) == "string"
        and result.stdout:find('"error":"success"', 1, true) ~= nil
      callback(ok)
    end, 2500)
    return
  end

  callback(false)
end

local function hasFfprobe()
  if ffprobeAvailable == nil then
    ffprobeAvailable = noctalia.commandExists("ffprobe")
  end
  return ffprobeAvailable == true
end

local function probeDurationWithFfprobe(connector, path)
  if not hasFfprobe() then return end
  local st = connectorState[connector]
  if not st or st.probeInFlight then return end

  st.probeInFlight = true
  st.probeAttempts = (st.probeAttempts or 0) + 1
  local cmd = {
    "ffprobe",
    "-v", "error",
    "-show_entries", "format=duration",
    "-of", "default=noprint_wrappers=1:nokey=1",
    path,
  }
  noctalia.runAsync(cmd, function(result)
    if connectorState[connector] ~= st then return end
    st.probeInFlight = false
    if assignments[connector] ~= path then return end
    if type(result) == "table" and result.exitCode == 0 and type(result.stdout) == "string" then
      local dur = tonumber(noctalia.string.trim(result.stdout))
      if dur ~= nil and dur > 0 then
        durationCache[path] = dur
        st.durationSec = dur
        st.durationPath = path
        st.syncedPath = path
        publishPlaybackInfo()
      end
    end
  end, 3000)
end

-- Queries the currently playing video's path, duration, playback position, and
-- pause state from mpv's JSON IPC socket so "on_end" mode and the expandable
-- bar widget track exact video length and live playback position.
probePlaybackState = function(connector, forceResync)
  local path = assignments[connector]
  if type(path) ~= "string" or path == "" then return end

  local st = ensureConnectorState(connector, path)
  if st.probeInFlight then return end
  if not forceResync
    and st.syncedPath == path
    and st.durationPath == path
    and type(st.durationSec) == "number"
    and st.durationSec > 0 then
    return
  end

  local sock = ipcSocketPath(connector)
  checkIpcTransport()

  if python3Available and noctalia.fileExists(sock) then
    st.probeInFlight = true
    if not forceResync then
      st.probeAttempts = (st.probeAttempts or 0) + 1
    end
    noctalia.runAsync({ "python3", "-c", PY_IPC_PROBE_SCRIPT, sock }, function(result)
      if connectorState[connector] ~= st then return end
      st.probeInFlight = false
      if assignments[connector] ~= path then return end

      if type(result) == "table" and result.exitCode == 0 and type(result.stdout) == "string" and result.stdout ~= "" then
        local decoded = noctalia.json.decode(result.stdout)
        if type(decoded) == "table" and decoded.path == path then
          local dur = tonumber(decoded.duration)
          local pos = tonumber(decoded.time_pos)
          local now = noctalia.nowMs()
          local hadInitialSync = (st.syncedPath == path)
          st.lastResyncMs = now

          local mpvPaused = decoded.pause == true
          st.mpvPaused = mpvPaused
          if mpvPaused and not isEffectivelyPaused(connector) then
            st.mpvPausedAtMs = now
          else
            st.mpvPausedAtMs = nil
          end

          if dur ~= nil and dur > 0 then
            durationCache[path] = dur
            st.durationSec = dur
            st.durationPath = path
            st.syncedPath = path

            if pos ~= nil and pos >= 0 then
              st.playbackAnchorMs = now - math.floor(pos * 1000)
              if mpvPaused and not isEffectivelyPaused(connector) then
                st.mpvPausedAtMs = now
              end

              -- Anchor on_end elapsed time to mpv's real time-pos on the first sync
              -- (skip if paused, already past first loop, or already past max).
              if not hadInitialSync and not isEffectivelyPaused(connector) and pos < dur then
                local currentElapsedSec = (now - st.lastSwitchMs) / 1000
                if currentElapsedSec < dur and (slideshowMaxIntervalSeconds == 0 or pos < slideshowMaxIntervalSeconds) then
                  st.lastSwitchMs = now - math.floor(pos * 1000)
                end
              end
            end

            publishPlaybackInfo()
            return
          end
        end
      end

      -- Fallback to ffprobe if mpv IPC did not return duration after initial retries.
      if not forceResync and (st.probeAttempts or 0) >= 3 and durationCache[path] == nil then
        probeDurationWithFfprobe(connector, path)
      end
    end, 2500)
    return
  end

  if durationCache[path] ~= nil then
    st.durationSec = durationCache[path]
    st.durationPath = path
    st.syncedPath = path
    publishPlaybackInfo()
    return
  end

  probeDurationWithFfprobe(connector, path)
end

-- Computes target playback duration in seconds for "on_end" mode:
-- - If duration < minSec: loops whole video iterations until >= minSec.
-- - Otherwise: plays once until duration.
-- - If maxSec > 0 and target > maxSec: caps at maxSec.
local function computeOnEndTargetSeconds(duration, minSec, maxSec)
  if type(duration) == "number" and duration > 0 then
    local target = duration
    if minSec > 0 and duration < minSec then
      local loops = math.ceil((minSec - 0.05) / duration)
      target = math.max(1, loops) * duration
    end
    if maxSec > 0 and target > maxSec then
      target = maxSec
    end
    return target
  end

  if maxSec > 0 then
    return maxSec
  end
  return nil
end

local function armPrecisionSwitch(connector, path, remainingMs)
  local sleepMs = math.max(0, remainingMs - 50)
  if sleepMs <= 0 then
    stepConnector(connector, 1)
    return
  end

  local seq = (endTimerSeq[connector] or 0) + 1
  endTimerSeq[connector] = seq

  local delayStr = string.format("%.3f", sleepMs / 1000)
  noctalia.runAsync("sleep " .. delayStr, function()
    if endTimerSeq[connector] ~= seq then return end
    if assignments[connector] ~= path then return end
    if slideshowTrigger ~= "on_end" then return end
    if isEffectivelyPaused(connector) then return end
    stepConnector(connector, 1)
  end, 5000)
end

-- ==============================================================================
-- ── THUMBNAILS & FRAME EXTRACTION ──────────────────────────────────────────
-- ==============================================================================

local function extractStaticWallpaper(connector, videoPath)
  if not cfg("extract_last_frame") then
    forEachOutput(connector, function(name) noctalia.setWallpaperEnabled(name, true) end)
    return
  end

  noctalia.mkdirAll(CACHE_DIR)
  local outPath = CACHE_DIR .. "/" .. sanitizeConnector(connector) .. "_static.jpg"
  local cmd = "ffmpeg -y -ss 1 -i " .. shellQuote(videoPath) .. " -frames:v 1 -q:v 2 " .. shellQuote(outPath)

  noctalia.runAsync(cmd, function(result)
    if type(result) == "table" and result.exitCode == 0 and noctalia.fileExists(outPath) then
      forEachOutput(connector, function(name)
        noctalia.setWallpaper(name, outPath)
        noctalia.setWallpaperEnabled(name, true)
      end)
    else
      forEachOutput(connector, function(name) noctalia.setWallpaperEnabled(name, true) end)
    end
  end)
end

local function updateStaticWallpaper(connector, videoPath)
  local outPath = videosLib.cachePath(videoPath)

  if noctalia.fileExists(outPath) then
    forEachOutput(connector, function(name)
      noctalia.setWallpaper(name, outPath)
    end)
    return
  end

  if not cfg("extract_last_frame") then return end

  noctalia.mkdirAll(CACHE_DIR)
  local cmd = "ffmpeg -y -ss 1 -i " .. shellQuote(videoPath) .. " -frames:v 1 -q:v 2 " .. shellQuote(outPath)
  noctalia.runAsync(cmd, function(result)
    if type(result) == "table" and result.exitCode == 0 and noctalia.fileExists(outPath) then
      forEachOutput(connector, function(name)
        noctalia.setWallpaper(name, outPath)
      end)
    else
      noctalia.log("video-wallpaper: static-frame extraction failed for " .. videoPath .. ": " .. tostring(result and result.stderr))
    end
  end)
end

local function hasFfmpeg()
  if ffmpegAvailable == nil then
    ffmpegAvailable = noctalia.commandExists("ffmpeg")
  end
  return ffmpegAvailable == true
end

local function publishThumbCacheProgress(force)
  if thumbPrewarmCompletedSincePublish <= 0 then return end
  if force or thumbPrewarmCompletedSincePublish >= 4 then
    thumbPrewarmCompletedSincePublish = 0
    thumbCacheRevision += 1
    noctalia.state.set("thumbCacheRevision", thumbCacheRevision)
  end
end

local function pumpThumbPrewarm()
  while thumbPrewarmActive < THUMB_PREWARM_CONCURRENT and #thumbPrewarmQueue > 0 do
    local path = table.remove(thumbPrewarmQueue, 1)
    thumbPrewarmQueued[path] = nil
    if not thumbPrewarmPending[path] then
      local dest = videosLib.thumbPath(path)
      if not noctalia.fileExists(dest) then
        thumbPrewarmPending[path] = true
        thumbPrewarmActive += 1
        thumbPrewarmNonce += 1
        local cmd = videosLib.thumbCommand(path, dest, hasFfmpeg(), "s" .. tostring(thumbPrewarmNonce), true)
        noctalia.runAsync(cmd, function(result)
          thumbPrewarmActive -= 1
          thumbPrewarmPending[path] = nil
          if result and noctalia.fileExists(dest) then
            thumbPrewarmCompletedSincePublish += 1
          end
          pumpThumbPrewarm()
          publishThumbCacheProgress(thumbPrewarmActive == 0 and #thumbPrewarmQueue == 0)
        end, 25000)
      end
    end
  end
  if thumbPrewarmActive == 0 and #thumbPrewarmQueue == 0 then
    publishThumbCacheProgress(true)
  end
end

local function prewarmThumbnails()
  noctalia.mkdirAll(videosLib.THUMB_DIR)
  local cachedSet = videosLib.cachedThumbSet()
  local catalog = videosLib.collectVideos()

  for _, video in ipairs(catalog) do
    local path = video.path
    if not cachedSet[videosLib.thumbFileName(path)]
      and not thumbPrewarmPending[path]
      and not thumbPrewarmQueued[path] then
      thumbPrewarmQueued[path] = true
      table.insert(thumbPrewarmQueue, path)
    end
  end

  pumpThumbPrewarm()
end

-- ==============================================================================
-- ── PROCESS MANAGEMENT ─────────────────────────────────────────────────────
-- ==============================================================================

isEffectivelyPaused = function(connector)
  return isPaused[connector] == true or autoPaused[connector] == true
end

local function updatePauseClock(connector)
  if isEffectivelyPaused(connector) then
    cancelEndTimer(connector)
    if pausedAtMs[connector] == nil then
      pausedAtMs[connector] = noctalia.nowMs()
      publishPlaybackInfo()
    end
  elseif pausedAtMs[connector] ~= nil then
    local now = noctalia.nowMs()
    local delta = now - pausedAtMs[connector]
    local st = connectorState[connector]
    if st then
      st.lastSwitchMs += delta
      st.playbackAnchorMs = (st.playbackAnchorMs or st.lastSwitchMs) + delta
      st.mpvPaused = false
      st.mpvPausedAtMs = nil
    end
    pausedAtMs[connector] = nil
    publishPlaybackInfo()
  end
end

local function freezeProcess(connector)
  if launchedAsSystemd[connector] then
    local unitName = unitNameFor(connector)
    noctalia.runAsync("systemctl --user freeze " .. shellQuote(unitName))
  else
    noctalia.runAsync("pkill -STOP -f -- " .. pkillPattern(connector))
  end
end

local function thawProcess(connector)
  if launchedAsSystemd[connector] then
    local unitName = unitNameFor(connector)
    noctalia.runAsync("systemctl --user thaw " .. shellQuote(unitName))
  else
    noctalia.runAsync("pkill -CONT -f -- " .. pkillPattern(connector))
  end
end

local function killMpvpaper(connector, callback, signal)
  local sig = (type(signal) == "number" and signal > 0) and signal or 15
  local killCmd
  local pattern = pkillPattern(connector)
  local wasFrozen = isPaused[connector] == true or autoFrozen[connector] == true
  if launchedAsSystemd[connector] then
    local unitName = unitNameFor(connector)
    if wasFrozen then
      killCmd = "systemctl --user thaw " .. shellQuote(unitName) .. " ; systemctl --user stop " .. shellQuote(unitName)
    else
      killCmd = "systemctl --user stop " .. shellQuote(unitName)
    end
  elseif wasFrozen then
    killCmd = "pkill -CONT -f -- " .. pattern .. " ; pkill -" .. sig .. " -f -- " .. pattern
  else
    killCmd = "pkill -" .. sig .. " -f -- " .. pattern
  end

  isPaused[connector] = false
  autoPaused[connector] = false
  appliedAutoPause[connector] = nil
  autoPauseInFlight[connector] = false
  autoPauseSeq[connector] = (autoPauseSeq[connector] or 0) + 1
  autoFrozen[connector] = false
  pausedAtMs[connector] = nil
  cancelEndTimer(connector)

  local function afterKill(result)
    noctalia.removeFile(ipcSocketPath(connector))
    if callback then callback(result) end
  end

  if callback then
    noctalia.runAsync(killCmd, afterKill)
  else
    noctalia.runAsync(killCmd)
    noctalia.removeFile(ipcSocketPath(connector))
  end
end

local function startMpvpaper(connector, path)
  noctalia.mkdirAll(RUNTIME_DIR)

  -- Temporarily show the cached thumbnail so transitions never flash black.
  local thumb = videosLib.cachePath(path)
  if noctalia.fileExists(thumb) then
    forEachOutput(connector, function(name)
      noctalia.setWallpaper(name, thumb)
      noctalia.setWallpaperEnabled(name, true)
    end)
  end

  killMpvpaper(connector, function()
    if assignments[connector] ~= path then return end

    launchedAsSystemd[connector] = cfg("run_as_systemd")
    persist()

    local startAutoPaused = false
    if compositorAutoPauseActive then
      startAutoPaused = desiredAutoPause(connector)
      autoPaused[connector] = startAutoPaused
      updatePauseClock(connector)
    end

    local ipcAvailable = hasIpcTransport()
    local startMpvPaused = startAutoPaused and ipcAvailable
    appliedAutoPause[connector] = startMpvPaused
    autoPauseInFlight[connector] = false
    autoPauseSeq[connector] = (autoPauseSeq[connector] or 0) + 1
    autoFrozen[connector] = false

    local flags = mpvpaperFlags()
    local cmd = "mpvpaper "
    if flags ~= "" then cmd = cmd .. flags .. " " end
    cmd = cmd .. "-o " .. shellQuote(mpvOptions(connector, startMpvPaused)) .. " " .. shellQuote(connector) .. " " .. shellQuote(path)

    local nice = cfg("nice")
    if type(nice) == "number" and nice ~= 0 then
      cmd = "nice -n " .. tostring(nice) .. " " .. cmd
    end

    if launchedAsSystemd[connector] then
      local unitName = unitNameFor(connector)
      local propsCmd = ""
      for _, prop in ipairs(systemdProperties()) do
        propsCmd = propsCmd .. "--property=" .. shellQuote(prop) .. " "
      end
      cmd = "systemd-run --user --scope " .. propsCmd .. "--unit=" .. shellQuote(unitName) .. " " .. cmd
    end

    markConnectorTrackLoaded(connector, path)

    noctalia.runAsync("exec " .. cmd .. " >/dev/null 2>&1 &", function() end)
    noctalia.runAsync("sleep 0.8", function()
      forEachOutput(connector, function(name) noctalia.setWallpaperEnabled(name, false) end)
      syncAutoPauseFor(connector)
      if assignments[connector] == path then
        probePlaybackState(connector, false)
      end
    end)
  end)
end

-- Switches the playing video seamlessly via mpv's JSON IPC socket; if the
-- instance is not reachable (stale socket, crashed, or no IPC tool), falls back
-- to launching a fresh mpvpaper process.
local function switchVideoInPlace(connector, path)
  local seq = (switchSeq[connector] or 0) + 1
  switchSeq[connector] = seq
  cancelEndTimer(connector)

  sendMpvCommand(connector, { "loadfile", path, "replace" }, function(ok)
    if switchSeq[connector] ~= seq then return end
    if ok then
      markConnectorTrackLoaded(connector, path)
      updateStaticWallpaper(connector, path)
      noctalia.runAsync("sleep 0.35", function()
        if switchSeq[connector] ~= seq or assignments[connector] ~= path then return end
        probePlaybackState(connector, false)
      end)
    else
      startMpvpaper(connector, path)
    end
  end)
end

-- ==============================================================================
-- ── PAUSE / RESUME / TOGGLE ────────────────────────────────────────────────
-- ==============================================================================

local function freezeMpvpaper(connector)
  if isPaused[connector] then return end
  isPaused[connector] = true
  updatePauseClock(connector)
  if not autoFrozen[connector] then
    freezeProcess(connector)
  end
end

local function thawMpvpaper(connector)
  if not isPaused[connector] then return end
  isPaused[connector] = false
  updatePauseClock(connector)
  if not autoFrozen[connector] then
    thawProcess(connector)
  end
  syncAutoPauseFor(connector)
end

local function toggleMpvpaper(connector)
  if isPaused[connector] then
    thawMpvpaper(connector)
  else
    freezeMpvpaper(connector)
  end
end

-- ==============================================================================
-- ── WORKSPACE-AWARE AUTO-PAUSE (COMPOSITOR EVENTS) ─────────────────────────
-- ==============================================================================

local function outputLogicalSize(outputName)
  for _, out in ipairs(noctalia.outputs() or {}) do
    if out.name == outputName then
      if type(out.pixelWidth) == "number" and out.pixelWidth > 0
        and type(out.pixelHeight) == "number" and out.pixelHeight > 0
        and type(out.scaleFactor) == "number" and out.scaleFactor > 0 then
        return out.pixelWidth / out.scaleFactor, out.pixelHeight / out.scaleFactor
      end
      local w = tonumber(out.width) or 0
      local h = tonumber(out.height) or 0
      if w > 0 and h > 0 then
        return w, h
      end
    end
  end
  return nil, nil
end

local function isNewerTimestamp(a, b)
  if type(a) ~= "table" then return false end
  if type(b) ~= "table" then return true end
  local aSecs = tonumber(a.secs) or 0
  local bSecs = tonumber(b.secs) or 0
  if aSecs ~= bSecs then return aSecs > bSecs end
  return (tonumber(a.nanos) or 0) > (tonumber(b.nanos) or 0)
end

local function isExplicitFullscreen(win)
  if win.is_fullscreen == true then return true end
  local sm = win.sizing_mode
  return sm == 2 or sm == "Fullscreen" or sm == "fullscreen"
end

local function isExplicitMaximized(win)
  local sm = win.sizing_mode
  return sm == 1 or sm == "Maximized" or sm == "maximized"
end

local function niriWindowDimensions(win)
  local layout = win.layout
  if type(layout) ~= "table" then return 0, 0 end
  local ts = layout.tile_size
  local ws = layout.window_size
  local tw = (type(ts) == "table" and tonumber(ts[1])) or 0
  local th = (type(ts) == "table" and tonumber(ts[2])) or 0
  local ww = (type(ws) == "table" and tonumber(ws[1])) or 0
  local wh = (type(ws) == "table" and tonumber(ws[2])) or 0
  return math.max(tw, ww), math.max(th, wh)
end

local function isNiriWindowFullscreen(win, outW, outH)
  if win.is_fullscreen ~= nil then
    return win.is_fullscreen == true
  end
  if win.sizing_mode ~= nil then
    return isExplicitFullscreen(win)
  end
  if not outW or not outH then return false end
  local w, h = niriWindowDimensions(win)
  return w >= outW - 4 and h >= outH - 4
end

local function isNiriWindowMaximized(win, outW, outH)
  if isExplicitFullscreen(win) or isExplicitMaximized(win) then
    return true
  end
  if not outW or not outH then return false end
  local w, h = niriWindowDimensions(win)
  return w >= outW * 0.88 and h >= outH * 0.82
end

local function niriActiveColumnForWorkspace(activeWs)
  local activeWin = activeWs.active_window_id and niriWindows[activeWs.active_window_id] or nil
  if activeWin and activeWin.workspace_id == activeWs.id and not activeWin.is_floating then
    local pos = type(activeWin.layout) == "table" and activeWin.layout.pos_in_scrolling_layout or nil
    if type(pos) == "table" and type(pos[1]) == "number" then
      return pos[1]
    end
  end

  -- Active window is floating or nil: pick the most recently focused tiled column on this workspace.
  local bestCol = nil
  local bestSeq = -1
  local bestTs = nil
  for _, win in pairs(niriWindows) do
    if win.workspace_id == activeWs.id and not win.is_floating then
      local pos = type(win.layout) == "table" and win.layout.pos_in_scrolling_layout or nil
      if type(pos) == "table" and type(pos[1]) == "number" then
        local seq = niriLastFocusedSeq[win.id] or 0
        if seq > bestSeq or (seq == bestSeq and isNewerTimestamp(win.focus_timestamp, bestTs)) then
          bestSeq = seq
          bestTs = win.focus_timestamp
          bestCol = pos[1]
        end
      end
    end
  end
  return bestCol
end

local function isNiriOutputCovered(outputName, mode)
  local activeWs = nil
  for _, ws in pairs(niriWorkspaces) do
    if ws.output == outputName and ws.is_active then
      activeWs = ws
      break
    end
  end
  if not activeWs then return false end

  local outW, outH = outputLogicalSize(outputName)
  local activeCol = niriActiveColumnForWorkspace(activeWs)
  local activeColMaxW = 0
  local activeColSumH = 0

  for _, win in pairs(niriWindows) do
    if win.workspace_id == activeWs.id then
      local inViewport = false
      if win.is_floating or activeCol == nil then
        inViewport = true
      else
        local pos = type(win.layout) == "table" and win.layout.pos_in_scrolling_layout or nil
        if type(pos) == "table" and pos[1] == activeCol then
          inViewport = true
        end
      end

      if inViewport then
        if mode == "full" then
          if isNiriWindowFullscreen(win, outW, outH) then
            return true
          end
        elseif mode == "max" then
          if isNiriWindowMaximized(win, outW, outH) then
            return true
          end
          if not win.is_floating and outW and outH then
            local w, h = niriWindowDimensions(win)
            if w > activeColMaxW then activeColMaxW = w end
            activeColSumH += h
          end
        end
      end
    end
  end

  -- Handle vertically stacked tiles inside a single full-width maximized column.
  if mode == "max" and outW and outH then
    if activeColMaxW >= outW * 0.88 and activeColSumH >= outH * 0.82 then
      return true
    end
  end

  return false
end

local function isHyprlandClientCovering(client, mode)
  local fs = client.fullscreen
  local isFull = fs == 2 or fs == 3 or (fs == true and client.fullscreenMode ~= 1)
  if mode == "full" then
    return isFull
  end
  if mode == "max" then
    return isFull or fs == 1 or (fs == true and client.fullscreenMode == 1)
  end
  return false
end

local function isHyprlandOutputCovered(outputName, mode)
  local activeWsId = hyprActiveWorkspaces[outputName]
  local specialWsId = hyprSpecialWorkspaces[outputName]
  if activeWsId == nil and (specialWsId == nil or specialWsId == 0) then
    return false
  end

  for _, client in ipairs(hyprClients) do
    if type(client) == "table" and client.mapped ~= false and client.hidden ~= true then
      local wsId = type(client.workspace) == "table" and client.workspace.id or nil
      if wsId ~= nil and (wsId == activeWsId or (specialWsId ~= nil and specialWsId ~= 0 and wsId == specialWsId)) then
        if isHyprlandClientCovering(client, mode) then
          return true
        end
      end
    end
  end
  return false
end

local function isOutputCovered(outputName, mode)
  if compositorName == "niri" then
    return isNiriOutputCovered(outputName, mode)
  elseif compositorName == "hyprland" then
    return isHyprlandOutputCovered(outputName, mode)
  end
  return false
end

desiredAutoPause = function(connector)
  if not compositorAutoPauseActive then return false end
  local mode = normalizedAutoPauseMode()
  if mode ~= "full" and mode ~= "max" then return false end

  if connector == "*" then
    local outputs = noctalia.outputs() or {}
    if #outputs == 0 then return false end
    for _, output in ipairs(outputs) do
      if not isOutputCovered(output.name, mode) then
        return false
      end
    end
    return true
  end

  return isOutputCovered(connector, mode)
end

syncAutoPauseFor = function(connector)
  if not compositorAutoPauseActive then return end
  if assignments[connector] == nil then return end
  if isPaused[connector] then return end

  local desired = autoPaused[connector] == true
  if appliedAutoPause[connector] == desired then return end

  if hasIpcTransport() then
    if autoPauseInFlight[connector] then return end
    local seq = autoPauseSeq[connector] or 0
    autoPauseInFlight[connector] = true
    sendMpvCommand(connector, { "set_property", "pause", desired }, function(ok)
      if (autoPauseSeq[connector] or 0) ~= seq then return end
      autoPauseInFlight[connector] = false
      if assignments[connector] == nil then return end
      if ok then
        appliedAutoPause[connector] = desired
        if not isPaused[connector] and (autoPaused[connector] == true) ~= appliedAutoPause[connector] then
          syncAutoPauseFor(connector)
        end
      end
    end)
    return
  end

  -- Fallback when neither python3 nor socat is available: freeze/thaw process.
  if desired then
    if not autoFrozen[connector] then
      autoFrozen[connector] = true
      freezeProcess(connector)
    end
  else
    if autoFrozen[connector] then
      autoFrozen[connector] = false
      thawProcess(connector)
    end
  end
  appliedAutoPause[connector] = desired
end

reconcileAutoPause = function()
  if not compositorAutoPauseActive then return end
  for connector in pairs(assignments) do
    local desired = desiredAutoPause(connector)
    if (autoPaused[connector] == true) ~= desired then
      autoPaused[connector] = desired
      updatePauseClock(connector)
    end
    syncAutoPauseFor(connector)
  end
end

local function handleNiriEvent(event, data)
  if event == "reset" then
    niriWorkspaces = {}
    niriWindows = {}
    niriLastFocusedSeq = {}
    reconcileAutoPause()
    return
  end

  if event == "error" then
    noctalia.log("video-wallpaper: compositor stream error: " .. tostring(data))
    return
  end

  if event == "WorkspacesChanged" then
    if type(data) == "table" and type(data.workspaces) == "table" then
      local nextWs = {}
      for _, ws in ipairs(data.workspaces) do
        if type(ws) == "table" and type(ws.id) == "number" then
          nextWs[ws.id] = {
            id = ws.id,
            output = ws.output,
            is_active = ws.is_active == true,
            is_focused = ws.is_focused == true,
            active_window_id = ws.active_window_id,
          }
        end
      end
      niriWorkspaces = nextWs
      reconcileAutoPause()
    end
    return
  end

  if event == "WorkspaceActivated" then
    if type(data) == "table" and type(data.id) == "number" then
      local target = niriWorkspaces[data.id]
      if target then
        for _, ws in pairs(niriWorkspaces) do
          if ws.output == target.output then
            ws.is_active = (ws.id == data.id)
          end
          if data.focused == true then
            ws.is_focused = (ws.id == data.id)
          end
        end
        reconcileAutoPause()
      end
    end
    return
  end

  if event == "WorkspaceActiveWindowChanged" then
    if type(data) == "table" and type(data.workspace_id) == "number" then
      local ws = niriWorkspaces[data.workspace_id]
      if ws then
        ws.active_window_id = data.active_window_id
        if type(data.active_window_id) == "number" then
          niriFocusSeq += 1
          niriLastFocusedSeq[data.active_window_id] = niriFocusSeq
        end
        reconcileAutoPause()
      end
    end
    return
  end

  if event == "WindowsChanged" then
    if type(data) == "table" and type(data.windows) == "table" then
      local nextWins = {}
      local nextFocused = {}
      for _, win in ipairs(data.windows) do
        if type(win) == "table" and type(win.id) == "number" then
          nextWins[win.id] = win
          if niriLastFocusedSeq[win.id] then
            nextFocused[win.id] = niriLastFocusedSeq[win.id]
          end
        end
      end
      niriWindows = nextWins
      niriLastFocusedSeq = nextFocused
      reconcileAutoPause()
    end
    return
  end

  if event == "WindowOpenedOrChanged" then
    local win = type(data) == "table" and type(data.window) == "table" and data.window or nil
    if win and type(win.id) == "number" then
      niriWindows[win.id] = win
      if win.is_focused == true then
        niriFocusSeq += 1
        niriLastFocusedSeq[win.id] = niriFocusSeq
      end
      reconcileAutoPause()
    end
    return
  end

  if event == "WindowClosed" then
    if type(data) == "table" and type(data.id) == "number" then
      niriWindows[data.id] = nil
      niriLastFocusedSeq[data.id] = nil
      reconcileAutoPause()
    end
    return
  end

  if event == "WindowLayoutsChanged" then
    if type(data) == "table" and type(data.changes) == "table" then
      local changed = false
      for _, pair in ipairs(data.changes) do
        if type(pair) == "table" and type(pair[1]) == "number" and type(pair[2]) == "table" then
          local win = niriWindows[pair[1]]
          if win then
            win.layout = pair[2]
            changed = true
          end
        end
      end
      if changed then reconcileAutoPause() end
    end
    return
  end

  if event == "WindowSizingModeChanged" then
    if type(data) == "table" and type(data.id) == "number" then
      local win = niriWindows[data.id]
      if win then
        win.sizing_mode = data.sizing_mode
        reconcileAutoPause()
      end
    end
    return
  end

  if event == "WindowFocusChanged" then
    if type(data) == "table" then
      local focusedId = type(data.id) == "number" and data.id or nil
      if focusedId then
        niriFocusSeq += 1
        niriLastFocusedSeq[focusedId] = niriFocusSeq
      end
      for id, win in pairs(niriWindows) do
        win.is_focused = (id == focusedId)
      end
      reconcileAutoPause()
    end
    return
  end

  if event == "WindowFocusTimestampChanged" then
    if type(data) == "table" and type(data.id) == "number" then
      local win = niriWindows[data.id]
      if win then
        win.focus_timestamp = data.focus_timestamp
      end
    end
  end
end

local function refreshHyprlandState()
  if hyprRefreshInFlight then
    hyprRefreshPending = true
    return
  end
  hyprRefreshInFlight = true
  hyprRefreshPending = false

  noctalia.runAsync({ "hyprctl", "-j", "monitors" }, function(monRes)
    if type(monRes) == "table" and monRes.exitCode == 0 and type(monRes.stdout) == "string" then
      local monitors = noctalia.json.decode(monRes.stdout)
      if type(monitors) == "table" then
        local nextActive = {}
        local nextSpecial = {}
        for _, m in ipairs(monitors) do
          if type(m) == "table" and type(m.name) == "string" then
            if type(m.activeWorkspace) == "table" then
              nextActive[m.name] = m.activeWorkspace.id
            end
            if type(m.specialWorkspace) == "table" then
              nextSpecial[m.name] = m.specialWorkspace.id
            end
          end
        end
        hyprActiveWorkspaces = nextActive
        hyprSpecialWorkspaces = nextSpecial
      end
    end

    noctalia.runAsync({ "hyprctl", "-j", "clients" }, function(cliRes)
      if type(cliRes) == "table" and cliRes.exitCode == 0 and type(cliRes.stdout) == "string" then
        local clients = noctalia.json.decode(cliRes.stdout)
        if type(clients) == "table" then
          hyprClients = clients
        end
      end

      hyprRefreshInFlight = false
      reconcileAutoPause()
      if hyprRefreshPending then
        refreshHyprlandState()
      end
    end, 2500)
  end, 2500)
end

local HYPR_RELEVANT_EVENTS = {
  workspace = true,
  workspacev2 = true,
  focusedmon = true,
  focusedmonv2 = true,
  fullscreen = true,
  openwindow = true,
  closewindow = true,
  movewindow = true,
  movewindowv2 = true,
  changefloatingmode = true,
  monitoradded = true,
  monitorremoved = true,
  activespecial = true,
  activespecialv2 = true,
}

local function handleHyprlandEvent(event, data)
  if event == "reset" then
    hyprActiveWorkspaces = {}
    hyprSpecialWorkspaces = {}
    hyprClients = {}
    reconcileAutoPause()
    refreshHyprlandState()
    return
  end

  if event == "error" then
    noctalia.log("video-wallpaper: compositor stream error: " .. tostring(data))
    return
  end

  if HYPR_RELEVANT_EVENTS[event] then
    refreshHyprlandState()
  end
end

local function startCompositorAutoPause()
  if type(noctalia.compositor) ~= "table"
    or type(noctalia.compositor.name) ~= "function"
    or type(noctalia.compositor.subscribe) ~= "function" then
    return
  end

  compositorName = noctalia.compositor.name() or "unknown"
  if compositorName ~= "niri" and compositorName ~= "hyprland" then
    return
  end
  if compositorName == "hyprland" and not noctalia.commandExists("hyprctl") then
    return
  end

  compositorSubId = noctalia.compositor.subscribe({
    events = { "workspaces", "windows" },
  }, function(event, data)
    if compositorName == "niri" then
      handleNiriEvent(event, data)
    elseif compositorName == "hyprland" then
      handleHyprlandEvent(event, data)
    end
  end)

  if compositorSubId ~= nil then
    compositorAutoPauseActive = true
    if compositorName == "hyprland" then
      refreshHyprlandState()
    end
  else
    noctalia.log("video-wallpaper: failed to subscribe to '" .. tostring(compositorName) .. "' events; falling back to mpvpaper auto-pause")
  end
end

-- ==============================================================================
-- ── CORE ASSIGNMENT & STEPPING LOGIC ───────────────────────────────────────
-- ==============================================================================

local function snapshotAssignments()
  if next(assignments) == nil then return end
  lastAssignments = {}
  for k, v in pairs(assignments) do lastAssignments[k] = v end
end

local function clearVideo(connector)
  if type(connector) ~= "string" or connector == "" then return end

  snapshotAssignments()
  local path = assignments[connector]
  assignments[connector] = nil
  connectorState[connector] = nil
  switchSeq[connector] = (switchSeq[connector] or 0) + 1
  persist()

  killMpvpaper(connector, function()
    if path then
      extractStaticWallpaper(connector, path)
    else
      forEachOutput(connector, function(name) noctalia.setWallpaperEnabled(name, true) end)
    end
  end)

  publish()
end

local function setVideo(connector, path)
  if not available or type(connector) ~= "string" or connector == "" or type(path) ~= "string" or path == "" then return end

  -- Resolve overlaps: clear specific assignments when applying globally, and vice versa.
  if connector == "*" then
    for conn in pairs(assignments) do
      if conn ~= "*" then clearVideo(conn) end
    end
  else
    if assignments["*"] then clearVideo("*") end
  end

  local wasRunning = assignments[connector] ~= nil and not isPaused[connector]
  assignments[connector] = path
  local st = ensureConnectorState(connector, path)
  pushHistory(st, path)
  persist()

  if wasRunning then
    switchVideoInPlace(connector, path)
  else
    startMpvpaper(connector, path)
  end

  publish()
end

stepConnector = function(connector, direction)
  if not available or assignments[connector] == nil then return end

  local targetPath = direction >= 0 and pickNextPath(connector) or pickPrevPath(connector)
  if not targetPath then
    local st = connectorState[connector]
    if st then
      st.lastSwitchMs = noctalia.nowMs()
    end
    cancelEndTimer(connector)
    return
  end

  assignments[connector] = targetPath
  persist()

  if isPaused[connector] then
    startMpvpaper(connector, targetPath)
  else
    switchVideoInPlace(connector, targetPath)
  end

  publish()
end

local function stepTargets(connector, direction)
  if type(connector) == "string" and connector ~= "" then
    if assignments[connector] ~= nil then
      stepConnector(connector, direction)
    elseif connector ~= "*" and assignments["*"] ~= nil then
      stepConnector("*", direction)
    end
    return
  end

  local targets = {}
  for conn in pairs(assignments) do
    table.insert(targets, conn)
  end
  for _, conn in ipairs(targets) do
    stepConnector(conn, direction)
  end
end

local function probeAllForOnEnd()
  if slideshowTrigger ~= "on_end" then return end
  for connector in pairs(assignments) do
    probePlaybackState(connector)
  end
end

local function setSlideshowTrigger(trigger)
  local normalized = normalizeTrigger(trigger)
  local changed = normalized ~= slideshowTrigger

  if normalized == "interval" and slideshowIntervalSeconds <= 0 then
    slideshowIntervalSeconds = 60
    changed = true
  end

  slideshowTrigger = normalized
  if changed then
    persistPlaybackState()
    resetTimers(normalized == "on_end")
    probeAllForOnEnd()
  end
  publishPlaybackState()
end

local function setSlideshowInterval(seconds)
  local normalized = normalizeInterval(seconds)
  local nextTrigger = normalized > 0 and "interval" or "off"
  local changed = normalized ~= slideshowIntervalSeconds or nextTrigger ~= slideshowTrigger

  slideshowIntervalSeconds = normalized
  slideshowTrigger = nextTrigger
  if changed then
    persistPlaybackState()
    resetTimers(false)
  end
  publishPlaybackState()
end

local function setSlideshowBounds(minSeconds, maxSeconds, activateOnEnd)
  local nextMin, nextMax = normalizeBounds(minSeconds, maxSeconds)
  local nextTrigger = activateOnEnd and "on_end" or slideshowTrigger
  local changed = nextMin ~= slideshowMinIntervalSeconds
    or nextMax ~= slideshowMaxIntervalSeconds
    or nextTrigger ~= slideshowTrigger

  slideshowMinIntervalSeconds = nextMin
  slideshowMaxIntervalSeconds = nextMax
  slideshowTrigger = nextTrigger

  if changed then
    persistPlaybackState()
    cancelAllEndTimers()
    if slideshowTrigger == "on_end" then
      probeAllForOnEnd()
    end
  end
  publishPlaybackState()
end

local function setSlideshowMode(mode)
  local normalized = normalizeMode(mode)
  if normalized == slideshowMode then
    noctalia.state.set("slideshowMode", slideshowMode)
    return
  end
  slideshowMode = normalized
  persistPlaybackState()
  resetShuffleBags()
  noctalia.state.set("slideshowMode", slideshowMode)
end

-- ==============================================================================
-- ── LIFECYCLE ──────────────────────────────────────────────────────────────
-- ==============================================================================

local function presentOutputs()
  local present = {}
  for _, output in ipairs(noctalia.outputs()) do present[output.name] = true end
  return present
end

local function applyAll()
  for connector, path in pairs(assignments) do
    ensureConnectorState(connector, path)
    startMpvpaper(connector, path)
  end
end

-- Drives the slideshow timer (fixed interval or video-end with min/max bounds)
-- for every active, unpaused output, probes playback duration/position, and
-- retries pending auto-pause IPC updates.
function update()
  if not available then return end

  if compositorAutoPauseActive then
    for connector in pairs(assignments) do
      syncAutoPauseFor(connector)
    end
  end

  local now = noctalia.nowMs()
  local widgetBeat = tonumber(noctalia.state.get("widgetNeedsPlaybackAt")) or 0
  local widgetNeedsPlayback = (now - widgetBeat) < 45000

  for connector, path in pairs(assignments) do
    local st = ensureConnectorState(connector, path)
    if st.durationPath ~= path and durationCache[path] ~= nil then
      st.durationSec = durationCache[path]
      st.durationPath = path
      publishPlaybackInfo()
    end
    if not isPaused[connector] and not st.probeInFlight then
      if st.syncedPath ~= path and (st.probeAttempts or 0) < 6 then
        probePlaybackState(connector, false)
      elseif widgetNeedsPlayback and (now - (st.lastResyncMs or 0)) >= 30000 then
        probePlaybackState(connector, true)
      end
    end
  end

  if slideshowTrigger == "off" then return end

  local due = {}

  if slideshowTrigger == "interval" then
    if slideshowIntervalSeconds <= 0 then return end
    local intervalMs = slideshowIntervalSeconds * 1000
    for connector, path in pairs(assignments) do
      if not isEffectivelyPaused(connector) then
        local st = ensureConnectorState(connector, path)
        if now - st.lastSwitchMs >= intervalMs then
          table.insert(due, connector)
        end
      end
    end
  elseif slideshowTrigger == "on_end" then
    for connector, path in pairs(assignments) do
      if not isEffectivelyPaused(connector) then
        local st = ensureConnectorState(connector, path)
        local duration = st.durationPath == path and st.durationSec or nil
        local targetSec = computeOnEndTargetSeconds(
          duration,
          slideshowMinIntervalSeconds,
          slideshowMaxIntervalSeconds
        )
        if targetSec ~= nil and targetSec > 0 then
          local elapsedMs = now - st.lastSwitchMs
          local remainingMs = math.floor(targetSec * 1000) - elapsedMs
          if remainingMs <= 50 then
            table.insert(due, connector)
          elseif remainingMs <= 1250 then
            armPrecisionSwitch(connector, path, remainingMs)
          end
        end
      end
    end
  end

  for _, connector in ipairs(due) do
    stepConnector(connector, 1)
  end
end

function onOutputsChanged()
  if not available then return end
  local present = presentOutputs()

  local newMonitor = false
  for conn in pairs(present) do
    if not lastPresent[conn] then newMonitor = true end
  end

  if newMonitor and assignments["*"] then
    startMpvpaper("*", assignments["*"])
  end

  for connector, path in pairs(assignments) do
    if connector ~= "*" then
      if present[connector] and not lastPresent[connector] then
        startMpvpaper(connector, path)
      end
    end
  end

  lastPresent = present
  reconcileAutoPause()
end

function onExit(signal)
  if compositorSubId ~= nil and type(noctalia.compositor) == "table" and type(noctalia.compositor.unsubscribe) == "function" then
    noctalia.compositor.unsubscribe(compositorSubId)
    compositorSubId = nil
  end
  for connector in pairs(assignments) do
    killMpvpaper(connector, nil, signal)
  end
end

-- ==============================================================================
-- ── IPC (EXTERNAL & PANEL COMMANDS) ────────────────────────────────────────
-- ==============================================================================

function onIpc(event, payload)
  if event == "clear-all" then
    snapshotAssignments()
    for connector, path in pairs(assignments) do
      switchSeq[connector] = (switchSeq[connector] or 0) + 1
      killMpvpaper(connector, function()
        if path then
          extractStaticWallpaper(connector, path)
        else
          forEachOutput(connector, function(name) noctalia.setWallpaperEnabled(name, true) end)
        end
      end)
    end
    assignments = {}
    connectorState = {}
    persist()
    publish()

  elseif event == "clear" then
    clearVideo(payload)

  elseif event == "reapply" then
    if not available then
      noctalia.log("video-wallpaper: reapply requested but mpvpaper is not installed")
      return
    end
    if next(assignments) == nil then
      assignments = {}
      for k, v in pairs(lastAssignments) do assignments[k] = v end
      persist()
    end
    applyAll()
    publish()

  elseif event == "pause" or event == "freeze" then
    if type(payload) == "string" and payload ~= "" then
      freezeMpvpaper(payload)
    else
      for conn in pairs(assignments) do freezeMpvpaper(conn) end
    end
    publish()

  elseif event == "resume" or event == "thaw" then
    if type(payload) == "string" and payload ~= "" then
      thawMpvpaper(payload)
    else
      for conn in pairs(assignments) do thawMpvpaper(conn) end
    end
    publish()

  elseif event == "toggle" then
    if type(payload) == "string" and payload ~= "" then
      toggleMpvpaper(payload)
    else
      for conn in pairs(assignments) do toggleMpvpaper(conn) end
    end
    publish()

  elseif event == "next" or event == "skip" then
    stepTargets(payload, 1)

  elseif event == "prev" or event == "previous" then
    stepTargets(payload, -1)

  elseif event == "slideshow" then
    local raw = type(payload) == "string" and noctalia.string.trim(payload) or tostring(payload or "")
    if raw == "off" then
      setSlideshowTrigger("off")
      return
    end
    local onEndRest = raw:match("^on%-end%s*(.*)$") or raw:match("^on_end%s*(.*)$")
    if onEndRest ~= nil then
      local tokens = {}
      for tok in onEndRest:gmatch("%S+") do table.insert(tokens, tok) end
      if #tokens == 0 then
        setSlideshowTrigger("on_end")
      elseif #tokens == 1 then
        local minS = tonumber(tokens[1])
        if minS == nil then
          noctalia.log("video-wallpaper: invalid on-end min interval: " .. tostring(tokens[1]))
          return
        end
        setSlideshowBounds(minS, 0, true)
      else
        local minS = tonumber(tokens[1])
        local maxS = tonumber(tokens[2])
        if minS == nil or maxS == nil then
          noctalia.log("video-wallpaper: invalid on-end min/max intervals: " .. raw)
          return
        end
        setSlideshowBounds(minS, maxS, true)
      end
      return
    end

    local seconds = tonumber(raw)
    if seconds == nil then
      noctalia.log("video-wallpaper: invalid slideshow IPC payload (expected seconds, 'off', or 'on-end [min] [max]'): " .. raw)
      return
    end
    setSlideshowInterval(seconds)

  elseif event == "on-end" then
    local raw = type(payload) == "string" and noctalia.string.trim(payload) or ""
    onIpc("slideshow", raw ~= "" and ("on-end " .. raw) or "on-end")

  elseif event == "mode" then
    if payload == "toggle" then
      setSlideshowMode(slideshowMode == "shuffle" and "sequence" or "shuffle")
    elseif payload == "sequence" or payload == "shuffle" then
      setSlideshowMode(payload)
    else
      noctalia.log("video-wallpaper: invalid mode IPC payload (expected sequence|shuffle|toggle): " .. tostring(payload))
    end
  end
end

noctalia.state.watch("command", function(cmd)
  if type(cmd) ~= "table" then return end
  if cmd.action == "set" then setVideo(cmd.connector, cmd.path)
  elseif cmd.action == "clear" then clearVideo(cmd.connector)
  elseif cmd.action == "clear-all" then onIpc("clear-all", nil)
  elseif cmd.action == "freeze" then onIpc("freeze", cmd.connector)
  elseif cmd.action == "thaw" then onIpc("thaw", cmd.connector)
  elseif cmd.action == "toggle" then onIpc("toggle", cmd.connector)
  elseif cmd.action == "next" then stepTargets(cmd.connector, 1)
  elseif cmd.action == "prev" then stepTargets(cmd.connector, -1)
  elseif cmd.action == "set-trigger" then setSlideshowTrigger(cmd.trigger)
  elseif cmd.action == "set-interval" then setSlideshowInterval(cmd.interval)
  elseif cmd.action == "set-bounds" then setSlideshowBounds(cmd.minInterval, cmd.maxInterval, cmd.activateOnEnd)
  elseif cmd.action == "set-mode" then setSlideshowMode(cmd.mode) end
end)

-- ==============================================================================
-- ── BOOT ───────────────────────────────────────────────────────────────────
-- ==============================================================================

noctalia.mkdirAll(STATE_DIR)
noctalia.mkdirAll(RUNTIME_DIR)
loadAssignments()
loadPlaybackState()

available = noctalia.commandExists("mpvpaper")
if available then
  startCompositorAutoPause()
  lastMpvConfigSignature = mpvConfigSignature()
  prewarmThumbnails()
  probeAutoModeSupport(function()
    lastMpvConfigSignature = mpvConfigSignature()
    lastPresent = presentOutputs()
    applyAll()
  end)
else
  lastMpvConfigSignature = mpvConfigSignature()
  noctalia.notifyError("Video Wallpaper", "mpvpaper is not installed")
end

publish()
noctalia.state.set("configRevision", configRevision)
noctalia.state.set("thumbCacheRevision", thumbCacheRevision)

function onConfigChanged()
  resetShuffleBags()
  configRevision += 1
  noctalia.state.set("configRevision", configRevision)
  if available then
    prewarmThumbnails()
  end

  local sig = mpvConfigSignature()
  if sig ~= lastMpvConfigSignature then
    lastMpvConfigSignature = sig
    applyAll()
  else
    reconcileAutoPause()
  end
end
