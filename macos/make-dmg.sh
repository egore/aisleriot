#!/bin/bash
# Build a distributable macOS .app bundle and .dmg for Aisleriot.
#
# Prerequisites:
#   brew install dylibbundler create-dmg
#   meson setup _build --prefix=$PWD/_install && meson install -C _build
#
# Usage: ./macos/make-dmg.sh

set -euo pipefail

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SRC_ROOT"

BUILD_DIR="$SRC_ROOT/_build"
INSTALL_DIR="$SRC_ROOT/_install"
DIST_DIR="$SRC_ROOT/_dist"
APP="$DIST_DIR/Aisleriot.app"
CONTENTS="$APP/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"
FRAMEWORKS="$CONTENTS/Frameworks"

BREW_PREFIX="$(brew --prefix)"
VERSION="$(sed -n "s/^  version: '\(.*\)',$/\1/p" meson.build | head -1)"
[ -n "$VERSION" ] || VERSION="3.22.36"

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

# --- sanity checks ----------------------------------------------------------
for tool in dylibbundler create-dmg glib-compile-schemas gdk-pixbuf-query-loaders; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done
[ -x "$INSTALL_DIR/bin/sol" ] || {
  echo "no _install/bin/sol -- run: meson install -C _build" >&2; exit 1; }

# A stale _install/ silently ships code older than the working tree. This has
# already happened once: a DMG went out with a binary built minutes BEFORE the
# commit it was supposed to contain, so a just-implemented feature was simply
# absent. Rebuild and reinstall, then refuse to continue if the installed
# binary is still older than any source file.
say "Rebuilding to guarantee _install matches the source tree"
if [ -d "$BUILD_DIR" ]; then
  ninja -C "$BUILD_DIR" >/dev/null || { echo "build failed" >&2; exit 1; }
  # meson install exits nonzero on the Linux-only desktop-file script; that
  # does not affect the macOS payload, so only the binary copy is verified.
  meson install -C "$BUILD_DIR" >/dev/null 2>&1 || true
fi

newest_src=$(find "$SRC_ROOT/src" "$SRC_ROOT/games" -type f \
             \( -name '*.c' -o -name '*.h' -o -name '*.scm' \) \
             -newer "$INSTALL_DIR/bin/sol" -print -quit 2>/dev/null || true)
if [ -n "$newest_src" ]; then
  echo "FAIL: $INSTALL_DIR/bin/sol is older than $newest_src" >&2
  echo "      The DMG would ship stale code. Fix the build, then re-run." >&2
  exit 1
fi

# --- 1. skeleton ------------------------------------------------------------
say "Creating bundle skeleton"
rm -rf "$DIST_DIR"
mkdir -p "$MACOS_DIR" "$RES" "$FRAMEWORKS"

# --- 2. payload -------------------------------------------------------------
say "Copying Aisleriot payload"
mkdir -p "$RES/share" "$RES/lib"
cp "$INSTALL_DIR/bin/sol" "$MACOS_DIR/sol"
cp -R "$INSTALL_DIR/share/aisleriot" "$RES/share/"
cp -R "$INSTALL_DIR/share/icons"     "$RES/share/"
cp -R "$INSTALL_DIR/share/locale"    "$RES/share/" 2>/dev/null || true
cp -R "$INSTALL_DIR/share/help"      "$RES/share/" 2>/dev/null || true
cp -R "$INSTALL_DIR/share/glib-2.0"  "$RES/share/"
cp -R "$INSTALL_DIR/lib/aisleriot"   "$RES/lib/"

# cp -R gives every file the same mtime. Guile only trusts a precompiled .go
# if it is NEWER than its .scm source; with equal timestamps it silently falls
# back to interpreting each game file, which pegs the CPU and freezes the UI
# on first run.
#
# Backdate the .scm sources rather than touching the .go files: a 1-second
# gap gets collapsed back to "equal" by the DMG filesystem's coarser
# timestamp granularity. A full day of separation survives packaging.
find "$RES/share/aisleriot/games" -name '*.scm' -exec touch -t 202001010000 {} +

