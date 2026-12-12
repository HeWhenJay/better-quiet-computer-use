#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[quiet-computer-use] ERROR: scripts/install.sh is only for macOS. On Windows, run: powershell -ExecutionPolicy Bypass -File .\\scripts\\install.ps1" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

GEMINI_WEB_OPT="yes"
GEMINI_OPT="auto"
for arg in "$@"; do
  case "$arg" in
    --with-gemini-web) GEMINI_WEB_OPT="yes" ;;
    --without-gemini-web) GEMINI_WEB_OPT="no" ;;
    --with-gemini-desktop) GEMINI_OPT="yes" ;;
    --without-gemini-desktop) GEMINI_OPT="no" ;;
  esac
done

"$ROOT_DIR/scripts/build.sh"

INCLUDE_GEMINI="no"
if [[ "$GEMINI_OPT" == "yes" ]]; then
  INCLUDE_GEMINI="yes"
elif [[ "$GEMINI_OPT" == "auto" ]]; then
  if [[ -d "/Applications/Gemini.app" || -d "$HOME/Applications/Gemini.app" ]]; then
    INCLUDE_GEMINI="yes"
  fi
fi

GEMINI_WEB_BLOCK=""
if [[ "$GEMINI_WEB_OPT" == "yes" ]]; then
  GEMINI_WEB_BLOCK=$(cat <<EOF
,
    "gemini-web": {
      "command": "/bin/sh",
      "args": [
        "${ROOT_DIR}/mcp/run-node.sh",
        "${ROOT_DIR}/mcp/gemini-web-mcp.mjs"
      ],
      "env": {
        "GEMINI_WEB_BROWSER_MODE": "host-first",
        "GEMINI_WEB_QUIET": "1",
        "GEMINI_WEB_DESKTOP_FALLBACK": "1"
      }
    }
EOF
)
fi

GEMINI_BLOCK=""
if [[ "$INCLUDE_GEMINI" == "yes" ]]; then
  GEMINI_BLOCK=$(cat <<EOF
,
    "gemini-desktop": {
      "command": "${ROOT_DIR}/bin/gemini-desktop-mcp"
    }
EOF
)
fi

cat > "$ROOT_DIR/mcp_config.json" <<EOF
{
  "mcpServers": {
    "quiet-mac": {
      "command": "${ROOT_DIR}/bin/quiet-mac"
    },
    "quiet-display": {
      "command": "/bin/sh",
      "args": [
        "${ROOT_DIR}/mcp/run-node.sh",
        "${ROOT_DIR}/mcp/quiet-display-mcp.mjs"
      ]
    },
    "quiet-browser": {
      "command": "/bin/sh",
      "args": [
        "${ROOT_DIR}/mcp/run-node.sh",
        "${ROOT_DIR}/mcp/quiet-browser-mcp.mjs"
      ],
      "env": {
        "PI_BROWSER_MODE": "host-first",
        "PI_BROWSER_HEADLESS": "0",
        "PI_BROWSER_QUIET": "1"
      }
    },
    "quiet-vm": {
      "command": "/bin/sh",
      "args": [
        "${ROOT_DIR}/mcp/run-node.sh",
        "${ROOT_DIR}/mcp/quiet-vm-mcp.mjs"
      ]
    }${GEMINI_WEB_BLOCK}${GEMINI_BLOCK}
  }
}
EOF

echo "[install] Generated $ROOT_DIR/mcp_config.json (gemini-web: $GEMINI_WEB_OPT, gemini-desktop fallback: $INCLUDE_GEMINI)"
if [[ "$INCLUDE_GEMINI" == "no" ]]; then
  echo "[install] Skipped optional gemini-desktop MCP (Gemini.app not found; re-run with --with-gemini-desktop to force enable)."
fi
echo "[install] Note: Grant Accessibility & Screen Recording permissions to your MCP host app or terminal (e.g. Terminal / iTerm2 / Cursor / Claude) in System Settings > Privacy & Security."
echo "[install] Tip: Run ./cli/quiet-cli export-config --target mcp (or codex) to connect any MCP-compatible agent."
