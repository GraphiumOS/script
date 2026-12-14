#!/usr/bin/env bash
# Serve the signed GraphiumOS AppStore repository (releases/apps/metadata.1.0.sjson + packages/)
# to phones on the same Wi-Fi/LAN via UDP auto-discovery (:48501) + HTTP (:8001) with ETag
# and Range resume support.
#
# Usage: script/serve-app-updates.sh [repo_dir] [http_port]

set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
REPO_DIR="${1:-$ROOT/releases/apps}"
PORT="${2:-8001}"
SERVER="$ROOT/packages/apps/AppStore/etc/apps-server.py"

[[ -d "$REPO_DIR" ]] || { echo "No such app repository directory: $REPO_DIR" >&2; exit 1; }
[[ -f "$REPO_DIR/metadata.1.0.sjson" ]] || {
    echo "Missing metadata.1.0.sjson in $REPO_DIR" >&2
    echo "Run: script/build-app-updates.sh --all" >&2
    exit 1
}
[[ -f "$SERVER" ]] || { echo "Missing server script: $SERVER" >&2; exit 1; }

exec python3 "$SERVER" "$REPO_DIR" "$PORT"
