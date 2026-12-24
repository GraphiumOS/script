#!/bin/bash
#
# Sourced by frankelbuild.sh and frankelbuild-modules.sh (run from the tree root).
#
#   source script/release-lib.sh
#   release_ask  <device> <build number>   # at the start: previous build number and key passphrase
#   release_run                            # after finalize.sh: signed release, delta, serve
#
# The questions are asked up front, so a build that takes hours needs nobody at the end. The
# passphrase is checked straight away (a typo fails in seconds, not after the build), kept in a
# variable that is not exported (the build tools never see it), and handed only to
# generate-release.sh and generate-delta.sh: script/decrypt-keys skips its question when $password
# is set, and ssh-keygen (it signs the factory install zip) gets it through SSH_ASKPASS, a helper
# kept in /dev/shm and deleted on exit. Nothing is written to disk.

RELEASE_DEVICE=""
RELEASE_BUILD=""
RELEASE_PREV=""
RELEASE_PASS=""     # passphrase of the signing keys
RELEASE_SSH_PASS="" # passphrase of keys/<device>/id_ed25519 (the same unless it asked for another)
RELEASE_ASKPASS=""
export TMPDIR=/media/jittu/GOS/tmp

_release_cleanup() {
    [[ -n $RELEASE_ASKPASS ]] && rm -f "$RELEASE_ASKPASS"
    RELEASE_PASS=""
    RELEASE_SSH_PASS=""
}

_release_make_askpass() {
    [[ -n $RELEASE_ASKPASS ]] && return
    local dir=/dev/shm
    [[ -d $dir && -w $dir ]] || dir=${TMPDIR:-/tmp}
    RELEASE_ASKPASS=$(mktemp "$dir/release-askpass.XXXXXXXXXX")
    printf '#!/bin/sh\nprintf %%s "$SSH_KEY_PASSPHRASE"\n' > "$RELEASE_ASKPASS"
    chmod 700 "$RELEASE_ASKPASS"
    trap _release_cleanup EXIT
}

# Can the signing keys be opened with the passphrase? (the same openssl calls as decrypt-keys)
_release_check_keys() {
    local key=keys/$RELEASE_DEVICE/releasekey.pk8
    [[ -f $key ]] || return 0
    if [[ -n $RELEASE_PASS ]]; then
        password="$RELEASE_PASS" openssl pkcs8 -inform DER -in "$key" -passin env:password \
            -out /dev/null 2>/dev/null
    else
        openssl pkcs8 -topk8 -inform DER -in "$key" -outform DER -out /dev/null -nocrypt 2>/dev/null
    fi
}

# Can the ssh signing key be opened with the passphrase?
_release_check_ssh() {
    local key=keys/$RELEASE_DEVICE/id_ed25519
    [[ -f $key ]] || return 0
    _release_make_askpass
    SSH_KEY_PASSPHRASE="$RELEASE_SSH_PASS" SSH_ASKPASS="$RELEASE_ASKPASS" \
        SSH_ASKPASS_REQUIRE=force ssh-keygen -y -f "$key" >/dev/null 2>&1 </dev/null
}