# --- 3. GTK/GLib runtime data ----------------------------------------------
say "Bundling GTK runtime data"
# Adwaita + hicolor icon themes (GTK stock icons; app is unusable without them)
for theme in Adwaita hicolor; do
  if [ -d "$BREW_PREFIX/share/icons/$theme" ]; then
    cp -R "$BREW_PREFIX/share/icons/$theme" "$RES/share/icons/"
  fi
done
gtk-update-icon-cache -q -t -f "$RES/share/icons/Adwaita" 2>/dev/null || true
gtk-update-icon-cache -q -t -f "$RES/share/icons/hicolor" 2>/dev/null || true

# GSettings schemas: app's own + GTK's, compiled together into one dir
cp "$BREW_PREFIX/share/glib-2.0/schemas/"*.xml "$RES/share/glib-2.0/schemas/" 2>/dev/null || true
glib-compile-schemas "$RES/share/glib-2.0/schemas" >/dev/null

# Guile stdlib: .scm sources and precompiled .go, both required at runtime
say "Bundling Guile runtime"
GUILE_PREFIX="$BREW_PREFIX/opt/guile"
mkdir -p "$RES/share/guile" "$RES/lib/guile"
cp -R "$GUILE_PREFIX/share/guile/3.0" "$RES/share/guile/"
cp -R "$GUILE_PREFIX/lib/guile/3.0"   "$RES/lib/guile/"
# Same staleness rule as the game files: .go must be newer than .scm.
find "$RES/share/guile" -name '*.scm' -exec touch -t 202001010000 {} +

# gdk-pixbuf loaders: needed to decode the SVG/PNG card themes
say "Bundling gdk-pixbuf loaders"
PIXBUF_SRC="$(dirname "$(find "$BREW_PREFIX/lib/gdk-pixbuf-2.0" -name loaders.cache | head -1)")"
PIXBUF_VER="$(basename "$PIXBUF_SRC")"
PIXBUF_DEST="$RES/lib/gdk-pixbuf-2.0/$PIXBUF_VER"
mkdir -p "$PIXBUF_DEST/loaders"
cp "$PIXBUF_SRC/loaders/"*.so "$PIXBUF_DEST/loaders/"
# Homebrew ships the svg loader twice (.so and .dylib); the .so is what the
# cache references, so drop the duplicate to avoid bundling it twice.
rm -f "$PIXBUF_DEST/loaders/"*.dylib

# GTK 3.0 immodules / print backends
GTK_LIBDIR="$(find "$BREW_PREFIX/lib/gtk-3.0" -maxdepth 1 -type d -name '3.*' | head -1)"
if [ -n "$GTK_LIBDIR" ]; then
  mkdir -p "$RES/lib/gtk-3.0"
  cp -R "$GTK_LIBDIR" "$RES/lib/gtk-3.0/"
fi

# --- 4. dylibs --------------------------------------------------------------
say "Bundling dylibs (this takes a minute)"
PLUGINS=()
while IFS= read -r -d '' f; do PLUGINS+=(-x "$f"); done \
  < <(find "$RES/lib" \( -name '*.so' -o -name '*.dylib' \) -print0)

# Some plugins (notably the librsvg pixbuf loader) link against @rpath/...
# which dylibbundler cannot resolve on its own; without -s it stops and waits
# on stdin forever. Give it the Homebrew lib dirs and close stdin so any
# remaining unresolved lib fails loudly instead of hanging.
SEARCH=(-s "$BREW_PREFIX/lib")
for opt in librsvg guile gtk+3 glib cairo gdk-pixbuf harfbuzz; do
  [ -d "$BREW_PREFIX/opt/$opt/lib" ] && SEARCH+=(-s "$BREW_PREFIX/opt/$opt/lib")
done

dylibbundler -cd -of -b \
  -x "$MACOS_DIR/sol" \
  "${PLUGINS[@]}" \
  "${SEARCH[@]}" \
  -d "$FRAMEWORKS" \
  -p '@executable_path/../Frameworks/' \
  < /dev/null > "$DIST_DIR/dylibbundler.log" 2>&1 || {
    echo "dylibbundler failed; see $DIST_DIR/dylibbundler.log" >&2
    tail -20 "$DIST_DIR/dylibbundler.log" >&2
    exit 1
  }
