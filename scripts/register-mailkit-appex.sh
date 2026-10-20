#!/bin/bash
# Leaves exactly ONE registered copy of PostmarkMail.appex with PlugInKit.
#
# Why: every Postmark.app that LaunchServices sees (build/, Xcode DerivedData,
# ~/Applications, /Applications) registers its own PostmarkMail.appex under the
# same bundle id. With more than one registered, Mail picks one while another
# is still "in use" and every message-action request fails with
#   PlugInKit Code=16 "other version in use" → "Extension not found"
# so the MailKit signal silently stops and only the poll runs (2026-10-20:
# 109 failures in 3 days). Xcode-compiled appexes also crash at bootstrap (see
# docs/mailkit-extension-root-cause.md), so a DerivedData copy is never wanted.
#
# Usage: register-mailkit-appex.sh [path/to/Postmark.app]
#   Defaults to /Applications/Postmark.app. If the kept app is missing, all
#   copies are still unregistered (Mail then has none, rather than a broken one).
set -euo pipefail

EXT_ID="ltd.colson.postmark.PostmarkMail"
KEEP_APP="${1:-/Applications/Postmark.app}"
KEEP_APPEX="$KEEP_APP/Contents/PlugIns/PostmarkMail.appex"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Resolve to an absolute path so it compares equal to pluginkit's output.
if [ -d "$KEEP_APPEX" ]; then
    KEEP_APPEX="$(cd "$KEEP_APPEX" && pwd -P)"
fi

removed=0
while IFS= read -r path; do
    [ -n "$path" ] || continue
    [ "$path" = "$KEEP_APPEX" ] && continue
    echo "🧹 Unregistering stale PostmarkMail: $path"
    pluginkit -r "$path" 2>/dev/null || true
    # Also drop the parent app from LaunchServices, or it re-registers the
    # appex on the next database rescan.
    parent="${path%/Contents/PlugIns/PostmarkMail.appex}"
    [ -d "$parent" ] && "$LSREGISTER" -u "$parent" 2>/dev/null || true
    removed=$((removed + 1))
done < <(pluginkit -mAvvv -i "$EXT_ID" 2>/dev/null | sed -n 's/^[[:space:]]*Path = //p')

if [ -d "$KEEP_APPEX" ]; then
    pluginkit -a "$KEEP_APPEX"
    echo "✅ PostmarkMail registered from: $KEEP_APPEX"
else
    echo "⚠️  $KEEP_APPEX not found — no PostmarkMail copy left registered"
fi

# A running appex instance from a replaced or removed registration holds the
# "in use" slot. Kill it; Mail respawns the extension on demand. Skipped when
# nothing changed, so a plain rebuild leaves a healthy instance alone.
# RESTART_APPEX=1 forces it (`make install` sets it: same path, new bundle).
if { [ "$removed" -gt 0 ] || [ "${RESTART_APPEX:-0}" = 1 ]; } &&
    pkill -f "/PostmarkMail.appex/Contents/MacOS/PostmarkMail" 2>/dev/null; then
    echo "🔄 Stopped running PostmarkMail instance (Mail relaunches it on demand)"
fi

if [ "$removed" -gt 0 ] && pgrep -xq Mail; then
    echo "ℹ️  Mail is running with stale registrations cached — quit and reopen Mail."
fi
