# Auto Move

A lightweight [Noctalia](https://noctalia.dev) v5 plugin that watches compositor window events and automatically moves newly opened windows to configured workspaces.

## Features

- Event-driven background service using `noctalia.compositor.subscribe` (no polling).
- Supports **niri** and **Hyprland**.
- Leaves windows that were already open untouched and never yanks a window back if you move it manually later.
- Configurable directly in **Settings → Plugins → Auto Move**:
  - **Enabled** — Pause or resume automatic moves.
  - **Window rules** — Map `app_id` / window class to a target workspace index or name (e.g. `firefox` → `2`, `spotify` → `music`).
  - **Default workspace** — Optional fallback workspace for newly opened windows that don't match any rule (leave empty to only move matched windows).
  - **Match mode** — `Contains (case-insensitive)` (default), `Exact match (case-insensitive)`, or `Luau pattern`.
  - **Follow moved window** — Optionally switch focus to the target workspace when a window is moved.
  - **Notify on move** — Optionally show a toast notification when a window is moved.

## Requirements

- Noctalia **v5.6.0+** (`plugin_api = 54`)
- **niri** (`niri` CLI on `PATH`) or **Hyprland** (`hyprctl` CLI on `PATH`)

## Local Installation

### Option 1: Symlink into Noctalia's local plugins directory

```bash
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
ln -s <path-to>/noctalia-plugins/auto-move "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/auto-move"
```

### Option 2: Register as a local path source

```bash
noctalia msg plugins source add dev path <path-to>/noctalia-plugins
```

### Enable and configure

Enable **Auto Move** in **Settings → Plugins** (or via CLI):

```bash
noctalia msg plugins enable auzne/auto-move
```

Then open **Settings → Plugins → Auto Move** (or run `noctalia msg settings-open-plugin auzne/auto-move`) and add your window rules, for example:

| Key (`app_id` / class) | Value (workspace index or name) |
| --- | --- |
| `firefox` | `2` |
| `discord` | `4` |
| `spotify` | `music` |

## Validation

Validate the manifest and settings references offline with:

```bash
noctalia plugins lint .
```
