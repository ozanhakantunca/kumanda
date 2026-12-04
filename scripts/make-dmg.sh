#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'HELP'
Usage: scripts/make-dmg.sh

Package the existing dist/Kumanda.app as dist/Kumanda-<VERSION>.dmg (UDZO),
volume name Kumanda, with an /Applications shortcut. Also writes
dist/Kumanda-<VERSION>.dmg.sha256 (shasum -a 256 -c compatible).
Build first with scripts/build-app.sh. This does not notarize the app or DMG.
HELP
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) kumanda_die "Unknown argument: $1 (see --help)." ;;
    esac
done
kumanda_require_macos
for tool in hdiutil codesign shasum; do kumanda_require "$tool"; done
version=$(kumanda_version "$REPO_ROOT")
app="$REPO_ROOT/dist/Kumanda.app"
[ -d "$app" ] || kumanda_die 'dist/Kumanda.app is missing. Run scripts/build-app.sh first.'
codesign --verify --deep --strict "$app" || kumanda_die 'The app signature is invalid; rebuild before packaging.'
app_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[ "$app_version" = "$version" ] || kumanda_die 'App version differs from VERSION; rebuild before packaging.'
stage=$(mktemp -d "$REPO_ROOT/dist/.make-dmg.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/volume"
ditto --noqtn "$app" "$stage/volume/Kumanda.app"
ln -s /Applications "$stage/volume/Applications"
hdiutil create -volname Kumanda -srcfolder "$stage/volume" -format UDZO \
    -ov "$stage/Kumanda-$version.dmg"
hdiutil verify "$stage/Kumanda-$version.dmg"
mv -f "$stage/Kumanda-$version.dmg" "$REPO_ROOT/dist/Kumanda-$version.dmg"
cd "$REPO_ROOT/dist"
shasum -a 256 "Kumanda-$version.dmg" > "$stage/checksum"
mv -f "$stage/checksum" "Kumanda-$version.dmg.sha256"
printf 'Created %s/dist/Kumanda-%s.dmg and .dmg.sha256\n' "$REPO_ROOT" "$version"
