#!/bin/bash
# Build, sign and optionally restart TouchBarPlayer.
#
# The output is a universal binary (x86_64 + arm64) so it runs natively on
# both Intel and Apple silicon MacBook Pro models that have a Touch Bar.
#
# Signing identity:
#   The default name is "TouchBarPlayer Self-Signed". Create it once in
#   Keychain Access (Certificate Assistant → Create a Certificate…,
#   type "Code Signing"), then set Trust → Code Signing to "Always Trust".
#   Or override with:
#       CODESIGN_IDENTITY="Apple Development: you@example.com" ./build.sh
#   Without an identity the app falls back to an ad-hoc signature, which
#   macOS treats as a new app after every rebuild (Automation permission
#   prompts come back).
#
# Usage:
#   ./build.sh              build and sign
#   ./build.sh --restart    build, sign and relaunch the app

set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="TouchBarPlayer"
BUNDLE_ID="local.touchbarplayer"
APP="$APP_NAME.app"
IDENTITY="${CODESIGN_IDENTITY:-TouchBarPlayer Self-Signed}"

# Build into a staging directory first so a failed compile never destroys
# the working app bundle.
BUILD_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/touchbarplayer-build.XXXXXX")
trap 'rm -rf "$BUILD_ROOT"' EXIT
STAGE="$BUILD_ROOT/$APP"
CONTENTS="$STAGE/Contents"

mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
printf 'APPL????' > "$CONTENTS/PkgInfo"
cp Info.plist "$CONTENTS/Info.plist"
cp "$APP_NAME.icns" "$CONTENTS/Resources/$APP_NAME.icns"

echo "compiling (x86_64 + arm64)…"
clang -arch x86_64 -arch arm64 \
    -O2 -Wall -Wextra \
    -fobjc-arc -mmacosx-version-min=11.0 \
    -framework Cocoa \
    -framework QuartzCore \
    -framework CoreText \
    -lz \
    -o "$CONTENTS/MacOS/$APP_NAME" main.m

if security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$IDENTITY\""; then
    echo "signing with \"$IDENTITY\"…"
    codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$STAGE"
else
    echo "warning: signing identity \"$IDENTITY\" not found; using ad-hoc signature." >&2
    echo "         Create it in Keychain Access to keep Automation permissions across rebuilds." >&2
    codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE"
fi

codesign --verify --strict --verbose=2 "$STAGE"

rm -rf "$APP"
mv "$STAGE" "$APP"
echo "built: $PWD/$APP"

if [[ "${1:-}" == "--restart" ]]; then
    # 旧进程没退完就 open 会撞上 LSMultipleInstancesProhibited / 单实例自退，
    # 随后旧进程退出导致守护进程消失。先等旧实例退出，超时才强杀并确认消失。
    pkill -x "$APP_NAME" 2>/dev/null || true
    for _ in $(seq 1 50); do
        if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then break; fi
        sleep 0.1
    done
    if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
        echo "old instance did not exit within 5s; killing" >&2
        pkill -9 -x "$APP_NAME" 2>/dev/null || true
        for _ in $(seq 1 20); do
            if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then break; fi
            sleep 0.1
        done
    fi
    open "$APP"
    echo "restarted"
fi
