# Changelog

All notable changes to **Zarp** are documented in this file.

## [Unreleased]

### Added
- **The sidebar can be resized.** Drag its right edge to change the width, and use `Ctrl` + mouse wheel (`Cmd` on macOS) over it to change the size of its text and rows. A double click on the edge resets both. The sizes are saved with the tabs.

## [0.4.16] - 2026-12-28

From this version on, Zarp installs its updates by itself. This one still has to be installed by hand.

### Added
- **Updates install from the status bar, on Windows and macOS.** `Update vX.Y.Z` downloads and checks the new version while you work. `Install vX.Y.Z and restart` puts it in place, closes Zarp and opens it again with your tabs in their folders. There is no package to unpack or to drag. Programs that run in the tabs end, so you choose when.
- Zarp installs only a release that is signed with the key of the project, and that key is not on GitHub. When anything fails, the installed version stays. When Zarp may not write in the folder where it is installed, it leaves the checked package in Downloads.
- `zarp --version` prints the version.

### Changed
- The notice of a new version appears while Zarp is open. Zarp asks GitHub at start and then every hour, not once a day.
- The update button comes right after the branch in the status bar, so a narrow window no longer hides it.

### Fixed
- **A Zarp opened from PowerShell 7 no longer shows an error in its tabs.** They got the module folders of PowerShell 7, which Windows PowerShell cannot load: `Get-ExecutionPolicy` failed, and with the `Restricted` policy of Windows `npm` and `pnpm` stayed blocked. The same happened when the installer ran in PowerShell 7, because it opens Zarp.

## [0.4.15] - 2026-12-28

### Fixed
- **Selecting text in Claude Code near an `[Image #N]` no longer copies everything from the top of the view.** The `image-preview` plugin makes Claude Code ask for the pointer in pixels there (mode 1016). Zarp said that it could do that and still sent rows and columns, so every press landed at the top left. It now sends pixels.
- **A selection that starts right after a scroll no longer takes in all the text that went by.** Claude Code draws a scroll over several frames, and a press in the middle went away with its text. Zarp now holds the press until the view stands still: usually for less than a fifth of a second, and never for more than three seconds after the last step of the wheel. On Windows and Linux it waits 0.4 seconds after the last movement.

## [0.4.14] - 2026-12-22

### Added
- **Color emoji on macOS**, in the terminal, the sidebar and the titles: flags, skin tones and joined emoji too. Windows and Linux use the emoji font of the system when Zarp can read it.
- **The kitty keyboard protocol**, focus reports (mode 1004), size reports (mode 2048) and synchronized output (mode 2026) for the programs that ask for them.
- The mouse wheel scrolls full-screen programs without mouse support, such as `less` and `man`.
- Curly, dotted, dashed and double underlines, with their own color.

### Changed
- **Tabs share a group only when they are in the same project.** `shop/frontend` and `shop/backend` can share one; two projects in the same projects folder can not. Drag a tab above the header of its own group, or below the list, to take it out. The dragged row says "join group" or "take out". A tab that was stuck in the group of another project comes out the same way.
- A second Zarp that runs at the same time does not restore the tabs and does not save its own, so it no longer overwrites those of the first.
- zsh uses your own history file again. macOS made Zarp keep a separate one: its commands are added to yours once, after a backup in `~/.config/zarp/zsh/`.
- Zarp no longer loads `.zshrc` again by itself. It still finds new tools.

### Fixed
- **Selecting text while Claude Code works no longer takes everything up to the top of the screen.** Its fullscreen view follows new output, so the text moved away under the drag. A drag now makes the view stay, and the selection starts where you pressed. If much output arrived meanwhile, scroll to the bottom to follow it again.
- **A question of Claude Code can be answered with an unsent message in the prompt.** The first `Up` or `Down` puts the message aside (`Ctrl + S` of Claude Code), the next ones move through the answers, and the message comes back after the answer. Permission prompts still wait until you send, clear or stash the message.
- **Notifications of Claude Code show their text.** It arrives in base64, and Zarp showed it undecoded. A notice no longer repeats the text of the one before it, and a background task that ends no longer turns off the mark of a tab that waits for you.
- **Tabs are no longer lost.** A long name with accents or emoji could make `workspace.json` unreadable, and a shell that failed at startup closed every tab. A folder on a disk that is not connected keeps its tab and its place.
- **Option types characters again on macOS.** `Option + 2` gave `@@` in the shell. A held key repeats, and `Shift + Enter` at the shell prompt runs the line.
- `Cmd + W` closes one pane and never the whole window.
- Zarp no longer closes when a title or a path is cut in the middle of a character, or when its window is very small.
- A program that does not read its input no longer freezes the window. Long pastes arrive whole, and `Ctrl + C` works at once.
- A tab no longer turns into a Claude Code tab because a command or its output mentions it.
- A selection stays on its text when the program redraws, and an old selection no longer takes the next copy.
- A mouse button that was released over another tab no longer stays pressed in the program, and the side buttons no longer count as a left click.
- Closing a split pane keeps the keyboard in the pane where it was. Each tab remembers its active pane after a restart.
- Tabs opened by a Zarp that was started from Claude Code or from another Zarp no longer get the variables of that session.
- Commands with a password or a key are no longer saved for relaunch. Commands of up to 1024 bytes are saved whole, and longer ones are not saved cut.
- The `Up` arrow shows the commands of the project first, without writing them to your history file. Two Zarp windows no longer lose the history of each other.
- The shell integration loads when `.zshenv` sets `ZDOTDIR`, keeps your own key bindings, and understands folders with `%` or accents. Autocomplete keeps working after a resize, also with powerlevel10k.
- Project commands use npm, pnpm, yarn or bun as the project does, and follow changes in `package.json` and `.venv`. Commands of a repo's `.zarp-commands` say "repo".
- The branch list always has the current branch and takes names with accents.
- Links that are long or have accents open whole. Letters with separate accents are drawn whole.
- The button that shows the sidebar no longer covers text, a program's own background fills the pane, and memory of inline images is freed.
- The image preview never shows a picture of another project.
- Windows: `exit` closes the tab, closing a tab that prints no longer hangs, text and buttons follow the display scale, and an invalid notification text no longer closes Zarp.
- Updates: a failed download leaves no file behind. The macOS app is signed ad hoc as a whole and declares macOS 13 as its minimum. The installers say when an open Zarp must be restarted.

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