if grep -q "does not exist. Try again" "$DIST_DIR/dylibbundler.log"; then
  echo "dylibbundler could not resolve some libraries:" >&2
  grep "does not exist" "$DIST_DIR/dylibbundler.log" | sort -u >&2
  exit 1
fi

# dylibbundler can add an LC_RPATH that is already present, which makes
# dlopen reject the library outright ("duplicate LC_RPATH"). Strip the
# duplicates, keeping one.
say "Deduplicating LC_RPATH entries"
while IFS= read -r -d '' lib; do
  dupes=$(otool -l "$lib" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}' \
          | sort | uniq -d)
  for rp in $dupes; do
    # -delete_rpath removes one instance per call; loop until only one is left.
    while [ "$(otool -l "$lib" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}' \
               | grep -cx "$rp")" -gt 1 ]; do
      install_name_tool -delete_rpath "$rp" "$lib" 2>/dev/null || break
    done
  done
done < <(find "$RES/lib" "$FRAMEWORKS" \( -name '*.so' -o -name '*.dylib' \) -print0)

# Regenerate the pixbuf loader cache.
# The query tool must be able to dlopen each loader to read its metadata, and
# the bundled copies only resolve via @executable_path (i.e. once the app is
# running). So query the ORIGINAL Homebrew loaders, then rewrite the paths to
# bare filenames; at runtime GDK_PIXBUF_MODULEDIR resolves them in the bundle.
say "Generating pixbuf loader cache"
GDK_PIXBUF_MODULEDIR="$PIXBUF_SRC/loaders" \
  gdk-pixbuf-query-loaders > "$PIXBUF_DEST/loaders.cache"
/usr/bin/sed -i '' "s|\"$PIXBUF_SRC/loaders/|\"|g" "$PIXBUF_DEST/loaders.cache"
# Drop the duplicate .dylib svg loader entry we removed from the bundle.
/usr/bin/sed -i '' '/libpixbufloader_svg\.dylib/d' "$PIXBUF_DEST/loaders.cache"

# The cache is useless if it has no loader entries; fail loudly rather than
# shipping an app that cannot draw a single card.
loader_count=$(grep -c '^"' "$PIXBUF_DEST/loaders.cache" || true)
if [ "${loader_count:-0}" -lt 2 ]; then
  echo "pixbuf loaders.cache has $loader_count entries -- generation failed" >&2
  exit 1
fi
say "  $loader_count pixbuf loaders registered"

# --- 5. icon ----------------------------------------------------------------
say "Generating app icon"
ICONSET="$DIST_DIR/Aisleriot.iconset"
mkdir -p "$ICONSET"
SVG="$SRC_ROOT/data/icons/gnome-aisleriot.svg"
for sz in 16 32 64 128 256 512 1024; do
  if command -v rsvg-convert >/dev/null && [ -f "$SVG" ]; then
    rsvg-convert -w $sz -h $sz "$SVG" -o "$ICONSET/icon_${sz}x${sz}.png" 2>/dev/null
  fi
done
# Build the @2x variants Apple expects from the next size up.
for sz in 16 32 128 256 512; do
  dbl=$((sz * 2))
  [ -f "$ICONSET/icon_${dbl}x${dbl}.png" ] && \
    cp "$ICONSET/icon_${dbl}x${dbl}.png" "$ICONSET/icon_${sz}x${sz}@2x.png"
