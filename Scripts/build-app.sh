#!/bin/bash
#
# Builds a complete, runnable "OVPN Client.app" into dist/.
#
# The bundle is self-contained: it carries the privileged helper (ovpnhelper), the
# openvpn binary and every non-system dylib openvpn needs. Contents/Helpers is what
# HelperInstaller dittos to /Library/Application Support/OVPNClient, so the dylib
# references are rewritten to @loader_path-relative paths — they must resolve from
# wherever that directory ends up, not from Homebrew's prefix.
#
# Usage: Scripts/build-app.sh [--debug]
#        OPENVPN_BIN=/path/to/openvpn Scripts/build-app.sh
#
set -euo pipefail

# ---------------------------------------------------------------- arguments ---

CONFIGURATION=release

usage() {
    cat <<'USAGE'
usage: build-app.sh [--debug]

  --debug   Build the debug configuration (default: release).

environment:
  OPENVPN_BIN   Path to the openvpn binary to vendor. Autodetected when unset.
  APP_VERSION   Marketing version to stamp into Info.plist. Left as-is when unset.
  APP_BUILD     Build number to stamp into Info.plist. Defaults to APP_VERSION.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --debug) CONFIGURATION=debug ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument '$1'" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# ------------------------------------------------------------------- layout ---

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

DIST="$ROOT/dist"
APP="$DIST/OVPN Client.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
HELPERS="$CONTENTS/Helpers"
LIBDIR="$HELPERS/lib"
WORK="$DIST/.build-app"

INFO_PLIST_SRC="$ROOT/Resources/Info.plist"

step() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\nerror: %s\n' "$*" >&2; exit 1; }

[ -f "$INFO_PLIST_SRC" ] || die "missing $INFO_PLIST_SRC"

# ------------------------------------------------------- locate openvpn ---

step "Locating openvpn"

