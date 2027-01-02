#!/bin/bash
# Prints the file name for a release of the current version and build. A
# published file is never replaced, as the feed people have may still offer it.
# A newer build of the same version gets a name of its own.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
eval "$("$ROOT/scripts/project-version.py" --format shell)"
NAME="Archify-$ARCHIFY_VERSION.zip"
if grep -qF "/$NAME\"" "$ROOT/appcast.xml"; then
    NAME="Archify-$ARCHIFY_VERSION-$ARCHIFY_BUILD.zip"
fi
echo "$NAME"
