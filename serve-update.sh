#!/usr/bin/env bash
# Usage: script/serve-update.sh <build_number> [http_port]
# Collects the OTA zips for <build_number> (full ota_update + incremental(s) targeting it)
# and serves them to phones on the same Wi-Fi/LAN via packages/apps/Updater/etc/ota-server.py.
# The phone's Updater finds this PC automatically and picks the right zip.
set -euo pipefail

BUILD="${1:?usage: $0 <build_number> [http_port]}"
PORT="${2:-8000}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SERVER="$ROOT/packages/apps/Updater/etc/ota-server.py"
DIR="$ROOT/releases/$BUILD"

[ -d "$DIR" ] || { echo "No such build directory: $DIR" >&2; exit 1; }
[ -f "$SERVER" ] || { echo "Missing server script: $SERVER" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

shopt -s nullglob
# incremental zips whose target is this build; full OTA zip for this build
files=( "$DIR"/*-incremental-*-"$BUILD".zip "$DIR"/release-*/*-ota_update-"$BUILD".zip )

if [ ${#files[@]} -eq 0 ]; then
    echo "No OTA zips found for build $BUILD in $DIR" >&2
    exit 1
fi

echo "Update packages for build $BUILD:"
for f in "${files[@]}"; do
    ln -s "$f" "$STAGE/$(basename "$f")"
    printf '  %s (%s)\n' "$(basename "$f")" "$(du -h -L "$f" | cut -f1)"
done

# Auto-generate whats_new.txt from commits newer than the previous whats_new.txt mtime,
# update vendor/graphium/whats_new/whats_new.txt, and stage it for the phone to fetch.
generate_whats_new() {
    local master="$ROOT/vendor/graphium/whats_new/whats_new.txt"
    local release_wn="$DIR/whats_new.txt"
    local prev_mtime=0
    if [ -f "$master" ]; then
        prev_mtime="$(stat -c %Y "$master" 2>/dev/null || echo 0)"
    fi

    local repos=(
        "$ROOT/frameworks/base"
        "$ROOT/packages/apps/Settings"
        "$ROOT/packages/apps/Launcher3"
        "$ROOT/packages/apps/Updater"
        "$ROOT/packages/apps/MediaPlayer"
        "$ROOT/packages/apps/Automation"
        "$ROOT/packages/apps/Firewall"
        "$ROOT/packages/apps/BasicCallRecorder"
        "$ROOT/packages/modules/Permission"
        "$ROOT/packages/providers/ContactsProvider"
        "$ROOT/vendor/graphium"
        "$ROOT"/packages/apps/G*
    )

    local tmp_raw tmp_out
    tmp_raw="$(mktemp)"
    tmp_out="$(mktemp)"

    for repo in "${repos[@]}"; do
        [ -e "$repo/.git" ] || continue
        if [ "$prev_mtime" -gt 0 ]; then
            git -C "$repo" log --no-merges --author="GraphiumOS" \
                --since="@$((prev_mtime + 1))" --format='%ct%x09%s' 2>/dev/null >> "$tmp_raw" || true
        else
            git -C "$repo" log --no-merges --author="GraphiumOS" \
                --since="14 days ago" --format='%ct%x09%s' 2>/dev/null >> "$tmp_raw" || true
        fi
    done

    # Keep only commits strictly newer than prev_mtime, newest first, deduplicated by subject.
    local new_count
    awk -F'\t' -v cutoff="$prev_mtime" '
        NF >= 2 && ($1 + 0) > (cutoff + 0) {
            sub(/^[[:space:]]+/, "", $2)
            sub(/[[:space:]]+$/, "", $2)
            if ($2 != "") print $1 "\t" $2
        }
    ' "$tmp_raw" | sort -t$'\t' -k1,1nr | awk -F'\t' '!seen[$2]++ { print "- " $2 }' > "$tmp_out"

    new_count="$(wc -l < "$tmp_out" | tr -d ' ')"

    if [ "${new_count:-0}" -gt 0 ]; then
        local prev_human="beginning"
        [ "$prev_mtime" -gt 0 ] && prev_human="$(date -d "@$prev_mtime" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$prev_mtime")"
        {
            echo "id: $BUILD ($(date '+%Y-%m-%d %H:%M'))"
            cat "$tmp_out"
        } > "$release_wn"
        mkdir -p "$(dirname "$master")"
        cp "$release_wn" "$master"
        echo "Generated whats_new.txt ($new_count new commits since $prev_human)"
    elif [ -f "$release_wn" ]; then
        echo "Using existing release whats_new.txt (no new commits since last update)"
    elif [ -f "$master" ]; then
        cp "$master" "$release_wn"
        echo "Copied previous whats_new.txt (no new commits since last update)"
    else
        {
            echo "id: $BUILD ($(date '+%Y-%m-%d %H:%M'))"
            echo "- System stability, security, and performance improvements."
        } > "$release_wn"
        echo "Created fallback whats_new.txt"
    fi

    rm -f "$tmp_raw" "$tmp_out"

    if [ -f "$release_wn" ]; then
        ln -sf "$release_wn" "$STAGE/whats_new.txt"
        echo "Serving whats_new.txt:"
        head -n 8 "$release_wn" | sed 's/^/  /'
        local total_lines
        total_lines="$(wc -l < "$release_wn" | tr -d ' ')"
        if [ "$total_lines" -gt 8 ]; then
            echo "  ... ($((total_lines - 8)) more lines)"
        fi
    fi
}
generate_whats_new

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"

# Make sure UDP 48500 (discovery) and TCP $PORT (download) are allowed through the local firewall.
ensure_firewall() {
    if command -v ufw >/dev/null 2>&1 && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
        local st; st="$($SUDO ufw status)"
        echo "$st" | grep -Eq "^48500/udp +ALLOW" || { echo "ufw: allowing 48500/udp"; $SUDO ufw allow 48500/udp >/dev/null; }
        echo "$st" | grep -Eq "^$PORT/tcp +ALLOW" || { echo "ufw: allowing $PORT/tcp"; $SUDO ufw allow "$PORT"/tcp >/dev/null; }
    elif command -v firewall-cmd >/dev/null 2>&1 && $SUDO firewall-cmd --state >/dev/null 2>&1; then
        $SUDO firewall-cmd --query-port=48500/udp >/dev/null 2>&1 || { echo "firewalld: allowing 48500/udp"; $SUDO firewall-cmd --add-port=48500/udp >/dev/null; }
        $SUDO firewall-cmd --query-port="$PORT"/tcp >/dev/null 2>&1 || { echo "firewalld: allowing $PORT/tcp"; $SUDO firewall-cmd --add-port="$PORT"/tcp >/dev/null; }
    elif command -v iptables >/dev/null 2>&1 && $SUDO iptables -S INPUT 2>/dev/null | grep -q -- "-P INPUT \(DROP\|REJECT\)"; then
        $SUDO iptables -C INPUT -p udp --dport 48500 -j ACCEPT 2>/dev/null || { echo "iptables: allowing 48500/udp"; $SUDO iptables -I INPUT -p udp --dport 48500 -j ACCEPT; }
        $SUDO iptables -C INPUT -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null || { echo "iptables: allowing $PORT/tcp"; $SUDO iptables -I INPUT -p tcp --dport "$PORT" -j ACCEPT; }
    else
        echo "No active firewall detected (ufw/firewalld/iptables); ports should be open."
    fi
}
ensure_firewall || echo "Warning: could not update firewall rules; open UDP 48500 and TCP $PORT manually." >&2

IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
echo "Server IP: ${IP:-unknown}  (phone must be on the same network)"
echo "On the phone: Settings > System > Updates > Check for updates"
exec python3 "$SERVER" "$STAGE" "$PORT"
