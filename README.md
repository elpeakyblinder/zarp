<p align="left">
  <img src="assets/zarp.svg" width="56" height="56" alt="Zarp icon" />
</p>

# Zarp

**Warp-inspired, ultra-lightweight terminal emulator written in Zig 0.17** — built for heavy multi-project workflows (**20+ concurrent tabs**, split panes, multiple repos, and AI coding agents like **Claude Code**).

[![CI](https://github.com/elpeakyblinder/zarp/actions/workflows/ci.yml/badge.svg)](https://github.com/elpeakyblinder/zarp/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig 0.17](https://img.shields.io/badge/zig-0.17.1-f7a41d.svg)](https://ziglang.org)
[![Website](https://img.shields.io/badge/web-zarp.guijosa.dev-111111.svg)](https://zarp.guijosa.dev)

Powered by **`libghostty-vt`**, GPU-rendered via **SDL3** (**Direct3D 12/11** on Windows, **Metal** on macOS Apple Silicon), with embedded **JetBrains Mono + Nerd Fonts Symbols** via FreeType. Single self-contained binary (`~9.5 MB`), zero runtime dependencies.

---

## Why Zarp?

Most modern terminals either feel heavy when you keep 20+ tabs open across multiple repositories, or drop your entire workspace layout when you close the window or reboot.

Zarp keeps the fast sidebar + split-pane UX while staying strictly native, flat, and lightweight:

- **Only-visible GPU architecture**: only the visible panes of the active tab hold a `ghostty_vt.RenderState`. All 19+ background tabs run VT parsing in memory with bounded scrollback (`2 MB` / `6,000` lines per pane) and **0% GPU work**.
- **Atomic crash-safe workspace persistence**: automatically saves groups, exact tab order, split layouts, pane weights, working directories (`cwd`), custom names, tags, and colors via atomic rename (`workspace.json.tmp` → `workspace.json` + `.bak`). Closing Zarp or rebooting never wipes your tabs.
- **Split panes per project**: `Ctrl + Space` splits left/right and `Ctrl + Shift + Space` splits top/bottom inside the same project directory, with draggable dividers, a clean `22px` header with `×` close button when split, and automatic pane close on `exit`.
- **Project Commands & Memory (`Ctrl + P` / `Cmd + P`)**:
  - Pin long project commands (e.g. `api :: uvicorn app.main:app --reload --port 8000`) per repository so they survive restarts, sync cleanly across Windows & macOS by project name, and rank **first** in live inline autocomplete (matching either command prefix or alias).
  - Zero-spawn auto-detection for Python `.venv` / FastAPI / Alembic / Django / Pytest, `package.json` scripts (npm, pnpm, yarn or bun, as the project uses), `deno.json` tasks, `build.zig`, Docker Compose, and repo `.zarp-commands`.
  - One-click **Python `.venv` status chip** in the bottom bar + **1-click relaunch (`Ctrl + Shift + R`)** of each pane's last primary command after restarts.
- **Three dark themes**: Obsidian (the default), Terracotta (warm, with the Claude accent) and Midnight (blue-black). `Ctrl + Shift + Y` or the theme chip at the right of the status bar switches to the next one: the sidebar, the status bar and every open terminal change at once, and the choice is saved in `workspace.json`.
- **Native background notifications & official Claude mark**:
  - Official terracotta Claude starburst icon in the sidebar & tooltip for Claude Code sessions, plus native OS desktop notifications (Windows Notification Center / macOS Notification Center + taskbar/Dock flash) when background Claude sessions finish.
- **Warp-style autocomplete + per-project history**:
  - Automatically persists commands per project in `history.tsv` and seeds on first launch from PowerShell (`ConsoleHost_history.txt`) or Zsh (`~/.zsh_history`).
  - **Context-aware `↑` / `↓`**: every new pane preloads recent commands from its folder and filters by prefix.
  - **Live inline ghost-text + compact dropdown**: ranks same-project commands (`proj`) first without interfering with TUI apps or Claude Code (`→` / `Alt + Enter` / click to accept, `Alt + ↑/↓` to pick, `Esc` to dismiss).
  - **Fuzzy history picker (`Ctrl + R` / `Cmd + R`)**: toggle `Tab` between `This project` and `All history`, `Enter` to run, `Shift + Enter` to insert.
- **High-density linear sidebar**:
  - Automatic project grouping with zero-spawn `.git/HEAD` branch reading (supports repos and worktrees without spawning `git`).
  - Drag-and-drop tab reordering. Tabs of one project (`shop/frontend` and `shop/backend`) can share a group; tabs of two projects can not. Drag a tab above its own group header, or to an empty place below the list, to take it out of its group.
  - Custom tags (`F3`), inline rename (`F2` / double-click), 7-color palette picker, instant filter (`Ctrl + K` / `Cmd + K`), and clamped scroll with a draggable `3px` scrollbar.
- **Pure terminal output + fast line editing**: zero decorative block cards; full `Ctrl + A` select-all, `Ctrl + Backspace` / `Ctrl + Delete` word deletion, `Ctrl + Shift + Backspace` / `Cmd + Backspace` clear-line.
- **First-class Claude Code & terminal image support**:
  - Smart clipboard image paste (`Ctrl + V` / `Alt + V` / `Ctrl + Shift + V` on Windows; `Cmd + V` / `Ctrl + V` on macOS) + Drag & Drop image paths.
  - Full SGR (`1000/1002/1003/1006`, and `1016` in pixels) mouse hover/click reporting (works seamlessly with `image-preview@better-claude`; hold `Shift` for native text selection).
  - Native image preview: put the pointer on an `[Image #N]` that Claude Code printed and Zarp shows the picture by the pointer, decoded on a worker thread. No plugin needed, and Claude Code's fullscreen interface is not needed either.
  - Native GPU **Kitty Graphics Protocol** + Unicode placeholders (`U+10EEEE`) and pixel-exact seamless **Unicode Block Elements (`U+2580..U+259F`)**.
- **Updates from the status bar**: a release build asks GitHub for the latest release at start and then every hour, so the notice appears while Zarp is open. `Update vX.Y.Z` downloads the new version next to the installed one while you work. `Install vX.Y.Z and restart` puts it in place, closes Zarp and opens it again with your tabs in their folders. Programs that run in the tabs end, so you choose when.
  - Zarp installs only a release that is signed with the key of the project (`src/release_key.pub`). When anything fails, the installed version stays.
  - When Zarp may not write in the folder where it is installed, it leaves the checked package in your Downloads folder for you to install.
  - Set `ZARP_NO_UPDATE_CHECK=1` to turn the check off; a build from source never checks.

---

## Installation

Zero configuration required — shell integration (Zsh on macOS via automatic `ZDOTDIR`, PowerShell on Windows) loads automatically out of the box without editing `~/.zshrc` or your PowerShell profile.

### One-Line Install

**macOS (Apple Silicon M1/M2/M3/M4):**
```bash
curl -fsSL https://raw.githubusercontent.com/elpeakyblinder/zarp/main/install.sh | bash
```

**Windows (`x86_64` PowerShell):**
```powershell
irm https://raw.githubusercontent.com/elpeakyblinder/zarp/main/install.ps1 | iex
```

### Manual Download

Download the latest binaries from [GitHub Releases](https://github.com/elpeakyblinder/zarp/releases) or [zarp.guijosa.dev](https://zarp.guijosa.dev):

- **macOS (`arm64`)**: `Zarp-macos-arm64.dmg` (drag to Applications) or `zarp-macos-arm64.tar.gz`.
- **Windows (`x86_64`)**: `zarp-windows-x86_64.zip` (`zarp.exe`).

### Build from Source

Requires **Zig 0.17.0+** (no Visual Studio, CMake, or Node.js needed).

```bash
zig build -Doptimize=ReleaseSafe
./zig-out/bin/zarp   # or .\zig-out\bin\zarp.exe on Windows
```

---

## Keyboard Shortcuts

| Action | Windows / Linux | macOS |
| :--- | :--- | :--- |
| Split pane (left / right) | `Ctrl + Space` | `Ctrl + Space` |
| Split pane (top / bottom) | `Ctrl + Shift + Space` | `Ctrl + Shift + Space` |
| Switch focus between split panes | `Alt + Arrows` or click | `Alt + Arrows` or click |
| Close individual split pane | Pane `×` button, `Ctrl + Shift + W`, or `exit` | Pane `×`, `Cmd + W`, or `exit` |
| New standalone group / console | Top `+` button or `Ctrl + Shift + T` | Top `+` button or `Cmd + T` |
| New tab inside same group | Group header `+` button | Group header `+` button |
| Project commands & memory palette | `Ctrl + P` (`Ctrl + S` pin, `Del` unpin) | `Cmd + P` (`Cmd + S` pin) |
| Fuzzy command history palette | `Ctrl + R` (`Ctrl + S` pin, `Tab` scope) | `Ctrl + R` / `Cmd + R` |
| Relaunch pane's saved last command | `Ctrl + Shift + R` or status bar chip | `Cmd + Shift + R` or chip |
| Accept inline autocomplete | `Tab`, `→` (at end), `Alt + Enter`, or click | `Tab`, `→`, `Alt + Enter`, or click |
| Pick inline suggestion | `Alt + ↑` / `Alt + ↓` (`Esc` hides) | `Alt + ↑` / `Alt + ↓` |
| Prefix / per-project history | `↑` / `↓` at prompt (`Tab` menu) | `↑` / `↓` at prompt |
| Search tabs | `Ctrl + Shift + F` / `Ctrl + K` | `Cmd + K` |
| Toggle sidebar | `Ctrl + Shift + B` | `Cmd + B` |
| Sidebar width | Drag its right edge (double-click resets width and size) | Same |
| Sidebar text size | `Ctrl + Mouse Wheel` over the sidebar | `Cmd + Wheel` over the sidebar |
| Next theme | `Ctrl + Shift + Y` or status bar chip | `Cmd + Y` or chip |
| Rename tab | `F2` or double-click | `F2` or double-click |
| Edit tab tag / label | `F3` or `#` on hover | `F3` or `#` |
| Pick color (group or tab) | Click color square or right-click tab | Same |
| Reorder tabs, join or leave a group | Drag and drop in sidebar | Drag and drop |
| Next / previous tab | `Ctrl + Tab` / `Ctrl + Shift + Tab` | Same |
| Jump to tab 1–9 | `Ctrl + 1..9` | `Cmd + 1..9` |
| Open URL / hyperlink | `Ctrl + Click` | `Cmd + Click` |
| Copy selection | `Ctrl + C` (with selection) / `Ctrl + Shift + C` | `Cmd + C` |
| Paste text or image (Claude Code) | `Ctrl + V` / `Ctrl + Shift + V` / right-click | `Cmd + V` / `Ctrl + V` |
| Delete word backward / forward | `Ctrl + Backspace` / `Ctrl + Delete` | `Ctrl/Opt + Backspace` / `Ctrl + Delete` |
| Clear entire line | `Ctrl + Shift + Backspace` (or `Ctrl + A` → `Backspace`) | `Cmd + Backspace` / `Ctrl + U` |
| Font zoom | `Ctrl + Mouse Wheel` or `Ctrl + =` / `-` / `0` | `Cmd + Wheel` or `Cmd + =` / `-` / `0` |
| Scrollback | Mouse wheel or `Shift + PgUp/PgDn` | Trackpad/wheel or `Shift + PgUp/PgDn` |

---

## Contributing & Governance

- Contributions are welcome — read [CONTRIBUTING.md](CONTRIBUTING.md) for architecture notes, build steps, and PR guidelines.
- Security issues should be reported privately via [SECURITY.md](SECURITY.md).
- Community interactions follow our [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
- Release history lives in [CHANGELOG.md](CHANGELOG.md).

## License

Released under the [MIT License](LICENSE) © 2026 Carlos Guijosa.
