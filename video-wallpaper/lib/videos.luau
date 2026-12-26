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
