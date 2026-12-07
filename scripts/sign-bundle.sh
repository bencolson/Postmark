#!/bin/bash
# Signs Postmark.app inside-out: Sparkle.framework (XPCs → Autoupdate →
# Updater.app → framework), PostmarkMail.appex (sandboxed entitlements),
# and finally Postmark.app (host entitlements).
#
# Usage:
#   scripts/sign-bundle.sh <path/to/Postmark.app> [signing-identity]
#   Omit signing-identity (or pass "-") for ad-hoc local signing.
set -euo pipefail

APP_BUNDLE="${1:?usage: sign-bundle.sh <Postmark.app> [identity]}"
IDENTITY="${2:--}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

EXTRA_FLAGS=()
if [ "$IDENTITY" != "-" ]; then
    EXTRA_FLAGS+=(--options runtime --timestamp)
fi

sign_item() {
    local target="$1"
    shift
    if [ -e "$target" ]; then
        codesign --force "${EXTRA_FLAGS[@]}" "$@" --sign "$IDENTITY" "$target"
    fi
}

# 1. Sparkle.framework (inside-out for hardened runtime + notarization)
SPARKLE="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE" ]; then
    SPARKLE_VER="$SPARKLE/Versions/B"
    [ -d "$SPARKLE_VER" ] || SPARKLE_VER="$SPARKLE/Versions/Current"
    if [ -d "$SPARKLE_VER/XPCServices" ]; then
        for xpc in "$SPARKLE_VER/XPCServices"/*.xpc; do
            [ -d "$xpc" ] && sign_item "$xpc"
        done
    fi
    sign_item "$SPARKLE_VER/Autoupdate"
    sign_item "$SPARKLE_VER/Updater.app"
    sign_item "$SPARKLE"
fi

# 2. PostmarkMail.appex (own sandboxed entitlements)
APPEX="$APP_BUNDLE/Contents/PlugIns/PostmarkMail.appex"
if [ -d "$APPEX" ]; then
    sign_item "$APPEX" --entitlements "$ROOT/PostmarkMail/PostmarkMail.entitlements"
fi

# 3. Host app bundle
sign_item "$APP_BUNDLE" --entitlements "$ROOT/Postmark/Entitlements/Postmark.entitlements"

codesign --verify --deep --strict "$APP_BUNDLE"
echo "✅ Signed + verified: $APP_BUNDLE"
