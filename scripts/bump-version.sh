#!/bin/bash
# Single-source version bumper for Postmark.
# Updates Config/Version.xcconfig (MARKETING_VERSION + monotonic CURRENT_PROJECT_VERSION).
#
# Usage:
#   scripts/bump-version.sh <patch|minor|major|X.Y.Z> [--tag]
#
# With --tag: verifies a clean working tree, commits Config/Version.xcconfig,
# and creates an annotated git tag `vX.Y.Z`. Push with `git push --follow-tags`
# to trigger the GitHub Actions release workflow.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
XCCONFIG="$ROOT/Config/Version.xcconfig"

if [ $# -lt 1 ]; then
    echo "Usage: $0 <patch|minor|major|X.Y.Z> [--tag]" >&2
    exit 1
fi

BUMP="$1"
DO_TAG=0
if [ "${2:-}" = "--tag" ]; then
    DO_TAG=1
fi

if [ ! -f "$XCCONFIG" ]; then
    echo "❌ Missing $XCCONFIG" >&2
    exit 1
fi

CURRENT_VERSION="$(sed -n 's/^MARKETING_VERSION[[:space:]]*=[[:space:]]*//p' "$XCCONFIG" | tr -d '[:space:]')"
CURRENT_BUILD="$(sed -n 's/^CURRENT_PROJECT_VERSION[[:space:]]*=[[:space:]]*//p' "$XCCONFIG" | tr -d '[:space:]')"

if [ -z "$CURRENT_VERSION" ] || [ -z "$CURRENT_BUILD" ]; then
    echo "❌ Could not parse MARKETING_VERSION / CURRENT_PROJECT_VERSION from $XCCONFIG" >&2
    exit 1
fi

IFS='.' read -r MAJOR MINOR PATCH <<< "$CURRENT_VERSION"
MAJOR="${MAJOR:-0}"
MINOR="${MINOR:-0}"
PATCH="${PATCH:-0}"

case "$BUMP" in
    major)
        NEW_VERSION="$((MAJOR + 1)).0.0"
        ;;
    minor)
        NEW_VERSION="${MAJOR}.$((MINOR + 1)).0"
        ;;
    patch)
        NEW_VERSION="${MAJOR}.${MINOR}.$((PATCH + 1))"
        ;;
    *)
        if [[ ! "$BUMP" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "❌ Invalid version or bump type: $BUMP (expected patch, minor, major, or X.Y.Z)" >&2
            exit 1
        fi
        NEW_VERSION="$BUMP"
        ;;
esac

NEW_BUILD="$((CURRENT_BUILD + 1))"

if [ "$DO_TAG" -eq 1 ]; then
    BRANCH="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
    if [ "$BRANCH" != "main" ]; then
        echo "❌ Releases must be tagged from main (currently on '$BRANCH'). Merge a PR from dev → main first." >&2
        exit 1
    fi
    if [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]; then
        echo "❌ Working tree has uncommitted changes — commit or stash before tagging a release." >&2
        exit 1
    fi
    if git -C "$ROOT" rev-parse "v$NEW_VERSION" >/dev/null 2>&1; then
        echo "❌ Tag v$NEW_VERSION already exists." >&2
        exit 1
    fi
fi

cat > "$XCCONFIG" <<EOF
// Single source of truth for Postmark & PostmarkMail versions.
// Bump via \`make bump-patch\`, \`make bump-minor\`, or \`make bump-major\`.
MARKETING_VERSION = $NEW_VERSION
CURRENT_PROJECT_VERSION = $NEW_BUILD
EOF

echo "✅ Version updated: $CURRENT_VERSION ($CURRENT_BUILD) → $NEW_VERSION ($NEW_BUILD)"

if [ "$DO_TAG" -eq 1 ]; then
    git -C "$ROOT" add Config/Version.xcconfig
    git -C "$ROOT" commit -m "chore: release v$NEW_VERSION (build $NEW_BUILD)"
    git -C "$ROOT" tag -a "v$NEW_VERSION" -m "Postmark v$NEW_VERSION (build $NEW_BUILD)"
    echo "🏷️  Created tag v$NEW_VERSION"
    echo "Next: git push origin main --follow-tags"
fi
