#!/bin/bash
#
# Same flow as frankelbuild.sh, but for the modules you pick from a menu, and WITHOUT deleting the
# previous build output: only what changed is rebuilt (Soong/siso skip everything up to date), and
# the images, target-files and OTA tools are regenerated from it.
#
# Asks up front: the modules, the increment number, the previous build number (for the delta) and
# the key passphrase (checked at once). After the build it makes the signed release and the delta
# and starts script/serve-update.sh, with nobody needed at the keyboard.
#
#   script/frankelbuild-modules.sh            # shows the menu
#   script/frankelbuild-modules.sh 1,3,8      # same selection without the menu
#
# Selection: numbers separated by commas or spaces, ranges like 1-4, "a" for all the apps (1-8),
# "f" for the framework, "q" to quit.

set -e

# Works from anywhere: the build runs from the tree root (this file lives in script/).
cd "$(dirname "$(readlink -f "$0")")/.."

# ==============================
# CONFIG
# ==============================

DEVICE=frankel
OUT_FILE=out/build_date.txt
PREV_FILE=out/build_date.txt.prev
PRODUCT_OUT="out/target/product/$DEVICE"

# ==============================
# MENU
# ==============================

NAMES=(
    "Gdialer"
    "Gclock"
    "Gcontacts"
    "Gcalculator"
    "Gmessages"
    "Gterminal (with termd)"
    "Gfiles"
    "Automation (Automation + AutomationApp)"
    "Settings"
    "Launcher3 (Launcher3QuickStep)"
    "SystemUI"
    "Framework (framework-minus-apex, framework-res, services)"
)
MODULES=(
    "Gdialer"
    "Gclock"
    "Gcontacts"
    "Gcalculator"
    "Gmessages"
    "Gterminal termd"
    "Gfiles"
    "Automation AutomationApp"
    "Settings"
    "Launcher3QuickStep"
    "SystemUI"
    "framework-minus-apex framework-res services"
)

# A build already running holds the output directory's lock: this one would fail after a moment.
if pgrep -f "soong_ui --build-mode" >/dev/null 2>&1; then
    echo "❌ Another build is running (soong_ui). Wait for it to finish or stop it first."
    exit 1
fi

echo "Modules (the rest of the build output is kept):"
for i in "${!NAMES[@]}"; do
    printf "  %2d) %s\n" "$((i + 1))" "${NAMES[$i]}"
done
echo "   a) all the apps (1-8)     f) the framework     q) quit"

SELECTION="$*"
if [ -z "$SELECTION" ]; then
    read -p "Select modules (e.g. 1,3,8): " SELECTION
fi

SELECTED=()
add() {
    local n=$1
    if ! [[ "$n" =~ ^[0-9]+$ ]] || [ "$n" -lt 1 ] || [ "$n" -gt "${#NAMES[@]}" ]; then
        echo "❌ Not a menu number: $n"
        exit 1
    fi
    for s in "${SELECTED[@]}"; do [ "$s" = "$n" ] && return; done
    SELECTED+=("$n")
}

for token in $(echo "$SELECTION" | tr ',' ' '); do
    case "$token" in
        q|Q) echo "Nothing built."; exit 0 ;;
        a|A) for n in 1 2 3 4 5 6 7 8; do add $n; done ;;
        f|F) add 12 ;;
        *-*)
            from=${token%-*}
            to=${token#*-}
            if ! [[ "$from" =~ ^[0-9]+$ && "$to" =~ ^[0-9]+$ ]]; then
                echo "❌ Bad range: $token"; exit 1
            fi
            for ((n = from; n <= to; n++)); do add $n; done
            ;;
        *) add "$token" ;;
    esac
done

if [ ${#SELECTED[@]} -eq 0 ]; then
    echo "❌ Nothing selected."
    exit 1
fi

TARGETS=""
echo "🧩 Selected:"
for n in "${SELECTED[@]}"; do
    echo "   - ${NAMES[$((n - 1))]}"
    TARGETS="$TARGETS ${MODULES[$((n - 1))]}"
done

# ==============================
# STEP 1: BUILD NUMBER LOGIC
# ==============================

export OFFICIAL_BUILD=true
export BUILD_DATETIME=$(TZ=Asia/Kolkata date +%s)

TODAY=$(date +%Y%m%d)
BUILD_NUMBER=""

rm -rf $OUT_FILE
ls releases


read -p "Enter increment number (00-99): " COUNT
COUNT=$(printf "%02d" $COUNT)

echo "📅 Today: $TODAY"
    BUILD_NUMBER="${TODAY}${COUNT}"



echo "🔢 Build number: $BUILD_NUMBER"

mkdir -p out
echo "$BUILD_NUMBER" > "$OUT_FILE"

# ==============================
# STEP 1b: RELEASE QUESTIONS (asked now, used after the build)
# ==============================

# previous build number and the key passphrase, checked right away
source script/release-lib.sh
release_ask "$DEVICE" "$BUILD_NUMBER"

# ==============================
# STEP 2: KEEP PREVIOUS BUILD OUTPUT
# ==============================

# frankelbuild.sh deletes $PRODUCT_OUT here. Not this script: everything that did not change stays.
if [ -d "$PRODUCT_OUT" ]; then
    echo "♻️ Keeping $PRODUCT_OUT (incremental build)"
else
    echo "ℹ️ No previous build directory: this will be a full build"
fi

# ==============================
# STEP 3: ENV SETUP
# ==============================

echo "🔧 Setting up build environment..."

source build/envsetup.sh
lunch ${DEVICE}

# ==============================
# STEP 4: BUILD THE SELECTED MODULES
# ==============================

echo "🧱 Building:$TARGETS"

m -j14 $TARGETS

# The selected modules are in place; this installs them into the images and rebuilds anything else
# that changed since the last build (nothing else is rebuilt if nothing else changed).
echo "🏗️ Building full os (incremental)..."

m -j14

echo "🏗️ Building images..."

m vendorbootimage vendorkernelbootimage target-files-package

# ==============================
# STEP 5: OTA TOOLS
# ==============================

echo "📦 Building OTA tools..."

m otatools-package

# ==============================
# STEP 6: FINALIZE
# ==============================

echo "🔚 Finalizing..."

./script/finalize.sh

# ==============================
# STEP 7: RELEASE, DELTA, SERVE
# ==============================

# Signed release, delta from the previous build and script/serve-update.sh (it does not return);
# the previous-build file is written once the release is done.
echo "🎉 Build completed successfully! Releasing..."
release_run