done
rm -f "$ICONSET/icon_1024x1024.png"
if ls "$ICONSET"/*.png >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET" -o "$RES/Aisleriot.icns" 2>/dev/null || true
fi
rm -rf "$ICONSET"

# --- 6. Info.plist ----------------------------------------------------------
say "Writing Info.plist"
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>              <string>Aisleriot</string>
	<key>CFBundleDisplayName</key>       <string>Aisleriot Solitaire</string>
	<key>CFBundleIdentifier</key>        <string>org.gnome.Aisleriot</string>
	<key>CFBundleVersion</key>           <string>$VERSION</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundlePackageType</key>       <string>APPL</string>
	<key>CFBundleSignature</key>         <string>????</string>
	<key>CFBundleExecutable</key>        <string>Aisleriot</string>
	<key>CFBundleIconFile</key>          <string>Aisleriot.icns</string>
	<key>LSMinimumSystemVersion</key>    <string>11.0</string>
	<key>NSHighResolutionCapable</key>   <true/>
	<key>LSApplicationCategoryType</key> <string>public.app-category.card-games</string>
	<key>NSHumanReadableCopyright</key>  <string>GNU General Public License v3</string>
</dict>
</plist>
PLIST

# --- 7. launcher ------------------------------------------------------------
say "Writing launcher"
cat > "$MACOS_DIR/Aisleriot" <<'LAUNCHER'
#!/bin/bash
# Point every GTK/GLib/Guile lookup at the bundle instead of the build machine.
set -e
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RES="$(cd "$HERE/.." && pwd)/Resources"

export AR_RELOC_ROOT="$RES"
export XDG_DATA_DIRS="$RES/share:/usr/local/share:/usr/share"
export GSETTINGS_SCHEMA_DIR="$RES/share/glib-2.0/schemas"

# Card themes: AR_RELOC_ROOT alone has proven unreliable (binreloc can derive a
# different prefix depending on how the app is launched, and if NO theme can be
# found the app calls g_assert_not_reached() and aborts). This variable is
# consulted unconditionally and first, so it pins the theme dir explicitly.
export AR_CARD_THEME_PATH_SVG="$RES/share/aisleriot/cards"

pixbuf_cache=$(/bin/ls "$RES"/lib/gdk-pixbuf-2.0/*/loaders.cache 2>/dev/null | head -1)
if [ -n "$pixbuf_cache" ]; then
  export GDK_PIXBUF_MODULE_FILE="$pixbuf_cache"
  export GDK_PIXBUF_MODULEDIR="$(dirname "$pixbuf_cache")/loaders"
fi
export GUILE_LOAD_PATH="$RES/share/guile/3.0"
export GUILE_LOAD_COMPILED_PATH="$RES/lib/guile/3.0/ccache"
export GUILE_SYSTEM_EXTENSIONS_PATH="$RES/lib/guile/3.0/extensions"
export GTK_PATH="$RES/lib/gtk-3.0"
export GTK_DATA_PREFIX="$RES"
export GTK_EXE_PREFIX="$RES"
export GTK_THEME="${GTK_THEME:-Adwaita}"

# Apps launched from Finder inherit no locale at all, and Guile hard-fails
# with "Non UTF-8 locale (ASCII) is not supported!". Derive the user's region
# from macOS preferences, falling back to en_US.UTF-8.
if [ -z "${LANG:-}" ]; then
  mac_locale="$(defaults read -g AppleLocale 2>/dev/null | tr -d '[:space:]')"
  case "$mac_locale" in
    ''|*[!A-Za-z0-9_@-]*) mac_locale="en_US" ;;
  esac
  # AppleLocale looks like de_DE or en_US@calendar=gregorian; keep lang_REGION.
  mac_locale="${mac_locale%%@*}"
  if /usr/bin/locale -a 2>/dev/null | grep -qx "${mac_locale}.UTF-8"; then
    export LANG="${mac_locale}.UTF-8"
  else
    export LANG="en_US.UTF-8"
  fi
fi
# Guile inspects LC_ALL/LC_CTYPE too; make sure neither forces a C locale.
case "${LC_ALL:-}" in "C"|"POSIX") unset LC_ALL ;; esac
case "${LC_CTYPE:-}" in "C"|"POSIX") export LC_CTYPE="$LANG" ;; esac
# Quartz backend has no XDG runtime dir; keep GLib from warning about it.
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"

exec "$HERE/sol" "$@"
LAUNCHER
chmod +x "$MACOS_DIR/Aisleriot"

# --- 7b. self-checks ---------------------------------------------------------
# These guard the three failure modes that previously shipped a bundle which
# looked fine but froze or refused to launch.
say "Verifying bundle"

check_scm_older() {
  local scm go
  scm=$(stat -f %m "$1") || return 1
  go=$(stat -f %m "$2") || return 1
  [ "$go" -gt "$scm" ]
}
if ! check_scm_older "$RES/share/aisleriot/games/accordion.scm" \
                     "$RES/lib/aisleriot/guile/3.0/accordion.go"; then
  echo "FAIL: accordion.go is not newer than accordion.scm --" >&2
  echo "      Guile would interpret every game and hang the UI." >&2
  exit 1
