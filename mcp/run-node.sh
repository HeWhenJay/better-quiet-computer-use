#!/bin/sh
# Resilient Node (>=18) launcher for quiet-computer-use MCP servers.
# Does not rely on GUI PATH or a single hardcoded app bundle.

DIR=$(cd "$(dirname "$0")" && pwd)
SERVER="$1"
shift 2>/dev/null || true

case "$SERVER" in
  /*) ;;
  *) SERVER="$DIR/$SERVER" ;;
esac

NODE=""
try_node() {
  [ -n "$1" ] || return 1
  [ -x "$1" ] || return 1
  v=$("$1" --version 2>/dev/null)
  case "$v" in
    v1[89]* | v[2-9][0-9]*) NODE="$1"; return 0 ;;
  esac
  return 1
}

# 1. Explicit env override
try_node "${QUIET_MCP_NODE:-}" || true

# 2. WorkBuddy Node (v22+)
if [ -z "$NODE" ]; then
  for c in "$HOME"/.workbuddy/binaries/node/versions/*/bin/node; do
    try_node "$c" && break
  done
fi

# 3. DSH runtime Node
if [ -z "$NODE" ]; then
  try_node "$HOME/.dsh/dsh-runtimes/dsh-primary-runtime/dependencies/node/bin/node" || true
fi

# 4. System / Homebrew / PATH
if [ -z "$NODE" ]; then
  for c in /opt/homebrew/bin/node /usr/local/bin/node /usr/bin/node "$(command -v node 2>/dev/null)"; do
    try_node "$c" && break
  done
fi

# 5. Fallback to Pi Agent bundled Node
if [ -z "$NODE" ]; then
  try_node "/Applications/Pi Agent.app/Contents/Resources/resources/Pi Agent Server.app/Contents/MacOS/node" || true
fi

if [ -z "$NODE" ]; then
  echo "[quiet-computer-use] FATAL: no working Node.js >= 18 found." >&2
  exit 78
fi

exec "$NODE" "$SERVER" "$@"
