#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[quiet-computer-use] ERROR: scripts/install.sh is only for macOS. On Windows, run: powershell -ExecutionPolicy Bypass -File .\\scripts\\install.ps1" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

"$ROOT_DIR/scripts/build.sh"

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
        "PI_BROWSER_HEADLESS": "0",
        "PI_BROWSER_QUIET": "1"
      }
    }
  }
}
EOF

echo "[install] Generated $ROOT_DIR/mcp_config.json"
echo "[install] Note: Grant Accessibility & Screen Recording permissions to your MCP host app (e.g. Antigravity.app / Terminal) in System Settings > Privacy & Security."