release_ask() {
    RELEASE_DEVICE=$1
    RELEASE_BUILD=$2
    [[ -d keys/$RELEASE_DEVICE ]] || { echo "❌ No keys/$RELEASE_DEVICE: can't sign a release"; exit 1; }

    # previous build, for the delta (only list releases that actually have target_files.zip)
    local avail=() f b
    for f in releases/*/"$RELEASE_DEVICE"-target_files.zip; do
        if [[ ! -f $f ]]; then continue; fi
        b=${f#releases/}
        b=${b%%/*}
        if [[ $b == "$RELEASE_BUILD" ]]; then continue; fi
        avail+=("$b")
    done

    RELEASE_PREV=""
    if (( ${#avail[@]} == 0 )); then
        echo "ℹ️ No previous $RELEASE_DEVICE releases in releases/: skipping delta."
    else
        local default_prev=""
        if [[ -f out/build_date.txt.prev ]]; then
            default_prev=$(<out/build_date.txt.prev)
            default_prev=${default_prev//$'\r'/}
            default_prev=${default_prev//$'\n'/}
        fi
        if [[ -z $default_prev || $default_prev == "$RELEASE_BUILD" || ! -f releases/$default_prev/$RELEASE_DEVICE-target_files.zip ]]; then
            default_prev="${avail[${#avail[@]}-1]}"
        fi

        local start=0
        if (( ${#avail[@]} > 5 )); then
            start=$(( ${#avail[@]} - 5 ))
        fi
        local shown=("${avail[@]:$start}") n=0
        for b in "${shown[@]}"; do
            n=$((n + 1))
            echo "   $n) releases/$b"
        done

        while true; do
            read -rp "Previous build for delta [Enter = $default_prev , 1-${#shown[@]} = list number, 'none'/'no-delta'/'-' = no delta]: " RELEASE_PREV || exit 1
            RELEASE_PREV="${RELEASE_PREV#"${RELEASE_PREV%%[![:space:]]*}"}"
            RELEASE_PREV="${RELEASE_PREV%"${RELEASE_PREV##*[![:space:]]}"}"
            if [[ -z $RELEASE_PREV ]]; then
                RELEASE_PREV=$default_prev
            elif [[ $RELEASE_PREV =~ ^[0-9]+$ ]] && (( RELEASE_PREV >= 1 && RELEASE_PREV <= ${#shown[@]} )); then
                RELEASE_PREV=${shown[RELEASE_PREV-1]}
            elif [[ ${RELEASE_PREV,,} == "none" || ${RELEASE_PREV,,} == "no-delta" || ${RELEASE_PREV,,} == "no" || ${RELEASE_PREV,,} == "n" || $RELEASE_PREV == "-" ]]; then
                RELEASE_PREV=""
            fi
            if [[ -z $RELEASE_PREV || -f releases/$RELEASE_PREV/$RELEASE_DEVICE-target_files.zip ]]; then
                break
            fi
            echo "❌ No releases/$RELEASE_PREV/$RELEASE_DEVICE-target_files.zip: try again (or type 'none' for no delta)"
        done
    fi

    # passphrase, checked now
    local tries=0
    while true; do
        read -rp "Key passphrase (empty if none): " -s RELEASE_PASS
        echo
        if _release_check_keys; then break; fi
        tries=$((tries + 1))
        [[ $tries -ge 3 ]] && { echo "❌ Wrong passphrase (3 tries)"; exit 1; }
        echo "❌ That passphrase doesn't open the signing keys, try again"
    done
    RELEASE_SSH_PASS=$RELEASE_PASS
    if ! _release_check_ssh; then
        echo "ℹ️ The ssh signing key (keys/$RELEASE_DEVICE/id_ed25519) has another passphrase."
        tries=0
        while true; do
            read -rp "SSH signing key passphrase: " -s RELEASE_SSH_PASS
            echo
            if _release_check_ssh; then break; fi
            tries=$((tries + 1))
            [[ $tries -ge 3 ]] && { echo "❌ Wrong passphrase (3 tries)"; exit 1; }
            echo "❌ That doesn't open the ssh key, try again"
        done
    fi
    echo "✅ Keys unlocked. After the build: release${RELEASE_PREV:+, delta from $RELEASE_PREV}, then serve."
}

# Runs a command with the passphrases, only for that command
_release_with_secrets() {
    _release_make_askpass
    env password="$RELEASE_PASS" SSH_KEY_PASSPHRASE="$RELEASE_SSH_PASS" \
        SSH_ASKPASS="$RELEASE_ASKPASS" SSH_ASKPASS_REQUIRE=force "$@"
}

release_run() {
    [[ -n $RELEASE_DEVICE && -n $RELEASE_BUILD ]] || { echo "❌ release_ask was not run"; exit 1; }

    echo "🔏 Signed release $RELEASE_BUILD..."
    _release_with_secrets script/generate-release.sh "$RELEASE_DEVICE" "$RELEASE_BUILD"

    if [[ -n $RELEASE_PREV ]]; then
        echo "🔀 Delta $RELEASE_PREV -> $RELEASE_BUILD..."
        _release_with_secrets script/generate-delta.sh "$RELEASE_DEVICE" "$RELEASE_PREV" "$RELEASE_BUILD"
    fi

    # this build is the previous one of the next run (only after it was released)
    echo "$RELEASE_BUILD" > out/build_date.txt.prev

    _release_cleanup
    echo "📡 Serving $RELEASE_BUILD (the phone: Settings > System > Updates > Check for updates)"
    exec script/serve-update.sh "$RELEASE_BUILD"
}
