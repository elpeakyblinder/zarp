# Changelog

All notable changes to **Zarp** are documented in this file.

## [0.4.0] - 2026-12-02

### Added
- **Project Commands & Memory Palette (`Ctrl + P` / `Cmd + P`)**:
  - Pin long commands per repository (`alias :: command` or `Ctrl + S` directly from `Ctrl + R` history), persisted atomically in `commands.tsv` and prioritized first in live inline autocomplete.
  - Zero-spawn project auto-detection for Python `.venv` / FastAPI (`uvicorn`) / Alembic / Django / Pytest, `package.json` (`pnpm`) scripts, `deno.json` tasks, `build.zig`, Docker Compose, and `.zarp-commands`.
- **Python `.venv` status bar indicator & 1-click activator**: detects `.venv`/`venv` per project, shows active `venv:<name>` state via silent shell telemetry, and activates with one click (PowerShell on Windows, Zsh on macOS).
- **1-click Relaunch (`Ctrl + Shift + R` / status bar chip)**: persists each pane's last primary command in `workspace.json` so dev servers (`uvicorn`, `pnpm dev`, `deno task dev`, `claude`) can be relaunched in one click after restarting.
- **Official Claude starburst icon** embedded in the binary (`assets/claude.png`) for Claude Code tabs in the sidebar and hover cards.
- **Native cross-platform background notifications** (`src/notify.zig`): Windows `Shell_NotifyIconW` + taskbar flash and macOS Notification Center + Dock bounce when background Claude sessions or long commands finish.
- **Interactive URL opening (`Ctrl + Click` / `Cmd + Click`)** with pointer cursor, cobalt underline, and hover preview for `http/https/www/localhost:port` and OSC 8 hyperlinks.
- **Ergonomic copy, paste, zoom & smart grouping**: `Ctrl + Mouse Wheel` font zoom, smart `Ctrl + C` (copies selection when highlighted, `^C` otherwise), full `Ctrl + V` (text + images), and automatic tab re-grouping on `cd`.

## [0.3.0] - 2026-12-01

### Added
- **Warp-style command autocomplete & per-project history** (`src/history.zig`, `history.tsv`):
  - Automatically seeds from existing PowerShell (`ConsoleHost_history.txt`) or Zsh (`~/.zsh_history`) history on first run.
  - Inline muted ghost-text completion + compact dropdown prioritizing commands from the active project (`RightArrow`/`Alt+Enter`/click accept, `Alt+Up/Down` cycle, `Esc` hide).
  - Interactive **`Ctrl+R` / `Cmd+R` fuzzy history palette** with `Tab` scope toggle (`This project` vs `All history`), `Enter` to run, `Shift+Enter` to insert.
  - Per-project Up-Arrow history pre-seeding and prefix-filtered `Up`/`Down` search in `zarp.ps1` and `zarp.zsh`.
- **Split-pane management**:
  - `Ctrl+Space` (horizontal) and `Ctrl+Shift+Space` (vertical) split panes within the same project group and directory.
  - Minimalist `22px` flat header bar with `×` close button per split pane (shown only when split), plus automatic pane closure on shell `exit`.
  - Draggable split dividers and `Alt+Arrows` focus switching.
- **Atomic workspace persistence**:
  - Crash-safe atomic saves (`workspace.json.tmp` → `workspace.json` + `.bak`) preserving groups, exact tab order, splits, pane weights, directories, custom names, tags, and colors.
- **High-density linear sidebar**:
  - Project grouping with zero-spawn `.git/HEAD` branch detection (including worktrees).
  - Drag-and-drop tab reordering across and within groups.
  - Custom tab tags (`F3`), inline rename (`F2` / double-click), and 7-color swatch picker for groups and tabs.
  - Clamped scroll with clipped hitboxes and draggable `3px` scrollbar thumb.
- **Claude Code & terminal image compatibility**:
  - Smart clipboard image paste (`Ctrl+V` / `Alt+V` / `Cmd+V`) and Drag & Drop file paths.
  - Full SGR (`1000/1002/1003/1006`) mouse hover/click reporting.
  - Native GPU Kitty Graphics Protocol + Unicode placeholders (`U+10EEEE`) and seamless pixel-exact Unicode Block Elements (`U+2580..U+259F`).
- **Minimalist flat `Z.` icon** embedded in Windows EXE resources and SDL3 window.
