# Contributing to Zarp

Thanks for taking the time to contribute to **Zarp**! Bug reports, performance improvements, macOS/Linux fixes, and thoughtful PRs are all very welcome.

## Design Principles

Before opening a large PR, keep Zarp's core constraints in mind:

1. **Zero bloat for 20+ tabs**: only visible split panes in the active tab allocate GPU `RenderState` resources. Background tabs run VT parsing in memory with bounded scrollback and 0% GPU work.
2. **Flat, linear, high-density UI**: crisp 1px hairlines, restrained palette, pure terminal output (no decorative block cards or visual clutter).
3. **Cross-platform first**: Windows (`ConPTY` + D3D12/11) and macOS Apple Silicon (`openpty` + Metal) are first-class targets; Linux POSIX support should keep compiling cleanly too.
4. **Zero runtime dependencies**: fonts, Nerd Font symbols, icon assets, and shell integration scripts stay embedded in the single Zig binary.

## Prerequisites

- **Zig 0.17.0+** ([ziglang.org/download](https://ziglang.org/download/))
- No Visual Studio, CMake, Node.js, or external SDKs required on Windows (Zarp builds with Zig's bundled GNU/MinGW toolchain by default).
- On macOS, Xcode Command Line Tools (`xcode-select --install`).

## Building & Testing Locally

```bash
# Syntax check across all modules
for f in src/*.zig; do zig ast-check "$f"; done

# Run unit tests
zig build test

# Debug build & run
zig build run

# Optimized single-binary release (~9.5 MB)
zig build -Doptimize=ReleaseSafe
```

On Windows PowerShell:

```powershell
Get-ChildItem src\*.zig | ForEach-Object { zig ast-check $_.FullName }
zig build test
zig build -Doptimize=ReleaseSafe
.\zig-out\bin\zarp.exe
```

## Architecture Map

| File | Responsibility |
| :--- | :--- |
| `src/main.zig` | SDL3 window loop, event routing, keyboard shortcuts, mouse/drag/scroll handling |
| `src/renderer.zig` | GPU renderer (SDL3), multi-pane terminal layout, Kitty Graphics, linear sidebar, autocomplete & `Ctrl+R` UI |
| `src/workspace.zig` | Project groups, tabs, split panes, atomic `workspace.json` persistence, command history integration |
| `src/session.zig` | Per-pane PTY reader thread, `libghostty-vt` terminal state, OSC 7 / OSC 133 semantic prompt tracking |
| `src/project_path.zig` | Which folders belong to one project, for the tab groups |
| `src/history.zig` | Persistent per-project & global command history (`history.tsv`) + frecency ranking |
| `src/pty.zig` | Cross-platform PTY facade (`src/pty_windows.zig` ConPTY, `src/pty_posix.zig` POSIX `openpty`) |
| `src/pty_queue.zig` | Input that waits for a busy program, in order and in whole units |
| `src/key_encoder.zig` | VT and kitty key encoding, fast editing chords, SGR 1006 / 1016 / X10 mouse event encoding |
| `src/mouse.zig` | Place of the pointer for a program that reads the mouse, in cells or in pixels |
| `src/mouse_gate.zig` | Holds a press back while the view of Claude Code scrolls, so a selection starts on its text |
| `src/font_atlas.zig` | FreeType + SDL3 `2048x2048` RGBA32 shelf-packed glyph atlas with Nerd Font fallback |
| `src/color_emoji.zig` | Color emoji on macOS (CoreText) |
| `src/text.zig` | UTF-8 decoding, character clusters and emoji rules |
| `src/git_info.zig` | Zero-spawn `.git/HEAD` (and worktree) branch detector + OSC 7 URI normalizer |
| `src/config.zig` | Theme tokens, 7-color group/tab palettes, config directory resolution |
| `src/updater.zig` | Update check, signed download (`src/release_key.pub`) and the update chip |
| `src/self_install.zig` | Puts a new version in the place of the running one and starts it |
| `shell-integration/` | Embedded `zarp.ps1` (PowerShell) and `zarp.zsh` (Zsh) integration scripts |

## Pull Request Workflow

1. Fork the repository and create a branch from `main` (`feat/...`, `fix/...`, `perf/...`).
2. Keep changes focused and modular. Add or update unit tests in `src/tests.zig` when touching parsers, paths, config, or history logic.
3. Verify:
   - `zig ast-check` passes on **every** file in `src/` (including `src/pty_posix.zig` and `src/pty_windows.zig`).
   - `zig build test` passes cleanly.
   - `zig build -Doptimize=ReleaseSafe` compiles without errors.
4. Never commit personal paths, local `workspace.json`, or cache folders (`.zig-cache/`, `zig-out/`, `zig-pkg/`).
5. Open a PR using the repository template and include screenshots/clips for any UI changes.

## Releases (maintainer)

1. Push the tag `vX.Y.Z`. The Release workflow builds the packages and leaves the release as a draft.
2. Run `scripts/publish-release.sh vX.Y.Z`. It checks that GitHub built the packages from that tag, signs `SHA256SUMS.txt` with the release key and publishes the release. Zarp does not offer a release without that signature.

The release key is an SSH key (`ssh-keygen -t ed25519`) and its public half is `src/release_key.pub`. Tell your clone where the private half is with `git config zarp.releaseKey <path>`. Keep a copy of it in a safe place outside GitHub: without it, the installed versions of Zarp refuse every later release and each user has to install by hand once.

## Reporting Bugs

Please open an issue using the **Bug Report** template and include:
- OS and architecture (e.g. Windows 11 x86_64, macOS 15 Apple Silicon M2)
- Shell and version (PowerShell 5.1 / pwsh 7 / zsh / bash)
- Exact reproduction steps and screenshots if visual.
