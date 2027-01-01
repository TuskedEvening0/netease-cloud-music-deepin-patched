#!/usr/bin/env bash
# Build a self-contained AppImage of the patched NetEase Cloud Music client.
#
# This build is distribution independent: it compiles QCEF, TagLib 1.x and the
# small VLC/GConf compatibility libraries directly and bundles the runtime
# library closure of the current system.  It never invokes a package manager.
# A missing command, header, plugin or runtime library is reported and the
# build stops.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd -P)
REPO_DIR=$(cd -- "$SCRIPT_DIR/.." >/dev/null && pwd -P)
APP_ID=netease-cloud-music
APP_REL=usr/opt/netease/netease-cloud-music

TAGLIB_VERSION=1.13.1
TAGLIB_TARBALL="taglib-${TAGLIB_VERSION}.tar.gz"
TAGLIB_URL="https://github.com/taglib/taglib/releases/download/v${TAGLIB_VERSION}/${TAGLIB_TARBALL}"
TAGLIB_SHA256=c8da2b10f1bfec2cd7dbfcd33f4a2338db0765d851a50583d410bacf055cfd0b
APPIMAGETOOL_URL=https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

usage() {
    cat <<'EOF'
Usage: build-appimage.sh [options]

Build a NetEase Cloud Music 1.2.0.3 (Deepin, patched) AppImage on the current
Linux distribution.

Options:
  --output FILE    AppImage output path (default: <repo>/out/<pkgname>-<ver>-x86_64.AppImage).
  --work-dir DIR   Use DIR for temporary build files and keep it.
  --keep-work      Keep the automatically created temporary build directory.
  --help           Show this help.

This script never calls apt, zypper, dnf, pacman or another package manager.
Missing required commands are listed together and the script stops.

Required commands:
  python3, a C/C++ compiler (CC/CXX or cc/c++ or gcc/g++), cmake, make,
  pkg-config, patch, ldd, sha256sum, tar, uname, file, gzip.

Required headers/libraries/plugins:
  Qt 5 development files for Core, DBus, Gui, Network, Widgets, Qml,
  WebChannel, X11Extras, Sql and Xml, plus the Qt 5 Gui private headers
  (QtGui/private/qguiapplication_p.h);
  VLC libvlc headers and the VLC plugin headers (vlc/plugins/vlc_common.h);
  VLC runtime and plugins, GTK 2, NSS, PulseAudio, ALSA, CUPS and the X11/GL
  runtime libraries needed by the client and CEF.

Sources:
  Files named in PKGBUILD's source=() are reused when present next to
  PKGBUILD, otherwise downloaded from their upstream URLs into the temporary
  build directory.  TagLib 1.13.1 is downloaded and built from source so
  libtag.so.1 exists even on distributions that only ship TagLib 2.  curl or
  wget is needed only when something has to be downloaded.
  appimagetool is taken from PATH (or the APPIMAGETOOL environment variable)
  when available; otherwise it is downloaded into the temporary directory.

Portability:
  The bundled libraries impose the build host's glibc floor.  The floor is
  printed at the end.  To obtain one AppImage that runs on older and newer
  distributions, run this script on the oldest distribution you want to
  support (for example Debian 13).
EOF
}

OUTPUT=
WORK_DIR=
KEEP_WORK=0
while [ $# -gt 0 ]; do
    case "$1" in
        --output)
            [ $# -ge 2 ] || die "--output needs a file"
            OUTPUT=$2; shift 2 ;;
        --work-dir)
            [ $# -ge 2 ] || die "--work-dir needs a directory"
            WORK_DIR=$2; shift 2 ;;
        --keep-work) KEEP_WORK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

# ---------------------------------------------------------------------------
# Early checks: only commands, headers and plugins are checked here.  Nothing
# is installed or searched for in package repositories.
# ---------------------------------------------------------------------------
missing=()
for tool in python3 cmake make pkg-config patch ldd sha256sum tar uname file gzip; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done

