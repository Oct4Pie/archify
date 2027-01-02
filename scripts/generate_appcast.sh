#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <archives-directory> <github-release-tag>" >&2
    echo "Example: $0 ./release-updates v1.5.0" >&2
    exit 64
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCHIVES_DIR="$(cd "$1" && pwd)"
RELEASE_TAG="$2"
ACCOUNT="com.oct4pie.archify"
REPOSITORY="Oct4Pie/archify"
TOOLS_DERIVED_DATA="${ARCHIFY_SPARKLE_DERIVED_DATA:-$ROOT/.sparkle-tools}"

VERSION_SETTINGS="$("$ROOT/scripts/project-version.py" --format shell)"
eval "$VERSION_SETTINGS"
ARCHIVE="$ARCHIVES_DIR/$("$ROOT/scripts/archive-name.sh")"
if [[ ! -f "$ARCHIVE" ]]; then
    echo "Missing release archive: $ARCHIVE" >&2
    exit 65
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# The feed may only offer this exact archive, so check the app inside it.
/usr/bin/ditto -x -k "$ARCHIVE" "$WORK_DIR/app"
"$ROOT/scripts/qualify-release.sh" --expect-notarized "$WORK_DIR/app/archify.app"

echo "Resolving Sparkle tools..."
resolve_args=(
    -resolvePackageDependencies
    -project "$ROOT/archify.xcodeproj"
    -scheme archify
    -derivedDataPath "$TOOLS_DERIVED_DATA"
)
xcodebuild "${resolve_args[@]}" >/dev/null

SPARKLE_BIN="$TOOLS_DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin"
GENERATE_APPCAST="$SPARKLE_BIN/generate_appcast"
GENERATE_KEYS="$SPARKLE_BIN/generate_keys"
SIGN_UPDATE="$SPARKLE_BIN/sign_update"

for tool in "$GENERATE_APPCAST" "$GENERATE_KEYS" "$SIGN_UPDATE"; do
    if [[ ! -x "$tool" ]]; then
        echo "Missing Sparkle tool: $tool" >&2
        exit 66
    fi
done

EXPECTED_PUBLIC_KEY="$(
    /usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$ROOT/archify/Info.plist"
)"
KEYCHAIN_PUBLIC_KEY="$(
    "$GENERATE_KEYS" --account "$ACCOUNT" -p
)"

if [[ "$EXPECTED_PUBLIC_KEY" != "$KEYCHAIN_PUBLIC_KEY" ]]; then
    echo "Sparkle Keychain key does not match archify/Info.plist." >&2
    echo "Expected: $EXPECTED_PUBLIC_KEY" >&2
    echo "Found:    $KEYCHAIN_PUBLIC_KEY" >&2
    exit 67
fi

FEED="$ARCHIVES_DIR/appcast.xml"
cp "$ROOT/appcast.xml" "$FEED"

DOWNLOAD_PREFIX="https://github.com/$REPOSITORY/releases/download/$RELEASE_TAG/"
RELEASE_LINK="https://github.com/$REPOSITORY/releases/tag/$RELEASE_TAG"

echo "Generating and signing appcast..."
appcast_args=(
    --account "$ACCOUNT"
    --download-url-prefix "$DOWNLOAD_PREFIX"
    --release-notes-url-prefix "$DOWNLOAD_PREFIX"
    --link "$RELEASE_LINK"
    --maximum-versions 0
    -o "$FEED"
)
"$GENERATE_APPCAST" "${appcast_args[@]}" "$ARCHIVES_DIR"

"$SIGN_UPDATE" --account "$ACCOUNT" "$FEED" >/dev/null
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$FEED"

SIGNATURE="$(
    "$ROOT/scripts/check-appcast.py" \
        --feed "$FEED" \
        --published "$ROOT/appcast.xml" \
        --archive "$ARCHIVE" \
        --version "$ARCHIFY_VERSION" \
        --build "$ARCHIFY_BUILD" \
        --url "$DOWNLOAD_PREFIX$(basename "$ARCHIVE")" \
        --link "$RELEASE_LINK"
)"
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$ARCHIVE" "$SIGNATURE"

echo
echo "The new feed is ready, and the published one has not changed:"
echo "  $FEED"
echo "First upload the archive, so that this link works:"
echo "  $DOWNLOAD_PREFIX$(basename "$ARCHIVE")"
echo "Then replace appcast.xml in the repository with the new feed."
