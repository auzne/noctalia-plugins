# noctalia-plugins

A collection of plugins for [Noctalia](https://noctalia.dev) v5.

## Plugins

| Plugin | ID | Description | Requirements |
| --- | --- | --- | --- |
| [**Auto Move**](auto-move/README.md) | `auzne/auto-move` | Watches compositor window events and automatically moves newly opened windows to configured workspaces (niri & Hyprland). | Noctalia v5.6.0+ (`plugin_api = 54`), `niri` or `hyprctl` |
| [**Video Wallpaper**](video-wallpaper/README.md) | `auzne/video-wallpaper` | Fork of `noctalia/mpvpaper` with sequence/shuffle playback, skip/previous IPC switching, seconds-based intervals, and multiple video directories. | Noctalia `plugin_api >= 43`, `mpvpaper`, `mpv` |

See each plugin's README for detailed configuration, settings, and IPC commands.

## Installation

### Option 1: Add as a Git plugin source (recommended)

```bash
noctalia msg plugins source add auzne git https://github.com/auzne/noctalia-plugins.git
```

To pull updates later:

```bash
noctalia msg plugins update auzne
```

### Option 2: Add a local clone as a path source

```bash
git clone https://github.com/auzne/noctalia-plugins.git
noctalia msg plugins source add auzne-dev path /path/to/noctalia-plugins
```

### Option 3: Symlink individual plugins

```bash
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
ln -s /path/to/noctalia-plugins/<plugin> "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/<plugin>"
```

### Enable a plugin

Enable any installed plugin in **Settings → Plugins**, or via CLI:

```bash
noctalia msg plugins enable auzne/auto-move
noctalia msg plugins enable auzne/video-wallpaper
```

## Development

Validate all plugin manifests and settings references offline from the repository root:

```bash
noctalia plugins lint .
```

## License

This repository is licensed under the [GNU General Public License v3.0](LICENSE).
