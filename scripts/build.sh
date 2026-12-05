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
swiftc -O \
  -framework Foundation \
  -framework ApplicationServices \
  -framework AppKit \
  -framework CoreGraphics \
  -framework Vision \
  "$ROOT_DIR/src/QuietMac.swift" \
  -o "$OUT_DIR/quiet-mac"

echo "[build] Compiling quietwin (Swift -> $OUT_DIR/quietwin)..."
swiftc -O \
  -framework Foundation \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  "$ROOT_DIR/src/quietwin.swift" \
  -o "$OUT_DIR/quietwin"

echo "[build] Compiling vdisplay (Objective-C -> $OUT_DIR/vdisplay)..."
clang -O2 -fobjc-arc \
  -framework Foundation \
  -framework CoreGraphics \
  "$ROOT_DIR/src/vdisplay.m" \
  -o "$OUT_DIR/vdisplay"

chmod +x "$OUT_DIR/quiet-mac" "$OUT_DIR/quietwin" "$OUT_DIR/vdisplay" "$ROOT_DIR/mcp/run-node.sh"
echo "[build] Done. Binaries are ready in: $OUT_DIR"