find_openvpn() {
    if [ -n "${OPENVPN_BIN:-}" ]; then
        [ -x "$OPENVPN_BIN" ] || die "OPENVPN_BIN='$OPENVPN_BIN' is not an executable file"
        printf '%s\n' "$OPENVPN_BIN"
        return 0
    fi

    local candidate
    for candidate in \
        /opt/homebrew/opt/openvpn/sbin/openvpn \
        /usr/local/opt/openvpn/sbin/openvpn
    do
        if [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
    done

    local prefix
    prefix="$(brew --prefix openvpn 2>/dev/null || true)"
    if [ -n "$prefix" ] && [ -x "$prefix/sbin/openvpn" ]; then
        printf '%s\n' "$prefix/sbin/openvpn"
        return 0
    fi

    candidate="$(command -v openvpn 2>/dev/null || true)"
    if [ -n "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi

    return 1
}

OPENVPN_SRC="$(find_openvpn)" || die "could not find an openvpn binary.

Install it with:

    brew install openvpn

or point the build at an existing one:

    OPENVPN_BIN=/path/to/openvpn Scripts/build-app.sh"

info "openvpn: $OPENVPN_SRC"

# -------------------------------------------------------------- swift build ---

step "Building Swift products ($CONFIGURATION)"

# ovpnhelper first: it has no AppKit/SwiftUI surface, so if the tree is broken at all
# the failure shows up here with a much smaller haystack.
swift build -c "$CONFIGURATION" --package-path "$ROOT" --product ovpnhelper
swift build -c "$CONFIGURATION" --package-path "$ROOT" --product OVPNClient

BIN_PATH="$(swift build -c "$CONFIGURATION" --package-path "$ROOT" --show-bin-path)"
info "bin path: $BIN_PATH"

[ -x "$BIN_PATH/OVPNClient" ] || die "$BIN_PATH/OVPNClient was not produced"
[ -x "$BIN_PATH/ovpnhelper" ] || die "$BIN_PATH/ovpnhelper was not produced"

# ----------------------------------------------------------------- assemble ---

step "Assembling bundle"

rm -rf "$APP" "$WORK"
mkdir -p "$MACOS" "$RESOURCES" "$LIBDIR" "$WORK"

cp "$BIN_PATH/OVPNClient" "$MACOS/OVPNClient"
cp "$INFO_PLIST_SRC" "$CONTENTS/Info.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"

# The release workflow stamps the version from the git tag, so the plist in the repo does
# not have to be edited for every release. A local build passes nothing and keeps its
# committed values. This happens before signing — a later plist edit would break the
# bundle signature.
if [ -n "${APP_VERSION:-}" ]; then
    VERSION="${APP_VERSION#v}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
        "$CONTENTS/Info.plist" >/dev/null || die "could not stamp CFBundleShortVersionString"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${APP_BUILD:-$VERSION}" \
        "$CONTENTS/Info.plist" >/dev/null || die "could not stamp CFBundleVersion"
    info "version: $VERSION (build ${APP_BUILD:-$VERSION})"
fi

cp "$BIN_PATH/ovpnhelper" "$HELPERS/ovpnhelper"
cp "$OPENVPN_SRC" "$HELPERS/openvpn"
chmod u+w,a+x "$HELPERS/ovpnhelper" "$HELPERS/openvpn" "$MACOS/OVPNClient"

info "$(basename "$APP")/Contents/{MacOS,Resources,Helpers}"

# --------------------------------------------------- vendor openvpn's dylibs ---

step "Vendoring openvpn's dylibs"

# Dependency list of a Mach-O file, one path per line, excluding its own LC_ID_DYLIB.
deps_of() {
    local file="$1" own
    own="$(otool -D "$file" 2>/dev/null | tail -n +2 | head -1 || true)"
    otool -L "$file" | tail -n +2 | awk '{print $1}' | while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        [ "$dep" = "$own" ] && continue
        printf '%s\n' "$dep"
    done
}

rpaths_of() {
    otool -l "$1" | awk '/cmd LC_RPATH/{want=1} want && $1=="path"{print $2; want=0}'
}

# install_name_tool always warns that it is invalidating the code signature, which is
# expected here (everything is re-signed below). Drop that line, keep every other one.
rewrite() {
    local output
    if ! output="$(install_name_tool "$@" 2>&1)"; then
        printf '%s\n' "$output" >&2
        die "install_name_tool $* failed"
    fi
    printf '%s' "$output" \
        | grep -v 'will invalidate the code signature' \
        | grep . >&2 || true
}

# Turns a raw LC_LOAD_DYLIB string into an absolute path on this machine.
resolve_dep() {
    local dep="$1" owner="$2" ownerdir base rp candidate
    ownerdir="$(dirname "$owner")"
    case "$dep" in
        @loader_path/*)     printf '%s\n' "$ownerdir/${dep#@loader_path/}"; return 0 ;;
        @executable_path/*) printf '%s\n' "$ownerdir/${dep#@executable_path/}"; return 0 ;;
        @rpath/*)
            base="${dep#@rpath/}"
            while IFS= read -r rp; do
                [ -n "$rp" ] || continue
                case "$rp" in
                    @loader_path*)     candidate="$ownerdir/${rp#@loader_path}/$base" ;;
                    @executable_path*) candidate="$ownerdir/${rp#@executable_path}/$base" ;;
                    *)                 candidate="$rp/$base" ;;
                esac
                if [ -f "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
            done <<RPATHS
$(rpaths_of "$owner")
RPATHS
            return 1 ;;
        /*) printf '%s\n' "$dep"; return 0 ;;
        *)  return 1 ;;
    esac
}

# Breadth-first walk over the real dependency graph — openvpn's dylib set differs
# between machines and Homebrew revisions, so nothing here may be hardcoded.
# Queue entries are "<file to rewrite>|<path it was copied from>"; the origin is
# needed to resolve @loader_path/@rpath references the way dyld originally would.
queue=("$HELPERS/openvpn|$OPENVPN_SRC")
vendored=""

queue_index=0
while [ "$queue_index" -lt "${#queue[@]}" ]; do
    entry="${queue[$queue_index]}"
    queue_index=$((queue_index + 1))

    target="${entry%%|*}"
    origin="${entry##*|}"

    # openvpn sits one level above lib/; the dylibs sit inside it.
    if [ "$target" = "$HELPERS/openvpn" ]; then ref_prefix="lib/"; else ref_prefix=""; fi

    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        case "$dep" in
            /usr/lib/*|/System/*) continue ;;   # shipped with macOS, never vendor
            @loader_path/*) continue ;;         # already pointing inside the bundle
        esac

        real="$(resolve_dep "$dep" "$origin")" \
            || die "cannot resolve dylib reference '$dep' needed by $origin"
        [ -f "$real" ] || die "dylib '$dep' needed by $origin resolves to '$real', which does not exist"

        base="$(basename "$real")"

        if ! printf '%s\n' "$vendored" | grep -qxF "$base"; then
            cp "$real" "$LIBDIR/$base"
            chmod u+w "$LIBDIR/$base"
            rewrite -id "@loader_path/$base" "$LIBDIR/$base"
            vendored="$vendored
$base"
            queue+=("$LIBDIR/$base|$real")
            info "vendored $base  (from $real)"
        fi

        rewrite -change "$dep" "@loader_path/$ref_prefix$base" "$target"
    done <<DEPS
$(deps_of "$target")
DEPS
done

DYLIB_COUNT="$(printf '%s\n' "$vendored" | grep -c . || true)"
info "$DYLIB_COUNT dylib(s) in Contents/Helpers/lib"

# -------------------------------------------------------------------- verify ---

step "Verifying dylib references"

BUNDLED_MACHO=("$HELPERS/openvpn")
while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    BUNDLED_MACHO+=("$lib")
done <<LIBS
$(find "$LIBDIR" -type f -name '*.dylib' 2>/dev/null)
LIBS

verify_failed=0
for macho in "${BUNDLED_MACHO[@]}"; do
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        case "$dep" in
            /usr/lib/*|/System/*|@loader_path/*) ;;
            *)
                printf '    UNRESOLVED: %s -> %s\n' "${macho#$APP/}" "$dep"
                verify_failed=1
                ;;
        esac
    done <<DEPS
$(deps_of "$macho")
DEPS
done

[ "$verify_failed" -eq 0 ] \
    || die "bundled binaries still reference dylibs outside the bundle (see UNRESOLVED above)"

info "all references are @loader_path-relative or system paths"

# ----------------------------------------------------------------- codesign ---

# Deep to shallow: signing an inner binary after the outer bundle would invalidate
# the outer signature. install_name_tool has also just broken Homebrew's own ad-hoc
# signatures, and on Apple Silicon an invalidly signed binary is killed on exec —
# so signing has to happen before the openvpn smoke test below.
step "Ad-hoc codesigning"

sign() { codesign --force --sign - --timestamp=none "$1" >/dev/null 2>&1 || die "codesign failed for $1"; }

while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    sign "$lib"
done <<LIBS
$(find "$LIBDIR" -type f -name '*.dylib' 2>/dev/null)
LIBS
sign "$HELPERS/openvpn"
sign "$HELPERS/ovpnhelper"
sign "$MACOS/OVPNClient"

# ------------------------------------------------------------- icon (best effort) ---

# The icon is drawn as geometry by Scripts/make-icon.swift, so the repo carries no binary
# design assets and every size stays crisp. If any of this fails the bundle simply ships
# without an icon — CFBundleIconFile is only added once the .icns actually exists, so there
# is never a dangling reference.
generate_icon() {
    command -v swift >/dev/null 2>&1 || return 1
    command -v iconutil >/dev/null 2>&1 || return 1
    [ -f "$ROOT/Scripts/make-icon.swift" ] || return 1

    local iconset="$WORK/AppIcon.iconset"

    swift "$ROOT/Scripts/make-icon.swift" "$iconset" >/dev/null 2>&1 || return 1
    [ -s "$iconset/icon_512x512@2x.png" ] || return 1

    iconutil -c icns "$iconset" -o "$RESOURCES/AppIcon.icns" >/dev/null 2>&1 || return 1
    [ -s "$RESOURCES/AppIcon.icns" ] || return 1

    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" \
        "$CONTENTS/Info.plist" >/dev/null 2>&1 || return 1
    return 0
}

step "Generating app icon"
ICON_STATUS="none"
if generate_icon; then
    ICON_STATUS="AppIcon.icns"
    info "Contents/Resources/AppIcon.icns (CFBundleIconFile = AppIcon)"
else
    rm -f "$RESOURCES/AppIcon.icns"
    info "skipped — bundle ships without an icon (CFBundleIconFile not set)"
fi

# The Info.plist changed after the executables were signed, so re-sign the whole
# bundle last. This is also the outermost signature.
step "Signing bundle"
sign "$APP"
codesign --verify --deep "$APP" >/dev/null 2>&1 || die "codesign --verify failed for $APP"
info "ad-hoc signature verified"

# ------------------------------------------------------- openvpn smoke test ---

step "Checking the bundled openvpn runs"

# openvpn exits nonzero after --version, so judge by the output, not the status.
VERSION_OUTPUT="$("$HELPERS/openvpn" --version 2>&1 || true)"
OPENVPN_VERSION="$(printf '%s\n' "$VERSION_OUTPUT" | grep -m1 -E '^OpenVPN [0-9]' || true)"

if [ -z "$OPENVPN_VERSION" ]; then
    printf '%s\n' "$VERSION_OUTPUT" | sed 's/^/    /'
    die "the bundled openvpn did not print a version line — its dylibs do not resolve"
fi

info "$OPENVPN_VERSION"

rm -rf "$WORK"

# ------------------------------------------------------------------ summary ---

cat <<SUMMARY

------------------------------------------------------------------
Built: $APP
  configuration:   $CONFIGURATION
  openvpn:         $OPENVPN_VERSION
                   (vendored from $OPENVPN_SRC)
  bundled dylibs:  $DYLIB_COUNT in Contents/Helpers/lib
  icon:            $ICON_STATUS
  signature:       ad-hoc (codesign --sign -)

Launch it with:

  open "$APP"
------------------------------------------------------------------
SUMMARY