fi

# No dylib may still point at the build machine's Homebrew tree.
if otool -L "$MACOS_DIR/sol" | grep -q "$BREW_PREFIX"; then
  echo "FAIL: sol still links against $BREW_PREFIX" >&2
  otool -L "$MACOS_DIR/sol" | grep "$BREW_PREFIX" >&2
  exit 1
fi

# No library may carry a duplicate LC_RPATH (dlopen rejects those outright).
while IFS= read -r -d '' lib; do
  if otool -l "$lib" | awk '/LC_RPATH/{f=1} f&&/ path /{print $2; f=0}' \
     | sort | uniq -d | grep -q .; then
    echo "FAIL: duplicate LC_RPATH in $lib" >&2
    exit 1
  fi
done < <(find "$RES/lib" -name '*.so' -print0)

# --- 8. codesign ------------------------------------------------------------
say "Ad-hoc signing"
# Sign inside-out: nested code must be signed before the enclosing bundle.
find "$FRAMEWORKS" "$RES/lib" -type f \( -name '*.dylib' -o -name '*.so' \) -print0 \
  | xargs -0 -n1 codesign --force -s - --timestamp=none 2>/dev/null || true
codesign --force -s - --timestamp=none "$MACOS_DIR/sol" 2>/dev/null || true
codesign --force --deep -s - --timestamp=none "$APP" 2>/dev/null || true
codesign --verify --deep "$APP" 2>&1 | head -5 || true

# --- 9. dmg -----------------------------------------------------------------
say "Building DMG"
STAGE="$DIST_DIR/dmg"
mkdir -p "$STAGE"
# -p is essential: without it cp resets every mtime to now, which destroys the
# .scm/.go age gap and makes Guile fall back to interpreting the games.
cp -Rp "$APP" "$STAGE/"

cat > "$STAGE/README.txt" <<'README'
Aisleriot Solitaire for macOS
=============================

INSTALL
  Drag Aisleriot.app into the Applications folder.

FIRST LAUNCH -- IMPORTANT
  This build is not signed with an Apple Developer ID, so macOS will
  refuse to open it on the first try ("Apple could not verify...").

  To open it:
    Right-click (or Control-click) Aisleriot.app -> Open -> Open

  Do that once; afterwards it launches normally by double-click.

  If macOS still refuses, run this in Terminal:
    xattr -dr com.apple.quarantine /Applications/Aisleriot.app

REQUIREMENTS
  macOS 11 or later, Apple Silicon (arm64).

LICENSE
  GNU General Public License v3. Source: https://gitlab.gnome.org/GNOME/aisleriot
README

# Re-verify on the staged copy: this, not $APP, is what lands in the DMG.
if ! check_scm_older "$STAGE/Aisleriot.app/Contents/Resources/share/aisleriot/games/accordion.scm" \
                     "$STAGE/Aisleriot.app/Contents/Resources/lib/aisleriot/guile/3.0/accordion.go"; then
  echo "FAIL: staging copy lost the .scm/.go timestamp gap" >&2
  exit 1
fi

DMG="$DIST_DIR/Aisleriot-$VERSION-arm64.dmg"
rm -f "$DMG"
create-dmg \
  --volname "Aisleriot $VERSION" \
  --window-size 640 400 \
  --icon-size 110 \
  --icon "Aisleriot.app" 150 170 \
  --icon "README.txt" 320 170 \
  --app-drop-link 490 170 \
  --no-internet-enable \
  "$DMG" "$STAGE" >/dev/null 2>&1 || {
    # create-dmg returns nonzero when it can't set a custom icon; fall back.
    say "create-dmg styling failed, using plain hdiutil image"
    hdiutil create -volname "Aisleriot $VERSION" -srcfolder "$STAGE" \
      -ov -format UDZO "$DMG" >/dev/null
  }

rm -rf "$STAGE"
say "Done: $DMG"
ls -lh "$DMG" | awk '{print "    size: " $5}'
