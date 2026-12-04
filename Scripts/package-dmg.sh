#!/bin/bash
# Usage: bash Scripts/package-dmg.sh <version>
# Builds the app, then writes build/Dockside-<version>.dmg (drag-to-Applications layout).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?usage: bash Scripts/package-dmg.sh <version>}"
DMG="build/Dockside-${VERSION}.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

bash Scripts/build.sh "$VERSION"

mkdir "$STAGE/volume"
cp -R build/Dockside.app "$STAGE/volume/Dockside.app"
ln -s /Applications "$STAGE/volume/Applications"
# Build the filesystem without attaching a writable image to the host.
hdiutil makehybrid -quiet -hfs -hfs-volume-name Dockside -o "$STAGE/volume.dmg" "$STAGE/volume"
hdiutil convert -quiet "$STAGE/volume.dmg" -format UDZO -o "$STAGE/Dockside.dmg"
mv -f "$STAGE/Dockside.dmg" "$DMG"

echo "Done → $(pwd)/$DMG"
