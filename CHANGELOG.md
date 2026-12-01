# Changelog

All notable changes to **Zarp** are documented in this file.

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
