--!nonstrict
-- Shared helpers for video discovery, path handling, and cache naming.

local M = {}

M.PLUGIN_ID = "auzne/video-wallpaper"
M.VIDEO_EXTENSIONS = { mp4 = true, webm = true, mkv = true, mov = true, gif = true }

local HOME = noctalia.getenv("HOME") or "/tmp"
M.CACHE_DIR = (noctalia.getenv("XDG_CACHE_HOME") or (HOME .. "/.cache")) .. "/noctalia/video-wallpaper"
M.THUMB_DIR = M.CACHE_DIR .. "/thumbs"
M.THUMB_WIDTH = 428
M.THUMB_HEIGHT = 240
M.STATE_DIR = (noctalia.getenv("XDG_STATE_HOME") or (HOME .. "/.local/state")) .. "/noctalia/video-wallpaper"

-- Safely quotes strings for /bin/sh execution.
function M.shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.extensionOf(name)
  local ext = tostring(name):match("%.([%a%d]+)$")
  return ext and ext:lower() or ""
end

function M.baseName(path)
  if type(path) ~= "string" or path == "" then return "" end
  local trimmed = path:gsub("/+$", "")
  return trimmed:match("([^/]+)$") or trimmed
end

function M.stemName(path)
  local name = M.baseName(path)
  if name == "" then return "" end
  local stem = name:match("^(.+)%.[%a%d]+$")
  return (stem and stem ~= "") and stem or name
end

function M.parentDir(path)
  if type(path) ~= "string" or path == "" then return nil end
  local trimmed = path:gsub("/+$", "")
  local dir = trimmed:match("^(.*)/[^/]+$")
  if dir == "" then return "/" end
  return dir
end

-- UTF-8 safe truncation with an ellipsis suffix. maxChars <= 0 disables truncation.
function M.truncateUtf8(text, maxChars)
  local s = tostring(text or "")
  if type(maxChars) ~= "number" or maxChars <= 0 then
    return s
  end
  local limit = math.floor(maxChars)
  if limit <= 1 then
    return s
  end
  local len = utf8 and utf8.len and utf8.len(s) or #s
  if not len or len <= limit then
    return s
  end
  if utf8 and utf8.offset then
    local byteEnd = utf8.offset(s, limit)
    if byteEnd and byteEnd > 1 then
      return s:sub(1, byteEnd - 1) .. "…"
    end
  end
  return s:sub(1, limit - 1) .. "…"
end

-- Formats a non-negative duration in seconds as M:SS or H:MM:SS.
function M.formatTime(seconds)
  if type(seconds) ~= "number" or seconds ~= seconds or seconds < 0 then
    return nil
  end
  local total = math.floor(seconds + 0.0001)
  local hours = math.floor(total / 3600)
  local mins = math.floor((total % 3600) / 60)
  local secs = total % 60
  if hours > 0 then
    return string.format("%d:%02d:%02d", hours, mins, secs)
  end
  return string.format("%d:%02d", mins, secs)
end

local function fileUriFor(path)
  local encoded = tostring(path):gsub("([^%w%-%.%_%~/])", function(c)
    return string.format("%%%02X", string.byte(c))
  end)
  return "file://" .. encoded
end

-- Reveals a file in the system file manager (selecting it when supported),
-- falling back to opening its parent folder.
function M.revealInFileManager(path)
  if type(path) ~= "string" or path == "" then return false end

  if type(noctalia.revealPath) == "function" then
    local ok = noctalia.revealPath(path)
    if ok ~= false then
      return true
    end
  end

  local dir = M.parentDir(path)
  local qUri = M.shellQuote(fileUriFor(path))
  local qDir = M.shellQuote(dir or path)
  local cmd = "(dbus-send --session --dest=org.freedesktop.FileManager1 --type=method_call " ..
    "/org/freedesktop/FileManager1 org.freedesktop.FileManager1.ShowItems " ..
    "array:string:" .. qUri .. " string:'' >/dev/null 2>&1 || " ..
    "xdg-open " .. qDir .. " >/dev/null 2>&1) &"
  noctalia.runAsync(cmd)
  return true
end

