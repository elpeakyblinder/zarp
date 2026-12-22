#!/usr/bin/env bash
set -euo pipefail

REPO="elpeakyblinder/zarp"
OS="$(uname -s)"
ARCH="$(uname -m)"

if [[ "$OS" != "Darwin" ]]; then
  echo "This installer currently installs prebuilt macOS Apple Silicon releases."
  echo "On Linux, build from source with Zig 0.17+: zig build -Doptimize=ReleaseFast"
  exit 1
fi

if [[ "$ARCH" != "arm64" ]]; then
  echo "Prebuilt macOS binaries target Apple Silicon (arm64). Detected: $ARCH"
  echo "Build from source with Zig 0.17+: zig build -Doptimize=ReleaseFast"
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

URL="https://github.com/${REPO}/releases/latest/download/zarp-macos-arm64.tar.gz"
echo "Downloading latest Zarp for macOS Apple Silicon..."
curl -fL --progress-bar "$URL" -o "$TMP_DIR/zarp.tar.gz"

# Unpack first: a broken download must not remove the version that is installed.
tar -xzf "$TMP_DIR/zarp.tar.gz" -C "$TMP_DIR"
if [[ ! -x "$TMP_DIR/Zarp.app/Contents/MacOS/zarp" ]]; then
  echo "The download has no Zarp.app in it. Nothing was changed." >&2
  exit 1
fi

# An open Zarp keeps running the old version, and `open` would only bring its window to the front.
RUNNING=0
if pgrep -x zarp >/dev/null 2>&1; then
  RUNNING=1
fi

echo "Installing Zarp.app to /Applications..."
rm -rf /Applications/Zarp.app
mv "$TMP_DIR/Zarp.app" /Applications/Zarp.app
xattr -dr com.apple.quarantine /Applications/Zarp.app 2>/dev/null || true

# Optional CLI symlink so `zarp` also works from any terminal
if [[ -w /usr/local/bin ]]; then
  ln -sf /Applications/Zarp.app/Contents/MacOS/zarp /usr/local/bin/zarp || true
elif [[ -w /opt/homebrew/bin ]]; then
  ln -sf /Applications/Zarp.app/Contents/MacOS/zarp /opt/homebrew/bin/zarp || true
fi

if [[ "$RUNNING" -eq 1 ]]; then
  echo "Zarp installed! Zarp is open and still runs the old version."
  echo "To use the new one, quit Zarp (Cmd+Q) and open it again. Programs that run in its tabs will stop."
else
  echo "Zarp installed! Launching Zarp.app..."
  open /Applications/Zarp.app
fi
