# Changelog

All notable changes to **Zarp** are documented in this file.

## [0.4.13] - 2026-12-13

### Added
- **Three dark themes**: Obsidian (the default), Terracotta (warm, with the Claude accent) and Midnight (blue-black). `Ctrl + Shift + Y` (`Cmd + Y` on macOS) or the theme chip at the right of the status bar switches to the next one. The sidebar, the status bar and every open terminal change at once, and the choice is saved in `workspace.json`.

### Changed
- **Only Claude Code marks a tab working, done or unread.** A command that starts or ends no longer sets a state, a dot or an OS notification: before, a dev server showed as working for hours. Bells, desktop notifications and progress reports of other programs are ignored.

## [0.4.12] - 2026-12-10

### Fixed
- **Windows release stopped at start with `Illegal instruction`** on a CPU without AVX-512 (0.4.10 and 0.4.11). The release was built for the CPU of the build machine; it is now built for the baseline CPU.
- **Dragging a tab onto another group did nothing.** Drop it on a tab of that group and it joins the group, whatever its directory, and stays there after `cd` and after a restart. Drop it on the header of another group and its whole group moves there.

## [0.4.11] - 2026-12-10

No changes in the program. This release exists so that an installed 0.4.10 has a newer release to find, which is the first run of the update notice outside of a test.

## [0.4.10] - 2026-12-10

### Added
- **Update notice**: a release build asks GitHub for the latest release at start and once a day. The status bar shows `Update vX.Y.Z`; a click downloads the package to the Downloads folder, checks it against the release's `SHA256SUMS.txt` and shows it to you. Zarp installs nothing by itself, and the next start after you install deletes the downloaded package. `ZARP_NO_UPDATE_CHECK=1` turns the check off.
- The binary knows its version: the release workflow passes the tag at build time.

## [0.4.9] - 2026-12-10

### Added
- **Native image preview**: put the pointer on an `[Image #N]` that Claude Code printed and Zarp shows the picture by the pointer. The file is found and decoded on a worker thread; no plugin and no fullscreen interface needed.
- **Clearer tab states**: a turning ring while a tab works, a check mark when it is done, a pulsing exclamation mark when it waits for you, plus the state in words on the second line.
- **Accept the inline suggestion with `Tab`** (the right arrow still works at the end of the line).

### Changed
- **Scrolling follows the real wheel travel**: a trackpad and a mouse now move the same distance for the same travel. Before, every small trackpad event moved three lines.
- **Lower memory**: reader threads use a 1 MiB stack instead of 16 MiB (on Windows that was 16 MB of commit charge a pane), and the glyph atlas starts at 4 MB and grows only when it fills.
- **Less drawing when nobody looks**: a minimized window is not drawn, and a window without the keyboard draws every two seconds instead of every 0.4 s.
- Release binaries are built with `ReleaseSafe`.

### Fixed
- The group header in the sidebar follows `cd` into a repository inside the group's folder.
- Text selection no longer snaps to the top of the screen while Claude Code redraws.

### Security
- Program output can no longer forge the command that Zarp records in history or offers to relaunch: the shell integration signs it with a secret of the session.
- Control characters are removed from text that Zarp writes to the shell (paste, suggestions, palettes); a dropped file name reaches the shell as one literal argument.
- OSC 52 clipboard writes are limited to 1 MB and to the tab in front of the user, with the window in use.
- Kitty graphics are read inline only: program output cannot make Zarp read a local file.
- History skips commands that carry credentials; history and workspace files are readable by their owner only on macOS and Linux.
- PowerShell starts without `-ExecutionPolicy Bypass`; OSC 7 paths of another host are ignored.
- CI actions are pinned by commit and releases carry a build provenance attestation.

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