function M.copyToClipboard(text)
  if type(text) ~= "string" or text == "" then return false end
  if type(noctalia.copyToClipboard) == "function" then
    noctalia.copyToClipboard(text, "text/plain")
    return true
  end
  if noctalia.commandExists("wl-copy") then
    noctalia.runAsync("printf '%s' " .. M.shellQuote(text) .. " | wl-copy")
    return true
  end
  return false
end

-- Resolves the active playback snapshot for a given output connector.
-- Falls back from the specific output -> "*" -> first active connector.
function M.resolvePlaybackEntry(playbackInfo, assignments, pausedMap, outputName)
  local info = type(playbackInfo) == "table" and playbackInfo or {}
  local assign = type(assignments) == "table" and assignments or {}
  local paused = type(pausedMap) == "table" and pausedMap or {}

  local connector = nil
  if type(outputName) == "string" and outputName ~= "" then
    if info[outputName] ~= nil or assign[outputName] ~= nil then
      connector = outputName
    elseif info["*"] ~= nil or assign["*"] ~= nil then
      connector = "*"
    end
  end

  if connector == nil then
    if info["*"] ~= nil or assign["*"] ~= nil then
      connector = "*"
    else
      for conn, path in pairs(assign) do
        if type(path) == "string" and path ~= "" then
          connector = conn
          break
        end
      end
      if connector == nil then
        for conn in pairs(info) do
          connector = conn
          break
        end
      end
    end
  end

  if connector == nil then
    return nil, nil
  end

  local entry = info[connector]
  if type(entry) == "table" and type(entry.path) == "string" and entry.path ~= "" then
    return connector, entry
  end

  local path = assign[connector]
  if type(path) == "string" and path ~= "" then
    return connector, {
      path = path,
      paused = paused[connector] == true,
      manualPaused = paused[connector] == true,
      autoPaused = false,
    }
  end

  return nil, nil
end

-- Computes current playback elapsed seconds (wrapping over duration for looped
-- wallpapers) and total duration from a playbackInfo snapshot.
function M.computePlaybackPosition(entry, nowMs)
  if type(entry) ~= "table" then
    return nil, nil
  end

  local duration = (type(entry.duration) == "number" and entry.duration > 0) and entry.duration or nil
  local anchorMs = type(entry.anchorMs) == "number" and entry.anchorMs or nil
  if anchorMs == nil then
    return nil, duration
  end

  local refMs = nowMs
  if entry.paused == true and type(entry.pausedAtMs) == "number" then
    refMs = entry.pausedAtMs
  end

  local elapsed = math.max(0, (refMs - anchorMs) / 1000)
  if duration ~= nil then
    elapsed = elapsed % duration
  end

  return elapsed, duration
end

function M.cachePath(path)
  return M.CACHE_DIR .. "/" .. tostring(path):gsub("[^%w]", "_") .. ".jpg"
end

function M.thumbFileName(path)
  return tostring(path):gsub("[^%w]", "_") .. ".jpg"
end

function M.thumbPath(path)
  return M.THUMB_DIR .. "/" .. M.thumbFileName(path)
end

-- Returns a lookup set of cached thumbnail filenames via a single listDir call.
function M.cachedThumbSet()
  local entries = noctalia.listDir(M.THUMB_DIR)
  local set = {}
  if type(entries) == "table" then
    for _, name in ipairs(entries) do
      set[name] = true
    end
  end
  return set
end

