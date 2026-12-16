#!/usr/bin/env bash
# Build, 16KB-align, per-app sign, Brotli-compress, verify, and publish standalone GraphiumOS
# app updates in native GrapheneOS AppStore repository format:
#   releases/apps/metadata.1.0.sjson
#   releases/apps/packages/<packageName>/<versionCode>/base.apk.br
#
# Works for apps across ALL AOSP partitions (system, system_ext, product, vendor) listed in
# vendor/graphium/config/app_updates.conf.
#
# Usage:
#   script/build-app-updates.sh --all [options]
#   script/build-app-updates.sh Gdialer Gclock [options]
#
# Options:
#   --all                Build & publish every app in vendor/graphium/config/app_updates.conf
#   --device <name>      Target device / out product dir (default: frankel)
#   --lunch <target>     Explicit lunch target (default: same as --device)
#   --jobs <N>           Parallelism for m (default: nproc)
#   --no-build           Skip `m` (package already-built APKs in out/target/product/<device>)
#   --repo-dir <dir>     Output repository directory (default: releases/apps)
#   --channel <name>     Release channel: stable | beta | alpha (default: stable)
#   --changelog <text>   Release notes to attach to rebuilt apps
#   --brotli-q <1-11>    Brotli compression quality (default: 6)
#   --allow-downgrade    Allow publishing versionCode <= currently indexed versionCode
#   --serve              Start script/serve-app-updates.sh after publishing
#   --no-bump            Do not raise the version of the apps before building them
#
# Before it builds, the script raises the version of every app it builds, in the app's manifest:
#   versionCode  YYMMDDNNN: today's date and a number, 1 more than the app's last one today,
#                001 on a new day, and always above the version already in the repository.
#   versionName  1.1.1 -> 1.1.2. The last number goes up; at 9 it goes back to 0 and the number
#                before it goes up (1.1.9 -> 1.2.0, 1.9.9 -> 2.0.0). A suffix is kept (37.1-x).

set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
cd "$ROOT"

CONF="$ROOT/vendor/graphium/config/app_updates.conf"
PERSISTENT_APP_KEY_DIR="$ROOT/keys/apps"
REPO_DIR="$ROOT/releases/apps"
DEVICE="frankel"
LUNCH_TARGET=""
JOBS="$(nproc 2>/dev/null || echo 8)"
DO_BUILD=1
BUILD_ALL=0
CHANNEL="stable"
CHANGELOG=""
BROTLI_Q=6
ALLOW_DOWNGRADE=0
SERVE_AFTER=0
BUMP_VERSIONS=1
REQUESTED=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all) BUILD_ALL=1; shift ;;
        --device) DEVICE="$2"; shift 2 ;;
        --lunch) LUNCH_TARGET="$2"; shift 2 ;;
        --jobs|-j) JOBS="$2"; shift 2 ;;
        --no-build) DO_BUILD=0; shift ;;
        --repo-dir) REPO_DIR="$2"; shift 2 ;;
        --channel) CHANNEL="$2"; shift 2 ;;
        --changelog) CHANGELOG="$2"; shift 2 ;;
        --brotli-q) BROTLI_Q="$2"; shift 2 ;;
        --allow-downgrade) ALLOW_DOWNGRADE=1; shift ;;
        --serve) SERVE_AFTER=1; shift ;;
        --no-bump) BUMP_VERSIONS=0; shift ;;
        -h|--help)
            sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
        *)
            REQUESTED+=("$1")
            shift
            ;;
    esac
done

[[ -z "$LUNCH_TARGET" ]] && LUNCH_TARGET="$DEVICE"
[[ -f "$CONF" ]] || { echo "Missing app registry: $CONF" >&2; exit 1; }
[[ -d "$PERSISTENT_APP_KEY_DIR" ]] || {
    echo "Missing per-app keys directory: $PERSISTENT_APP_KEY_DIR" >&2
    echo "Run: script/generate-app-keys" >&2
    exit 1
}

