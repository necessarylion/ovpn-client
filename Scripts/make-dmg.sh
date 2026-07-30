#!/bin/bash
#
# Packages dist/OVPN Client.app into a distributable .dmg.
#
# The disk image carries the app plus an /Applications symlink, so the usual
# drag-to-install gesture works. The name records the architecture because the app
# is not universal — it bundles the openvpn binary and dylibs of whichever machine
# built it, so arm64 and x86_64 ship as separate images.
#
# Usage: Scripts/make-dmg.sh [--version 1.2.3] [--arch arm64] [--app path/to.app]
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST="$ROOT/dist"

APP="$DIST/OVPN Client.app"
VERSION=""
ARCH=""

step() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\nerror: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'USAGE'
usage: make-dmg.sh [--version VERSION] [--arch ARCH] [--app PATH]

  --version   Version for the file name. Defaults to the app's CFBundleShortVersionString.
  --arch      Architecture for the file name. Defaults to the app binary's own architecture.
  --app       Bundle to package. Defaults to dist/OVPN Client.app.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift ;;
        --arch)    ARCH="${2:-}"; shift ;;
        --app)     APP="${2:-}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

[ -d "$APP" ] || die "no app bundle at '$APP' — run Scripts/build-app.sh first"

APP_NAME="$(basename "$APP" .app)"
EXECUTABLE="$APP/Contents/MacOS/OVPNClient"

[ -x "$EXECUTABLE" ] || die "'$APP' has no executable at Contents/MacOS/OVPNClient"

if [ -z "$VERSION" ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
        "$APP/Contents/Info.plist" 2>/dev/null || true)"
    [ -n "$VERSION" ] || die "could not read CFBundleShortVersionString; pass --version"
fi
VERSION="${VERSION#v}"

# lipo reports the slices actually present, which is the truth about what this bundle
# can run on — more reliable than trusting the builder to pass the right --arch.
if [ -z "$ARCH" ]; then
    ARCH="$(lipo -archs "$EXECUTABLE" 2>/dev/null | tr ' ' '-' || true)"
    [ -n "$ARCH" ] || die "could not determine the architecture of $EXECUTABLE; pass --arch"
fi

DMG="$DIST/OVPN-Client-$VERSION-$ARCH.dmg"
STAGE="$DIST/.dmg-stage"

step "Staging disk image contents"

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"

# ditto rather than cp: it preserves the extended attributes and signature-relevant
# metadata of a signed bundle, which cp -R does not reliably carry across.
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"

info "$APP_NAME.app + Applications symlink"

step "Creating $(basename "$DMG")"

# UDZO keeps the image compressed and read-only, which is what a download should be.
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE" \
    -fs HFS+ \
    -format UDZO \
    -ov \
    -quiet \
    "$DMG"

rm -rf "$STAGE"

[ -s "$DMG" ] || die "hdiutil produced no image at $DMG"

# A DMG whose signature or dylib layout broke during packaging still mounts, so verify
# by mounting it and actually exercising the copy inside — this is the artifact users get.
step "Verifying the packaged app"

MOUNT="$(mktemp -d)"
cleanup() { hdiutil detach "$MOUNT" -quiet -force >/dev/null 2>&1 || true; rm -rf "$MOUNT"; }
trap cleanup EXIT

hdiutil attach "$DMG" -mountpoint "$MOUNT" -nobrowse -quiet -readonly \
    || die "the image could not be mounted"

MOUNTED_APP="$MOUNT/$APP_NAME.app"
[ -d "$MOUNTED_APP" ] || die "the mounted image contains no $APP_NAME.app"

codesign --verify --deep "$MOUNTED_APP" >/dev/null 2>&1 \
    || die "the app inside the image fails codesign --verify"

# openvpn exits nonzero after --version, so judge by the output, not the status.
OPENVPN_VERSION="$("$MOUNTED_APP/Contents/Helpers/openvpn" --version 2>&1 \
    | grep -m1 -E '^OpenVPN [0-9]' || true)"
[ -n "$OPENVPN_VERSION" ] \
    || die "the bundled openvpn inside the image did not run — its dylibs do not resolve"

info "signature verified"
info "$OPENVPN_VERSION"

cleanup
trap - EXIT

SIZE="$(du -h "$DMG" | cut -f1 | tr -d ' ')"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"

cat <<SUMMARY

------------------------------------------------------------------
Built: $DMG
  version:      $VERSION
  architecture: $ARCH
  size:         $SIZE
  sha256:       $SHA
------------------------------------------------------------------
SUMMARY