-- Builds a shell command that generates a downscaled, cropped 16:9 JPEG
-- thumbnail and moves it atomically into destPath.
function M.thumbCommand(videoPath, destPath, hasFfmpeg, tempTag, lowPriority)
  local tag = tostring(tempTag or "t")
  local vf = string.format(
    "scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d",
    M.THUMB_WIDTH,
    M.THUMB_HEIGHT,
    M.THUMB_WIDTH,
    M.THUMB_HEIGHT
  )
  local prefix = lowPriority and "nice -n 19 " or ""

  if hasFfmpeg then
    local ffVf = vf .. ",format=yuv420p"
    local tmp = destPath .. ".tmp." .. tag .. ".jpg"
    local qTmp = M.shellQuote(tmp)
    local qDest = M.shellQuote(destPath)
    local qVideo = M.shellQuote(videoPath)
    local qVf = M.shellQuote(ffVf)
    local ffBase = prefix .. "ffmpeg -y -nostdin -loglevel error "
    local ffOut = " -frames:v 1 -vf " .. qVf .. " -color_range pc -strict unofficial -update 1 -q:v 4 " .. qTmp

    local attempts = {}
    local fullCache = M.cachePath(videoPath)
    if noctalia.fileExists(fullCache) then
      table.insert(attempts, "{ " .. ffBase .. "-i " .. M.shellQuote(fullCache) .. ffOut .. " && test -s " .. qTmp .. "; }")
    end
    table.insert(attempts, "{ " .. ffBase .. "-ss 1 -i " .. qVideo .. ffOut .. " && test -s " .. qTmp .. "; }")
    table.insert(attempts, "{ " .. ffBase .. "-i " .. qVideo .. ffOut .. " && test -s " .. qTmp .. "; }")

    return "{ " .. table.concat(attempts, " || ") .. "; } && mv -f " .. qTmp .. " " .. qDest .. " || rm -f " .. qTmp
  end

  local tmpdir = destPath .. ".d." .. tag
  local qTmpdir = M.shellQuote(tmpdir)
  local qOut = M.shellQuote(tmpdir .. "/00000001.jpg")
  return "mkdir -p " .. qTmpdir ..
    " && " .. prefix .. "mpv " .. M.shellQuote(videoPath) ..
    " --no-config --no-terminal --really-quiet --frames=1 --start=10% --no-audio" ..
    " --vf=" .. M.shellQuote(vf) ..
    " --vo=image --vo-image-format=jpg --vo-image-jpeg-quality=82 --vo-image-outdir=" .. qTmpdir ..
    " && test -s " .. qOut ..
    " && mv -f " .. qOut .. " " .. M.shellQuote(destPath) ..
    "; rm -rf " .. qTmpdir
end

local function normalizeDir(raw)
  if type(raw) ~= "string" then return nil end
  local trimmed = noctalia.string.trim(raw)
  if trimmed == "" then return nil end
  local expanded = noctalia.expandPath(trimmed)
  if #expanded > 1 then
    expanded = expanded:gsub("/+$", "")
  end
  if expanded == "" then return nil end
  return expanded
end

-- Returns the deduplicated list of configured video directories.
-- Falls back to ~/Videos when no valid directories are configured.
function M.configuredDirectories()
  local raw = noctalia.getConfig("video_directories")
  local dirs = {}
  local seen = {}

  local function add(entry)
    local dir = normalizeDir(entry)
    if dir and not seen[dir] then
      seen[dir] = true
      table.insert(dirs, dir)
    end
  end

  if type(raw) == "table" then
    for _, entry in ipairs(raw) do
      add(entry)
    end
  elseif type(raw) == "string" then
    add(raw)
  end

  if #dirs == 0 then
    add(HOME .. "/Videos")
  end

  return dirs
end

-- Scans every configured directory for supported video files.
-- Returns (videos, dirs) where each video is { path, name, dir, ext }.
function M.collectVideos()
  local dirs = M.configuredDirectories()
  local videos = {}
  local seenPaths = {}

  for _, dir in ipairs(dirs) do
    local entries = noctalia.listDir(dir)
    if type(entries) == "table" then
      local prefix = dir == "/" and "/" or (dir .. "/")
      for _, name in ipairs(entries) do
        local ext = M.extensionOf(name)
        if M.VIDEO_EXTENSIONS[ext] then
          local fullPath = prefix .. name
          if not seenPaths[fullPath] then
            seenPaths[fullPath] = true
            table.insert(videos, {
              path = fullPath,
              name = name,
              dir = dir,
              ext = ext,
            })
          end
        end
      end
    end
  end

  table.sort(videos, function(a, b)
    local al = a.name:lower()
    local bl = b.name:lower()
    if al ~= bl then return al < bl end
    if a.name ~= b.name then return a.name < b.name end
    return a.path < b.path
  end)

  return videos, dirs
end

-- Returns a plain array of video paths in deterministic catalog order.
function M.collectVideoPaths()
  local videos = M.collectVideos()
  local paths = {}
  for i, video in ipairs(videos) do
    paths[i] = video.path
  end
  return paths
end

return M
