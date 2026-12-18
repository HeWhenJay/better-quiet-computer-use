#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[quiet-computer-use] ERROR: scripts/build.sh is only for macOS. On Windows, run: powershell -ExecutionPolicy Bypass -File .\\scripts\\build.ps1" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/bin}"
mkdir -p "$OUT_DIR"

echo "[build] Compiling quiet-mac (Swift -> $OUT_DIR/quiet-mac)..."
swiftc -O -parse-as-library \
  -framework Foundation \
  -framework ApplicationServices \
  -framework AppKit \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -framework Vision \
  -framework ScreenCaptureKit \
  "$ROOT_DIR/src/mac/QuietMac.swift" \
  "$ROOT_DIR/src/mac/QuietFastVision.swift" \
  "$ROOT_DIR/src/mac/QuietMacInputObserve.swift" \
  "$ROOT_DIR/src/mac/QuietPerception.swift" \
  "$ROOT_DIR/src/mac/QuietRecorder.swift" \
  "$ROOT_DIR/src/mac/QuietRiskGuard.swift" \
  -o "$OUT_DIR/quiet-mac"

echo "[build] Compiling quiet-cursor + PiP (Swift -> $OUT_DIR/quiet-cursor)..."
swiftc -O -parse-as-library \
  -framework Foundation \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  "$ROOT_DIR/src/mac/QuietCursor.swift" \
  "$ROOT_DIR/src/mac/QuietPiP.swift" \
  -o "$OUT_DIR/quiet-cursor"

echo "[build] Compiling quietwin (Swift -> $OUT_DIR/quietwin)..."
swiftc -O \
  -framework Foundation \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  "$ROOT_DIR/src/mac/quietwin.swift" \
  -o "$OUT_DIR/quietwin"

echo "[build] Compiling gemini-desktop-mcp (Swift -> $OUT_DIR/gemini-desktop-mcp)..."
swiftc -O \
  -framework Foundation \
  -framework ApplicationServices \
  -framework AppKit \
  -framework CoreGraphics \
  -framework Vision \
  "$ROOT_DIR/src/mac/GeminiDesktopMCP.swift" \
  -o "$OUT_DIR/gemini-desktop-mcp"

echo "[build] Compiling vdisplay (Objective-C -> $OUT_DIR/vdisplay)..."
clang -O2 -fobjc-arc \
  -framework Foundation \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  "$ROOT_DIR/src/mac/vdisplay.m" \
  -o "$OUT_DIR/vdisplay"

echo "[build] Compiling quiet-vm (Swift Virtualization.framework -> $OUT_DIR/quiet-vm)..."
swiftc -O -parse-as-library \
  -framework Foundation \
  -framework Virtualization \
  "$ROOT_DIR/src/mac/QuietVM.swift" \
  -o "$OUT_DIR/quiet-vm"
codesign --force --sign - --entitlements "$ROOT_DIR/src/mac/quiet-vm.entitlements" "$OUT_DIR/quiet-vm"

chmod +x "$OUT_DIR/quiet-mac" "$OUT_DIR/quiet-cursor" "$OUT_DIR/quietwin" "$OUT_DIR/gemini-desktop-mcp" "$OUT_DIR/vdisplay" "$OUT_DIR/quiet-vm" "$ROOT_DIR/mcp/run-node.sh"
echo "[build] Done. Binaries are ready in: $OUT_DIR"
