# Video Wallpaper

Fork of the official Noctalia [`mpvpaper`](https://github.com/noctalia-dev/official-plugins/tree/main/mpvpaper) plugin with enhanced playlist, playback, and picker controls.

## Improvements over upstream

- **Sequence & Shuffle modes**: Switch between deterministic sequence playback and no-repeat Fisher-Yates shuffle with real navigation history.
- **Interval & On-Video-End auto-change**: Switch wallpapers on a fixed seconds interval or automatically when each video finishes, with optional **Min (s)** (loop short videos until at least min) and **Max (s)** (cap long videos at max) bounds.
- **Skip & Previous controls**: Step forward or backward across all configured video directories with seamless in-place switching over mpv's JSON IPC socket (works even when auto-advance is off).
- **Direct Settings button**: Open the plugin's settings page right from the picker header.
- **Full-list toggle**: Switch between paginated pages (24 per page) and a single scrollable list showing every video at once (persisted across sessions).
- **Pre-scaled thumbnail cache**: Generates and caches lightweight `428×240` JPEG thumbnails in `~/.cache/noctalia/video-wallpaper/thumbs` (pre-warmed in the background by the service) so opening the picker is instant without re-decoding full-resolution frames.
- **Workspace-aware auto-pause**: Checks only the currently active workspace per output on Niri and Hyprland (via `noctalia.compositor.subscribe`) so maximized or fullscreen windows on background workspaces do not pause playback elsewhere; falls back to `mpvpaper --auto-pause` on other compositors.
- **Multiple video directories**: Configure a list of folders in plugin settings (`video_directories`) instead of a single folder.
- **Context menus & Open File Location**: Right-click any video title in the picker (or right-click the bar widget) to open a context menu with **Open File Location** (reveals the file in your file manager), **Copy File Path**, and quick playback controls.
- **Expandable bar widget**: Optionally expand the bar widget to display the current video's filename, live playback timestamp/total (elapsed/total, elapsed, remaining, or total duration), and pause indicator, plus a rich status tooltip.

## Plugin

| Field | Value |
| --- | --- |
| ID | `auzne/video-wallpaper` |
| Entries | Service: `service`; Panels: `picker`, `menu`; Bar widget: `video-wallpaper`; Shortcut: `shortcut` |

## Requirements

- Noctalia plugin API 43 or newer.
- `mpvpaper` and `mpv` on `PATH`.
- `python3` (or `socat`) on `PATH` for instant, flicker-free switching over mpv's JSON IPC socket (automatically falls back to relaunching `mpvpaper` if neither is available).
- `ffmpeg` on `PATH` for static fallback frame extraction (optional when `extract_last_frame` is disabled).

## Local Installation

### Option 1: Symlink into Noctalia's local plugins directory

```bash
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
ln -s <path-to>/noctalia-plugins/video-wallpaper "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/video-wallpaper"
```

### Option 2: Register as a local path source

```bash
noctalia msg plugins source add dev path <path-to>/noctalia-plugins
```

### Enable and configure

Enable **Video Wallpaper** (`auzne/video-wallpaper`) in **Settings → Plugins** (or via CLI):

```bash
noctalia msg plugins enable auzne/video-wallpaper
```

Then open **Settings → Plugins → Video Wallpaper** (or run `noctalia msg settings-open-plugin auzne/video-wallpaper`).

## IPC Commands

Replace `[connector]` with your display name (e.g. `DP-1`), or omit it to target all active outputs:

- `noctalia msg plugin auzne/video-wallpaper:service all next [connector]` — Skip to the next video (sequence or shuffle).
- `noctalia msg plugin auzne/video-wallpaper:service all prev [connector]` — Go to the previous video (walks back through shuffle history in shuffle mode).
- `noctalia msg plugin auzne/video-wallpaper:service all mode <sequence|shuffle|toggle>` — Set or toggle playback order.
- `noctalia msg plugin auzne/video-wallpaper:service all slideshow <seconds|off>` — Set fixed auto-advance interval in seconds (`0` or `off` disables auto-advance).
- `noctalia msg plugin auzne/video-wallpaper:service all slideshow on-end [min] [max]` — Advance when each video ends, optionally looping short videos until `min` seconds and capping long videos at `max` seconds (`0` = no limit).
- `noctalia msg plugin auzne/video-wallpaper:service all pause [connector]` — Pause playback.
- `noctalia msg plugin auzne/video-wallpaper:service all resume [connector]` — Resume playback.
- `noctalia msg plugin auzne/video-wallpaper:service all toggle [connector]` — Toggle pause/resume.
- `noctalia msg plugin auzne/video-wallpaper:service all clear <connector>` — Stop video wallpaper on one output.
- `noctalia msg plugin auzne/video-wallpaper:service all clear-all` — Stop all active video wallpapers.
- `noctalia msg plugin auzne/video-wallpaper:service all reapply` — Re-apply the last active wallpaper set.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `video_directories` | `string_list` | `["~/Videos"]` | Folders scanned for wallpaper videos (`mp4`, `webm`, `mkv`, `mov`, `gif`). Defaults to `~/Videos` when empty. |
| `mute` | `bool` | `true` | Starts video wallpapers muted. |
| `hardware_decode` | `bool` | `true` | Uses `mpv` hardware decoding (`hwdec=auto`). |
| `auto_pause` | `select` | `"full"` | Automatically pauses playback while a window covers the active workspace (`off`, `max`, or `full`). Workspace-aware on Niri and Hyprland; falls back to `mpvpaper --auto-pause` on other compositors. |
| `mpv_options` | `string` | *(empty)* | Additional space-separated `mpv` options forwarded via `-o`. |
| `run_as_systemd` | `bool` | `false` | Runs instances inside systemd transient scopes (`systemd-run`) for resource control. |
| `extract_last_frame` | `bool` | `true` | Extracts a static frame to use as a fallback wallpaper when stopped. |
| `cpu_quota` | `int` | `0` | Systemd `CPUQuota=` limit in percent (requires `run_as_systemd`). |
| `allowed_cpus` | `string` | *(empty)* | Systemd `AllowedCPUs=` mask (requires `run_as_systemd`). |
| `memory_max` | `string` | *(empty)* | Systemd `MemoryMax=` limit (requires `run_as_systemd`). |
| `cpu_weight` | `int` | `0` | Systemd `CPUWeight=` priority (requires `run_as_systemd`). |
| `nice` | `int` | `0` | Process `nice` priority level (requires `run_as_systemd`). |
| `glyph` | `glyph` | `"movie"` | Bar widget icon. |
| `expandable` | `bool` | `false` | Expands the bar widget to show current video info alongside the icon. |
| `show_filename` | `bool` | `true` | Shows the playing video's filename when expanded. |
| `show_extension` | `bool` | `false` | Includes the file extension in the displayed filename. |
| `max_filename_length` | `int` | `24` | Maximum characters for the filename before truncating with `…` (`0` = unlimited). |
| `timestamp_format` | `select` | `"elapsed_total"` | Playback timestamp format (`none`, `elapsed_total`, `elapsed`, `remaining`, `total`). |
| `show_pause_indicator` | `bool` | `true` | Prefixes the expanded label with a pause indicator while paused. |
| `hide_when_idle` | `bool` | `true` | Collapses back to icon-only when no video is playing. |

## Validation

Validate the manifest and settings references offline with:

```bash
noctalia plugins lint .
```