C_COMPILER=${CC:-}
if [ -z "$C_COMPILER" ]; then
    C_COMPILER=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
else
    command -v "$C_COMPILER" >/dev/null 2>&1 || missing+=("CC=$C_COMPILER")
fi
[ -n "$C_COMPILER" ] || missing+=("C compiler (cc or gcc)")

CXX_COMPILER=${CXX:-}
if [ -z "$CXX_COMPILER" ]; then
    CXX_COMPILER=$(command -v c++ 2>/dev/null || command -v g++ 2>/dev/null || true)
else
    command -v "$CXX_COMPILER" >/dev/null 2>&1 || missing+=("CXX=$CXX_COMPILER")
fi
[ -n "$CXX_COMPILER" ] || missing+=("C++ compiler (c++ or g++)")

if [ ${#missing[@]} -gt 0 ]; then
    die "missing required commands: ${missing[*]}"
fi

if [ "$(uname -m)" != x86_64 ]; then
    die "unsupported architecture: $(uname -m) (the 1.2.0.3 binary and its CEF bundle are x86_64)"
fi

missing_qt=()
for module in Qt5Core Qt5DBus Qt5Gui Qt5Network Qt5Widgets Qt5Qml Qt5WebChannel \
              Qt5X11Extras Qt5Sql Qt5Xml; do
    pkg-config --exists "$module" || missing_qt+=("$module")
done
if [ ${#missing_qt[@]} -gt 0 ]; then
    die "missing Qt 5 development modules (pkg-config): ${missing_qt[*]}"
fi

VLC_INCLUDE=
for directory in /usr/include /usr/local/include; do
    if [ -f "$directory/vlc/vlc.h" ] && [ -f "$directory/vlc/plugins/vlc_common.h" ]; then
        VLC_INCLUDE=$directory
        break
    fi
done
if [ -z "$VLC_INCLUDE" ]; then
    die "missing VLC headers: vlc/vlc.h and vlc/plugins/vlc_common.h are required"
fi

export CC="$C_COMPILER"
export CXX="$CXX_COMPILER"
JOBS=$(python3 -c 'import os; print(os.cpu_count() or 2)')

[ -f "$REPO_DIR/PKGBUILD" ] || die "PKGBUILD not found in $REPO_DIR"
read_pkgvar() {
    sed -n "s/^$1=//p" "$REPO_DIR/PKGBUILD" | head -n 1 | tr -d "\"'"
}
PKGNAME=$(read_pkgvar pkgname)
PKGVER=$(read_pkgvar pkgver)
PKGREL=$(read_pkgvar pkgrel)
DEB_NAME=$(read_pkgvar _debname)
QCEF_VERSION=$(read_pkgvar _qcefver)
CEF_COMMIT=$(read_pkgvar _cef_binary_commit)
[ -n "$PKGNAME" ] && [ -n "$PKGVER" ] && [ -n "$PKGREL" ] \
    || die "could not read pkgname/pkgver/pkgrel from PKGBUILD"
[ -n "$DEB_NAME" ] && [ -n "$QCEF_VERSION" ] && [ -n "$CEF_COMMIT" ] \
    || die "could not read _debname/_qcefver/_cef_binary_commit from PKGBUILD"
QCEF_TARBALL="qcef-${QCEF_VERSION}.tar.gz"
CEF_ZIP="cef-binary-${CEF_COMMIT}.zip"

if [ -z "$OUTPUT" ]; then
    OUTPUT="$REPO_DIR/out/${PKGNAME}-${PKGVER}-${PKGREL}-x86_64.AppImage"
fi
mkdir -p "$(dirname -- "$OUTPUT")"
OUTPUT=$(cd -- "$(dirname -- "$OUTPUT")" >/dev/null && pwd -P)/$(basename -- "$OUTPUT")

CREATED_WORK=0
if [ -n "$WORK_DIR" ]; then
    mkdir -p "$WORK_DIR"
    WORK_DIR=$(cd -- "$WORK_DIR" >/dev/null && pwd -P)
    [ -z "$(ls -A -- "$WORK_DIR")" ] || die "--work-dir must be empty: $WORK_DIR"
else
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/netease-appimage.XXXXXX")
    CREATED_WORK=1
fi

cleanup() {
    status=$?
    if [ "$CREATED_WORK" -eq 1 ] && [ "$KEEP_WORK" -eq 0 ]; then
        rm -rf -- "$WORK_DIR"
    else
        printf 'temporary build directory kept: %s\n' "$WORK_DIR" >&2
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# A tiny CMake project verifies that Qt's private GUI headers are installed and
# that QCEF's private-header include (<QtGui/private/qguiapplication_p.h>) can
# actually be compiled.  Without this, QCEF would fail halfway through a long
# build with a less helpful compiler error.
QT_PROBE="$WORK_DIR/qt5-private-check"
mkdir -p "$QT_PROBE"
cat > "$QT_PROBE/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.10)
project(qt5_private_check CXX)
find_package(Qt5Gui REQUIRED)
if(NOT Qt5Gui_PRIVATE_INCLUDE_DIRS)
  message(FATAL_ERROR "Qt5Gui_PRIVATE_INCLUDE_DIRS is empty; Qt 5 Gui private headers are missing")
endif()
set(private_header_found FALSE)
foreach(dir IN LISTS Qt5Gui_PRIVATE_INCLUDE_DIRS)
  if(EXISTS "${dir}/QtGui/private/qguiapplication_p.h" OR EXISTS "${dir}/private/qguiapplication_p.h")
    set(private_header_found TRUE)
  endif()
endforeach()
if(NOT private_header_found)
  message(FATAL_ERROR "QtGui/private/qguiapplication_p.h was not found in Qt5Gui_PRIVATE_INCLUDE_DIRS")
endif()
EOF
if ! cmake -S "$QT_PROBE" -B "$QT_PROBE/build" > "$WORK_DIR/qt5-private-check.log" 2>&1; then
    tail -n 20 "$WORK_DIR/qt5-private-check.log" >&2 || true
    die "Qt 5 Gui private headers are missing or unusable (QtGui/private/qguiapplication_p.h)"
fi

log "Temporary build directory: $WORK_DIR"

download_file() {
    local url=$1 out=$2
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --connect-timeout 20 -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$out" "$url"
    else
        die "missing command: curl or wget (needed to download $url)"
    fi
}

# ---------------------------------------------------------------------------
# Fetch and verify upstream sources.  The PKGBUILD remains the single source
# of truth for the 1.2.0.3 deb, QCEF and CEF archives and their checksums.
# ---------------------------------------------------------------------------
log "Preparing sources"
SRC_DIR="$WORK_DIR/src"
mkdir -p "$SRC_DIR"
SRC_MANIFEST="$WORK_DIR/sources.tsv"
{
    bash -c '
        set -e
        source "$1"
        if [ "${#source[@]}" -ne "${#sha256sums[@]}" ]; then
            echo "PKGBUILD source and sha256sums arrays have different lengths" >&2
            exit 1
        fi
        for i in "${!source[@]}"; do
            entry=${source[$i]}
            if [[ $entry == *::* ]]; then
                name=${entry%%::*}
                url=${entry#*::}
            else
                name=${entry##*/}
                url=$entry
            fi
            printf "%s\t%s\t%s\n" "$name" "$url" "${sha256sums[$i]}"
        done
    ' _ "$REPO_DIR/PKGBUILD"
    printf '%s\t%s\t%s\n' "$TAGLIB_TARBALL" "$TAGLIB_URL" "$TAGLIB_SHA256"
} > "$SRC_MANIFEST"

while IFS=$'\t' read -r name url sha; do
    [ -n "$name" ] || continue
    case "$name" in
        */*) die "unexpected path in source name: $name" ;;
    esac
    dest="$SRC_DIR/$name"
    if [ -f "$REPO_DIR/$name" ]; then
        ln -s "$REPO_DIR/$name" "$dest"
    else
        case "$url" in
            http://*|https://*)
                log "Downloading $name"
                download_file "$url" "$dest"
                ;;
            *)
                die "missing source file: $name"
                ;;
        esac
    fi
    if [ "$sha" != SKIP ] && [ -n "$sha" ]; then
        read -r got _ < <(sha256sum "$dest")
        [ "$got" = "$sha" ] || die "sha256 mismatch for $name (want $sha, got $got)"
    fi
done < "$SRC_MANIFEST"

for source_file in "$DEB_NAME" "$QCEF_TARBALL" "$CEF_ZIP" "$TAGLIB_TARBALL"; do
    [ -f "$SRC_DIR/$source_file" ] || die "source archive was not prepared: $source_file"
done

python3 "$SCRIPT_DIR/extract-sources.py" \
    --work-dir "$WORK_DIR" \
    --deb "$SRC_DIR/$DEB_NAME" \
    --deb-dest "$WORK_DIR/debroot" \
    --qcef "$SRC_DIR/$QCEF_TARBALL" \
    --qcef-dest "$WORK_DIR/qcef" \
    --cef "$SRC_DIR/$CEF_ZIP" \
    --taglib "$SRC_DIR/$TAGLIB_TARBALL" \
    --taglib-dest "$WORK_DIR/taglib"

log "Patching QCEF sources"
patch --batch "$WORK_DIR/qcef/cef/cmake/cef_variables.cmake" < "$REPO_DIR/remove_Werror.patch"
patch --batch "$WORK_DIR/qcef/src/CMakeLists.txt" < "$REPO_DIR/chrome-sandbox_override.patch"

# ---------------------------------------------------------------------------
# AppDir: application payload, metadata and the compatibility libraries.
# ---------------------------------------------------------------------------
log "Assembling AppDir"
APPDIR="$WORK_DIR/AppDir"
APP_SRC="$APPDIR/$APP_REL"
mkdir -p "$APP_SRC" \
         "$APPDIR/usr/lib" \
         "$APPDIR/usr/share/applications" \
         "$APPDIR/usr/share/icons/hicolor/scalable/apps" \
         "$APPDIR/usr/share/doc" \
         "$APPDIR/usr/share/licenses"

DEB_ROOT="$WORK_DIR/debroot"
[ -x "$DEB_ROOT/usr/bin/netease-cloud-music" ] \
    || die "the 1.2.0.3 package does not contain usr/bin/netease-cloud-music"
install -Dm0755 "$DEB_ROOT/usr/bin/netease-cloud-music" "$APP_SRC/netease-cloud-music"

DESKTOP="$DEB_ROOT/usr/share/applications/$APP_ID.desktop"
SVG_ICON="$DEB_ROOT/usr/share/icons/hicolor/scalable/apps/$APP_ID.svg"
[ -f "$DESKTOP" ] || die "the 1.2.0.3 package does not contain its desktop file"
[ -f "$SVG_ICON" ] || die "the 1.2.0.3 package does not contain its SVG icon"
install -m 0644 "$DESKTOP" "$APPDIR/$APP_ID.desktop"
install -m 0644 "$DESKTOP" "$APPDIR/usr/share/applications/$APP_ID.desktop"
install -m 0644 "$SVG_ICON" "$APPDIR/usr/share/icons/hicolor/scalable/apps/$APP_ID.svg"
if [ -d "$DEB_ROOT/usr/share/doc/netease-cloud-music" ]; then
    cp -a "$DEB_ROOT/usr/share/doc/netease-cloud-music" "$APPDIR/usr/share/doc/"
fi
if [ -f "$DEB_ROOT/usr/share/doc/netease-cloud-music/copyright" ]; then
    install -Dm0644 "$DEB_ROOT/usr/share/doc/netease-cloud-music/copyright" \
        "$APPDIR/usr/share/licenses/netease-cloud-music/copyright"
fi
install -m 0755 "$SCRIPT_DIR/AppRun" "$APPDIR/AppRun"

# Root icon for appimagetool and desktop integration.  A pre-rendered 256x256
# PNG is kept next to this script (it was generated from the package's SVG
# icon), so the build does not depend on rsvg-convert/ImageMagick being present
# and .DirIcon is always a PNG as required by newer appimagetool versions.
ICON_PNG="$SCRIPT_DIR/$APP_ID.png"
[ -f "$ICON_PNG" ] || die "root icon not found: $ICON_PNG"
install -Dm0644 "$ICON_PNG" "$APPDIR/$APP_ID.png"
ln -sfn "$APP_ID.png" "$APPDIR/.DirIcon"

log "Building VLC and ostream compatibility libraries"
"$C_COMPILER" -O2 -fPIC -shared \
    -I "$VLC_INCLUDE" -I "$VLC_INCLUDE/vlc/plugins" \
    -o "$APP_SRC/libnetease-patch.so" "$REPO_DIR/patch.c" -ldl
"$CXX_COMPILER" -O2 -fPIC -shared -std=c++17 -Wno-deprecated-declarations \
    -o "$APP_SRC/libnetease-ostream-compat.so" "$REPO_DIR/ostream_wchar_compat.cpp"

log "Applying the native key and embedded core.js patches"
python3 "$REPO_DIR/apply_patch.py" \
    --in "$APP_SRC/netease-cloud-music" \
    --out "$APP_SRC/netease-cloud-music" \
    --rules "$REPO_DIR/rules.json" \
    --report "$WORK_DIR/patch-report.txt"

log "Building QCEF against the system Qt 5"
QCEF_SRC="$WORK_DIR/qcef"
QCEF_BUILD="$WORK_DIR/qcef-build"
cmake -S "$QCEF_SRC" -B "$QCEF_BUILD" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/opt/netease/netease-cloud-music \
    -DQCEF_INSTALL_PATH=/opt/netease/netease-cloud-music/lib \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=$WORK_DIR=." \
    -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$WORK_DIR=."
# Only the qcef library is needed.  The upstream project also defines a
# web-demo test executable, which fails to link on systems without GConf and
# is never used by the AppImage.
cmake --build "$QCEF_BUILD" --target qcef --parallel "$JOBS"
DESTDIR="$APPDIR/usr" cmake --install "$QCEF_BUILD"
rm -rf -- "$APP_SRC/include" "$APP_SRC/lib/pkgconfig"
# AppImages are mounted nosuid.  The client launches CEF with --no-sandbox
# (set by the application itself), so the setuid bit on chrome-sandbox is
# useless and makes appimagetool warn; clear it.
if [ -e "$APP_SRC/lib/qcef/chrome-sandbox" ]; then
    chmod 0755 "$APP_SRC/lib/qcef/chrome-sandbox"
fi

log "Building TagLib $TAGLIB_VERSION for the client's libtag.so.1 dependency"
TAGLIB_BUILD="$WORK_DIR/taglib-build"
TAGLIB_STAGE="$WORK_DIR/taglib-install"
cmake -S "$WORK_DIR/taglib" -B "$TAGLIB_BUILD" \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$TAGLIB_STAGE" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_SHARED_LIBS=ON \
    -DBUILD_TESTING=OFF \
    -DBUILD_EXAMPLES=OFF \
    -DBUILD_BINDINGS=OFF
cmake --build "$TAGLIB_BUILD" --parallel "$JOBS"
cmake --install "$TAGLIB_BUILD"
[ -e "$TAGLIB_STAGE/lib/libtag.so.1" ] \
    || die "TagLib build did not produce libtag.so.1"
cp -a "$TAGLIB_STAGE/lib"/libtag.so* "$APPDIR/usr/lib/"

# Newer distributions (Debian 13, openSUSE Tumbleweed, ...) no longer ship
# GConf, but libcef.so has a hard NEEDED entry on libgconf-2.so.4.  If the
# host has the real library, the regular dependency scan below bundles it.
# Otherwise build the no-settings shim so the client can start.  CEF's
# preferred GIO/GSettings path is unaffected.
CEF_SO="$APP_SRC/lib/qcef/libcef.so"
GConf_MAPPING=$(ldd "$CEF_SO" 2>/dev/null | grep -F 'libgconf-2.so.4 => /' || true)
if [ -n "$GConf_MAPPING" ]; then
    log "Host provides libgconf-2.so.4; it will be bundled"
else
    log "Host has no libgconf-2.so.4; building the compatibility shim"
    "$C_COMPILER" -O2 -fPIC -shared -Wl,-soname,libgconf-2.so.4 \
        -o "$APPDIR/usr/lib/libgconf-2.so.4" "$SCRIPT_DIR/compat/gconf_stub.c"
fi

# ---------------------------------------------------------------------------
# Runtime plugins: Qt, VLC and (via collect-deps.py) every other ELF in the
# AppDir.  The paths below are the common locations on Debian, openSUSE and
# Arch; the Qt/VLC plugin directories are not tied to a distribution.
# ---------------------------------------------------------------------------
find_qt_plugins() {
    local directory
    for directory in /usr/lib/qt/plugins /usr/lib/qt5/plugins \
                     /usr/lib/x86_64-linux-gnu/qt5/plugins \
                     /usr/lib64/qt5/plugins /usr/lib64/qt/plugins; do
        if [ -d "$directory/platforms" ]; then
            printf '%s\n' "$directory"
            return 0
        fi
    done
    return 1
}
QTP=$(find_qt_plugins) || die "Qt 5 plugin directory (with platforms/libqxcb.so) not found"
log "Bundling Qt plugins from $QTP"
mkdir -p "$APPDIR/usr/lib/qt/plugins"

qt_plugin() {
    local rel=$1
    [ -f "$QTP/$rel" ] || return 0
    install -Dm0755 "$QTP/$rel" "$APPDIR/usr/lib/qt/plugins/$rel"
}
qt_plugin_dir() {
    local rel=$1 candidate
    [ -d "$QTP/$rel" ] || return 0
    for candidate in "$QTP/$rel"/*.so; do
        [ -f "$candidate" ] || continue
        install -Dm0755 "$candidate" "$APPDIR/usr/lib/qt/plugins/$rel/$(basename -- "$candidate")"
    done
}

for rel in platforms/libqxcb.so platforms/libqoffscreen.so platforms/libqminimal.so \
           iconengines/libqsvgicon.so sqldrivers/libqsqlite.so \
           bearer/libqgenericbearer.so; do
    qt_plugin "$rel"
done
for directory in xcbglintegrations imageformats platforminputcontexts; do
    qt_plugin_dir "$directory"
done
# A GTK-like widget style is optional; the built-in Fusion style is available
# if the plugin is absent.  Do not pull in KDE's KF5 stacks.
qt_plugin styles/adwaita.so

[ -f "$APPDIR/usr/lib/qt/plugins/platforms/libqxcb.so" ] \
    || die "required Qt platform plugin missing: platforms/libqxcb.so"
[ -f "$APPDIR/usr/lib/qt/plugins/sqldrivers/libqsqlite.so" ] \
    || die "required Qt plugin missing: sqldrivers/libqsqlite.so"

find_vlc_plugin_dir() {
    local directory
    for directory in /usr/lib/vlc/plugins /usr/lib64/vlc/plugins \
                     /usr/lib/x86_64-linux-gnu/vlc/plugins; do
        if [ -d "$directory" ]; then
            printf '%s\n' "$directory"
            return 0
        fi
    done
    return 1
}
VLCP=$(find_vlc_plugin_dir) || die "VLC plugin directory not found"
VLC_LIBDIR=$(dirname -- "$VLCP")
log "Bundling VLC plugins from $VLCP"
mkdir -p "$APPDIR/usr/lib/vlc/plugins"
# VLC's own GUI, desktop-notification and audio-visualisation plugins are never
# instantiated through libvlc here.  Skipping them keeps Qt 6, GTK 3 and the
# visualisation stacks out of the bundle; all playback/codec/access plugins
# stay.  The plugin cache (plugins.dat) is host-specific and skipped.
for directory in "$VLCP"/*; do
    [ -d "$directory" ] || continue
    name=$(basename -- "$directory")
    case "$name" in
        gui|notify|visualization) continue ;;
    esac
    cp -a "$directory" "$APPDIR/usr/lib/vlc/plugins/"
done
if [ -d /usr/share/vlc ]; then
    mkdir -p "$APPDIR/usr/share"
    cp -a /usr/share/vlc "$APPDIR/usr/share/vlc"
fi
# libvlc_pulse / libvlc_xcb_events etc. are loaded alongside the main VLC
# libraries.  The closure scan below also covers them.
for f in "$VLC_LIBDIR"/*.so*; do
    [ -f "$f" ] || continue
    name=$(basename -- "$f")
    [ -e "$APPDIR/usr/lib/$name" ] || cp -L "$f" "$APPDIR/usr/lib/$name"
done

log "Collecting runtime library dependencies"
python3 "$SCRIPT_DIR/collect-deps.py" \
    --appdir "$APPDIR" \
    --manifest "$WORK_DIR/runtime-deps.txt"

# appimagetool is the only build helper obtained by the script itself.  Set
# APPIMAGETOOL to an existing binary to keep the build entirely offline.
APPIMAGETOOL=${APPIMAGETOOL:-}
if [ -z "$APPIMAGETOOL" ]; then
    if command -v appimagetool >/dev/null 2>&1; then
        APPIMAGETOOL=$(command -v appimagetool)
    else
        APPIMAGETOOL="$WORK_DIR/tools/appimagetool-x86_64.AppImage"
        mkdir -p "$WORK_DIR/tools"
        log "appimagetool not found; downloading it into the temporary directory"
        download_file "$APPIMAGETOOL_URL" "$APPIMAGETOOL"
        chmod 0755 "$APPIMAGETOOL"
    fi
fi
[ -x "$APPIMAGETOOL" ] || die "APPIMAGETOOL is not an executable file: $APPIMAGETOOL"

log "Packing AppImage"
APPIMAGE_TMP="$WORK_DIR/$(basename -- "$OUTPUT")"
# Do not force a compressor: older appimagetool builds only ship gzip/xz,
# while newer ones default to zstd.  Let the tool choose its supported default.
APPIMAGE_EXTRACT_AND_RUN=1 ARCH=x86_64 "$APPIMAGETOOL" \
    --no-appstream "$APPDIR" "$APPIMAGE_TMP"
mv -f -- "$APPIMAGE_TMP" "$OUTPUT"
chmod 0755 "$OUTPUT"

# Print the glibc floor implied by everything bundled from this build host.
# This makes the portability limit of the result explicit.
GLIBC_NEEDED=$(python3 - "$APPDIR" <<'PY'
import re, subprocess, sys
from pathlib import Path

appdir = Path(sys.argv[1])
versions = set()
for path in appdir.rglob("*"):
    if not path.is_file() or path.is_symlink():
        continue
    try:
        with path.open("rb") as fh:
            if fh.read(4) != b"\x7fELF":
                continue
        out = subprocess.run(["objdump", "-T", str(path)], capture_output=True, text=True).stdout
    except OSError:
        continue
    versions.update(re.findall(r"GLIBC_([0-9]+\.[0-9]+)", out))
if versions:
    print(max(versions, key=lambda v: tuple(map(int, v.split(".")))))
PY
)

log "Done: $OUTPUT"
printf '   size: %s\n' "$(du -h "$OUTPUT" | cut -f1)"
if [ -n "$GLIBC_NEEDED" ]; then
    printf '   glibc >= %s required by the libraries bundled from this build host\n' "$GLIBC_NEEDED"
fi