# Load registry into associative arrays
declare -A REG_PKG REG_KEY REG_PART REG_PRIV REG_DISP REG_MINOS REG_DEVFILTER
ALL_MODULES=()
while IFS='|' read -r mod pkg key part priv disp minos devf; do
    [[ -z "$mod" || "$mod" =~ ^[[:space:]]*# ]] && continue
    ALL_MODULES+=("$mod")
    REG_PKG["$mod"]="$pkg"
    REG_KEY["$mod"]="$key"
    REG_PART["$mod"]="$part"
    REG_PRIV["$mod"]="$priv"
    REG_DISP["$mod"]="$disp"
    REG_MINOS["$mod"]="$minos"
    REG_DEVFILTER["$mod"]="$devf"
done < "$CONF"

TARGETS=()
if [[ $BUILD_ALL -eq 1 ]]; then
    TARGETS=("${ALL_MODULES[@]}")
else
    if [[ ${#REQUESTED[@]} -eq 0 ]]; then
        echo "No modules specified. Pass --all or one or more module names:" >&2
        printf '  %s\n' "${ALL_MODULES[@]}" >&2
        exit 1
    fi
    for m in "${REQUESTED[@]}"; do
        if [[ -z "${REG_PKG[$m]+defined}" ]]; then
            echo "Module '$m' is not registered in $CONF" >&2
            exit 1
        fi
        TARGETS+=("$m")
    done
fi

# Raise the version of the apps that are built (see the header). Only when building: the APKs
# of --no-build are already built, with the version they have.
if [[ $DO_BUILD -eq 1 && $BUMP_VERSIONS -eq 1 ]]; then
    echo "Raising the versions of ${#TARGETS[@]} app(s)..."
    BUMP_ARGS=()
    for m in "${TARGETS[@]}"; do
        BUMP_ARGS+=("$m|${REG_PKG[$m]}")
    done
    python3 - "$ROOT" "$REPO_DIR/metadata.1.0.sjson" "${BUMP_ARGS[@]}" <<'PY'
import datetime, json, os, re, sys

root, sjson_path, *modules = sys.argv[1:]

published = {}
if os.path.isfile(sjson_path):
    try:
        data = json.loads(open(sjson_path, "rb").read()[:-102].decode("utf-8"))
        for pkg, container in data.get("packages", {}).items():
            published[pkg] = max((int(v) for v in container.get("variants", {})), default=0)
    except Exception as e:
        sys.stderr.write(f"warning: could not read {sjson_path}: {e}\n")

def manifest_of(mod):
    candidates = [
        f"packages/apps/{mod}/AndroidManifest.xml",
        f"packages/apps/{mod}/app/AndroidManifest.xml",
        f"vendor/graphium/apps/{mod}/AndroidManifest.xml",
    ]
    if mod == "GraphiumAppStore":
        candidates.append("packages/apps/AppStore/app/src/main/AndroidManifest.xml")
    for c in candidates:
        path = os.path.join(root, c)
        if os.path.isfile(path) and "android:versionCode" in open(path).read():
            return path
    return None

def next_name(name):
    # 1.1.1 -> 1.1.2; 1.1.9 -> 1.2.0; 1.9.9 -> 2.0.0; a suffix such as -graphium is kept.
    m = re.match(r"^(\d+(?:\.\d+)*)(.*)$", name)
    if not m:
        return name
    parts = [int(x) for x in m.group(1).split(".")]
    i = len(parts) - 1
    parts[i] += 1
    while i > 0 and parts[i] > 9:
        parts[i] = 0
        i -= 1
        parts[i] += 1
    return ".".join(str(x) for x in parts) + m.group(2)

today = int(datetime.date.today().strftime("%y%m%d"))
failed = False
for entry in modules:
    mod, pkg = entry.split("|")
    path = manifest_of(mod)
    if path is None:
        sys.stderr.write(f"ERROR: no manifest with a versionCode found for {mod}\n")
        failed = True
        continue
    text = open(path).read()
    code_m = re.search(r'android:versionCode="(\d+)"', text)
    name_m = re.search(r'android:versionName="([^"]*)"', text)
    old_code = int(code_m.group(1))
    # Today's date and a number: one more than the last of today, 001 on a new day.
    if old_code // 1000 == today:
        new_code = old_code + 1
    else:
        new_code = today * 1000 + 1
    # Never at or below what is already published or what the app has.
    new_code = max(new_code, old_code + 1, published.get(pkg, 0) + 1)
    text = text.replace(code_m.group(0), f'android:versionCode="{new_code}"', 1)
    old_name = new_name = "-"
    if name_m:
        old_name = name_m.group(1)
        new_name = next_name(old_name)
        text = text.replace(name_m.group(0), f'android:versionName="{new_name}"', 1)
    open(path, "w").write(text)
    print(f"  {mod}: {old_name} ({old_code}) -> {new_name} ({new_code})  [{os.path.relpath(path, root)}]")
sys.exit(1 if failed else 0)
PY
fi

# Decrypt per-app keys into /dev/shm
TMP_WORK="$(mktemp -d /dev/shm/build-app-updates.XXXXXXXXXX)"
APP_KEY_DIR="$TMP_WORK/keys"
mkdir -p "$APP_KEY_DIR"
trap 'rm -rf "$TMP_WORK"' EXIT

cp "$PERSISTENT_APP_KEY_DIR"/* "$APP_KEY_DIR/"
"$ROOT/script/decrypt-app-keys" "$APP_KEY_DIR"

# Build targets with Soong if requested
HOST_BIN="$ROOT/out/host/linux-x86/bin"
if [[ $DO_BUILD -eq 1 ]]; then
    echo "Setting up AOSP build environment (lunch $LUNCH_TARGET)..."
    set +u
    source "$ROOT/build/envsetup.sh"
    lunch "$LUNCH_TARGET"
    set -u

    EXTRA_HOST_TOOLS=()
    [[ -x "$HOST_BIN/zipalign" ]] || EXTRA_HOST_TOOLS+=(zipalign)
    [[ -x "$HOST_BIN/apksigner" ]] || EXTRA_HOST_TOOLS+=(apksigner)
    [[ -x "$HOST_BIN/aapt2" ]] || EXTRA_HOST_TOOLS+=(aapt2)
    [[ -x "$HOST_BIN/brotli" ]] || EXTRA_HOST_TOOLS+=(brotli)

    echo "Building ${#TARGETS[@]} app target(s): ${TARGETS[*]} ${EXTRA_HOST_TOOLS[*]}"
    m -j"$JOBS" "${TARGETS[@]}" "${EXTRA_HOST_TOOLS[@]}"
fi

ZIPALIGN="$HOST_BIN/zipalign"
APKSIGNER="$HOST_BIN/apksigner"
AAPT2="$HOST_BIN/aapt2"
BROTLI="$HOST_BIN/brotli"
[[ -x "$ZIPALIGN" ]] || { echo "Missing $ZIPALIGN (run without --no-build)" >&2; exit 1; }
[[ -x "$APKSIGNER" ]] || { echo "Missing $APKSIGNER (run without --no-build)" >&2; exit 1; }
[[ -x "$BROTLI" ]] || { echo "Missing $BROTLI (run without --no-build)" >&2; exit 1; }
[[ -x "$AAPT2" ]] || AAPT2="$ROOT/prebuilts/sdk/tools/linux/bin/aapt2"
[[ -x "$AAPT2" ]] || { echo "Missing aapt2" >&2; exit 1; }

PRODUCT_OUT="$ROOT/out/target/product/$DEVICE"
mkdir -p "$REPO_DIR/packages"
SJSON_PATH="$REPO_DIR/metadata.1.0.sjson"

find_built_apk() {
    local mod="$1" part="$2" priv="$3"
    local app_dir="app"
    [[ "$priv" == "1" ]] && app_dir="priv-app"

    local candidates=()
    case "$part" in
        system)
            candidates=(
                "$PRODUCT_OUT/system/$app_dir/$mod/$mod.apk"
                "$PRODUCT_OUT/system/app/$mod/$mod.apk"
                "$PRODUCT_OUT/system/priv-app/$mod/$mod.apk"
            )
            ;;
        system_ext|product|vendor)
            candidates=(
                "$PRODUCT_OUT/$part/$app_dir/$mod/$mod.apk"
                "$PRODUCT_OUT/system/$part/$app_dir/$mod/$mod.apk"
                "$PRODUCT_OUT/$part/app/$mod/$mod.apk"
                "$PRODUCT_OUT/$part/priv-app/$mod/$mod.apk"
            )
            ;;
        *)
            echo "Unsupported partition '$part' for $mod" >&2
            return 1
            ;;
    esac

    for c in "${candidates[@]}"; do
        if [[ -f "$c" ]]; then
            echo "$c"
            return 0
        fi
    done
    return 1
}

UPDATES_TSV="$TMP_WORK/updates.tsv"
: > "$UPDATES_TSV"

for mod in "${TARGETS[@]}"; do
    pkg="${REG_PKG[$mod]}"
    key="${REG_KEY[$mod]}"
    part="${REG_PART[$mod]}"
    priv="${REG_PRIV[$mod]}"
    disp="${REG_DISP[$mod]}"
    devf="${REG_DEVFILTER[$mod]}"

    src_apk="$(find_built_apk "$mod" "$part" "$priv")" || {
        echo "ERROR: Built APK not found for $mod (partition=$part, privileged=$priv) in $PRODUCT_OUT" >&2
        exit 1
    }

    pk8="$APP_KEY_DIR/$key.pk8"
    cert="$APP_KEY_DIR/$key.x509.pem"
    [[ -f "$pk8" && -f "$cert" ]] || {
        echo "ERROR: Missing signing key $key.{pk8,x509.pem} in $PERSISTENT_APP_KEY_DIR" >&2
        echo "Run: script/generate-app-keys" >&2
        exit 1
    }

    badging="$("$AAPT2" dump badging "$src_apk" 2>/dev/null || true)"
    apk_pkg="$(printf '%s\n' "$badging" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -n1)"
    ver_code="$(printf '%s\n' "$badging" | sed -n "s/^package:.*versionCode='\([^']*\)'.*/\1/p" | head -n1)"
    ver_name="$(printf '%s\n' "$badging" | sed -n "s/^package:.*versionName='\([^']*\)'.*/\1/p" | head -n1)"
    min_sdk="$(printf '%s\n' "$badging" | sed -n "s/^sdkVersion:'\([^']*\)'.*/\1/p" | head -n1)"
    [[ -z "$min_sdk" ]] && min_sdk="33"

    if [[ "$apk_pkg" != "$pkg" ]]; then
        echo "ERROR: $mod manifest package '$apk_pkg' != registered '$pkg'" >&2
        exit 1
    fi
    if [[ -z "$ver_code" || ! "$ver_code" =~ ^[0-9]+$ || "$ver_code" -le 100 ]]; then
        echo "ERROR: $mod has invalid/implicit versionCode='$ver_code' (must be explicit > 100)" >&2
        exit 1
    fi

    # 16KB page-aligned zipalign + apksigner v2/v3/v4 (v4 .idsig enables fs-verity required by
    # GrapheneOS for all system/product/system_ext/vendor package updates on Android 15+)
    aligned_apk="$TMP_WORK/${mod}-aligned.apk"
    signed_apk="$TMP_WORK/${mod}-${ver_code}.apk"
    idsig_src="${signed_apk}.idsig"
    "$ZIPALIGN" -P 16 -f 4 "$src_apk" "$aligned_apk"
    "$APKSIGNER" sign \
        --key "$pk8" \
        --cert "$cert" \
        --v1-signing-enabled false \
        --v2-signing-enabled true \
        --v3-signing-enabled true \
        --v4-signing-enabled true \
        --out "$signed_apk" \
        "$aligned_apk"

    [[ -f "$idsig_src" ]] || { echo "ERROR: apksigner did not emit v4 signature $idsig_src" >&2; exit 1; }

    verify_out="$("$APKSIGNER" verify --print-certs "$signed_apk")"
    signer_sha256="$(printf '%s\n' "$verify_out" | sed -n 's/.*certificate SHA-256 digest: \([0-9a-fA-F]*\).*/\1/p' | head -n1 | tr '[:upper:]' '[:lower:]')"
    [[ ${#signer_sha256} -eq 64 ]] || { echo "ERROR: Could not extract signer SHA-256 for $mod" >&2; exit 1; }

    # Compress signed APK with Brotli + publish v4 .idsig for GrapheneOS AppStore fs-verity
    pkg_dir="$REPO_DIR/packages/$pkg/$ver_code"
    mkdir -p "$pkg_dir"
    br_path="$pkg_dir/base.apk.br"
    idsig_path="$pkg_dir/base.apk.idsig"
    "$BROTLI" -q "$BROTLI_Q" -f -o "$br_path" "$signed_apk"
    cp "$idsig_src" "$idsig_path"

    apk_sha256="$(sha256sum "$signed_apk" | awk '{print $1}')"
    apk_size="$(stat -c %s "$signed_apk")"
    br_sha256="$(sha256sum "$br_path" | awk '{print $1}')"
    br_size="$(stat -c %s "$br_path")"
    idsig_sha256="$(sha256sum "$idsig_path" | awk '{print $1}')"
    idsig_size="$(stat -c %s "$idsig_path")"

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$pkg" "$mod" "$disp" "$part" "$priv" "$ver_code" "$ver_name" \
        "$apk_sha256" "$apk_size" "$br_sha256" "$br_size" "$idsig_sha256" "$idsig_size" \
        "$signer_sha256" "$min_sdk" "$devf" \
        >> "$UPDATES_TSV"

    echo "  [signed+v4+br] $mod ($pkg) v$ver_name ($ver_code) [$part] -> $((apk_size / 1024)) KB -> $((br_size / 1024)) KB (.br), $((idsig_size / 1024)) KB (.idsig)"
done

REPO_PRIV="$APP_KEY_DIR/repo_ed25519.pem"
REPO_PUB_DER="$PERSISTENT_APP_KEY_DIR/repo_ed25519.pub.der"
REPO_KEYID="$PERSISTENT_APP_KEY_DIR/repo_signify.keyid"
[[ -f "$REPO_PRIV" && -f "$REPO_PUB_DER" && -f "$REPO_KEYID" ]] || {
    echo "ERROR: Missing Signify Ed25519 repo key files in $PERSISTENT_APP_KEY_DIR" >&2
    echo "Run: script/generate-app-keys" >&2
    exit 1
}

# Build metadata.1.0.sjson in native GrapheneOS AppStore format and sign with Signify Ed25519
python3 - "$SJSON_PATH" "$UPDATES_TSV" "$CHANNEL" "$CHANGELOG" "$ALLOW_DOWNGRADE" \
    "$REPO_PRIV" "$REPO_PUB_DER" "$REPO_KEYID" <<'PY'
import base64, json, os, subprocess, sys, tempfile, time

(sjson_path, tsv_path, channel, changelog, allow_downgrade_s,
 priv_pem, pub_der, keyid_path) = sys.argv[1:9]
allow_downgrade = allow_downgrade_s == "1"

if os.path.isfile(sjson_path):
    raw = open(sjson_path, "rb").read()
    # Format: JSON + '\n' + 100 bytes base64 sig + '\n'
    data = json.loads(raw[:-102].decode("utf-8"))
else:
    data = {"time": 0, "packages": {}}

packages = data.setdefault("packages", {})

with open(tsv_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        (pkg, mod, disp, part, priv, ver_code_s, ver_name,
         apk_sha256, apk_size_s, br_sha256, br_size_s, idsig_sha256, idsig_size_s,
         signer_sha256, min_sdk_s, dev_filter) = line.split("\t")

        ver_code = int(ver_code_s)
        existing = packages.get(pkg, {})
        variants = dict(existing.get("variants", {}))

        # Downgrade check against highest version in same channel
        if not allow_downgrade:
            for vc_str, vobj in variants.items():
                if vobj.get("channel", "stable") == channel and ver_code < int(vc_str):
                    sys.stderr.write(
                        f"ERROR: Version downgrade for {pkg}: new {ver_code} < existing {vc_str}\n"
                    )
                    sys.exit(1)

        # Keep latest variant per channel (drop older variants in same channel)
        variants = {
            k: v for k, v in variants.items()
            if v.get("channel", "stable") != channel or k == ver_code_s
        }

        variant = {
            "label": disp,
            "versionName": ver_name,
            "channel": channel,
            "minSdk": int(min_sdk_s),
            "apks": ["base.apk"],
            "apkHashes": [apk_sha256],
            "apkSizes": [int(apk_size_s)],
            "apkBrSizes": [int(br_size_s)],
            "apkBrHashes": [br_sha256],
            "hasV4Signatures": True,
            "v4SignatureSizes": [int(idsig_size_s)],
            "v4SignatureHashes": [idsig_sha256],
        }
        if changelog:
            variant["releaseNotes"] = changelog
        elif ver_code_s in existing.get("variants", {}) and "releaseNotes" in existing["variants"][ver_code_s]:
            variant["releaseNotes"] = existing["variants"][ver_code_s]["releaseNotes"]

        variants[ver_code_s] = variant

        priv_label = "privileged" if priv == "1" else "standard"
        container = {
            "source": "GraphiumOS",
            "description": f"GraphiumOS {disp} (/{part}, {priv_label}). Independently updated via GraphiumOS Apps.",
            "isTopLevel": True,
            "signatures": [signer_sha256],
            "requestUpdateOwnership": True,
            "optOutOfBulkUpdates": (pkg == "app.grapheneos.apps"),
            "variants": variants,
        }
        devices = [d.strip() for d in dev_filter.split(",") if d.strip()]
        if devices:
            container["supportedDevices"] = devices

        packages[pkg] = container

now_ts = int(time.time())
prev_ts = int(data.get("time", 0))
data["time"] = max(now_ts, prev_ts + 1)

json_bytes = json.dumps(data, separators=(",", ":"), sort_keys=True).encode("utf-8")

with tempfile.TemporaryDirectory(dir="/dev/shm") as td:
    msg_file = os.path.join(td, "msg.json")
    sig_file = os.path.join(td, "raw.sig")
    open(msg_file, "wb").write(json_bytes)
    subprocess.check_call([
        "openssl", "pkeyutl", "-sign", "-inkey", priv_pem, "-rawin",
        "-in", msg_file, "-out", sig_file,
    ])
    subprocess.check_call([
        "openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER",
        "-inkey", pub_der, "-rawin", "-in", msg_file, "-sigfile", sig_file,
    ], stdout=subprocess.DEVNULL)
    raw_sig = open(sig_file, "rb").read()
    assert len(raw_sig) == 64

key_id = open(keyid_path, "rb").read()
assert len(key_id) == 8
signify_sig = b"Ed" + key_id + raw_sig
assert len(signify_sig) == 74
b64_sig = base64.b64encode(signify_sig)
assert len(b64_sig) == 100

sjson_bytes = json_bytes + b"\n" + b64_sig + b"\n"
tmp_out = sjson_path + ".tmp"
open(tmp_out, "wb").write(sjson_bytes)
os.replace(tmp_out, sjson_path)
print(f"Published & verified {sjson_path} ({len(packages)} package(s), time={data['time']}, Signify Ed25519)")
PY

if [[ $SERVE_AFTER -eq 1 ]]; then
    exec "$ROOT/script/serve-app-updates.sh" "$REPO_DIR"
fi
