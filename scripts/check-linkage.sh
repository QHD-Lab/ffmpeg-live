#!/usr/bin/env bash
# check-linkage.sh <staged-dir> <configure-txt>
# Verifies every built dylib and CLI executable in <staged-dir>:
#   1. Mach-O arm64 only.
#   2. Every dylib install_name uses @rpath/.
#   3. otool -L has ZERO non-system dependencies (only @rpath/libav*|libsw*, /usr/lib/*, /System/Library/*).
#   4. CLI binaries carry @executable_path/../lib rpath and no build-host paths.
#   5. No build-host paths (/Users/, /opt/homebrew/, /usr/local/Cellar/) leak into
#      configure.txt, pkg-config files, or Mach-O binaries (OpenSSL/libsrt are static
#      with neutral /opt/ffmpeg-live prefix/openssldir).
#   6. configure.txt (and ffmpeg -buildconf) contain NO gpl or nonfree tokens.
#   7. configure.txt component allowlist: every --enable-* request (feature switches/external libraries,
#      protocol, muxer, demuxer, encoder, decoder, parser, bsf, filter, hwaccel) matches
#      scripts/components.allow exactly, and no other --enable-<category>= list appears.
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "Usage: $0 <staged-dir> <configure-txt>" >&2
  exit 2
fi

STAGE_DIR=$1
CONF_TXT=$2

[ -d "$STAGE_DIR/lib" ] || { echo "ERROR: missing $STAGE_DIR/lib" >&2; exit 1; }
[ -d "$STAGE_DIR/bin" ] || { echo "ERROR: missing $STAGE_DIR/bin" >&2; exit 1; }
[ -f "$CONF_TXT" ] || { echo "ERROR: missing $CONF_TXT" >&2; exit 1; }

fail() { echo "LINKAGE CHECK FAILED: $*" >&2; exit 1; }

# 1. Assert configure.txt contains neither gpl nor nonfree.
echo "== checking configure.txt for prohibited license tokens (gpl / nonfree)"
cat "$CONF_TXT"
if grep -qiE 'gpl|nonfree' "$CONF_TXT"; then
  fail "prohibited token (gpl or nonfree) found in $CONF_TXT"
fi
echo "ok   configure.txt has no gpl or nonfree"

HOST_PATH_RE='/Users/|/opt/homebrew/|/usr/local/Cellar/'
if grep -Eq "$HOST_PATH_RE" "$CONF_TXT"; then
  fail "build-host path leaked into $CONF_TXT"
fi
if [ -d "$STAGE_DIR/lib/pkgconfig" ]; then
  if grep -rnE "$HOST_PATH_RE" "$STAGE_DIR/lib/pkgconfig/" >/dev/null 2>&1; then
    grep -rnE "$HOST_PATH_RE" "$STAGE_DIR/lib/pkgconfig/" >&2 || true
    fail "build-host path leaked into $STAGE_DIR/lib/pkgconfig/*.pc"
  fi
fi
echo "ok   configure.txt and pkg-config files have no build-host paths"

# Exact component allowlist on the recorded configure flags (single source: scripts/components.allow).
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../versions.env
. "$ROOT/versions.env"
# shellcheck source=components.sh
. "$ROOT/scripts/components.sh"
check_configure_components "$CONF_TXT" || fail "configure.txt components differ from scripts/components.allow"
echo "ok   configure.txt component allowlist (exact: $COMPONENT_CATEGORIES)"

check_macho_deps() {
  local target=$1 is_dylib=$2
  local archs
  archs=$(lipo -archs "$target")
  [ "$archs" = "arm64" ] || fail "$target arch is '$archs' (expected arm64)"

  if [ "$is_dylib" -eq 1 ]; then
    local id
    id=$(otool -D "$target" | tail -n +2 | head -n 1 | tr -d '[:space:]')
    case "$id" in
      @rpath/lib*.dylib) ;;
      *) fail "$target install_name is '$id' (expected @rpath/lib*.dylib)" ;;
    esac
    echo "== $target (install_name: $id)"
  else
    echo "== $target"
  fi

  local deps
  deps=$(otool -L "$target" | tail -n +2 | awk '{print $1}')
  otool -L "$target"

  local dep
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in
      /usr/lib/*|/System/Library/*)
        ;;
      @rpath/libav*.dylib|@rpath/libsw*.dylib)
        ;;
      *)
        fail "$target has disallowed dependency: $dep"
        ;;
    esac
  done <<< "$deps"

  # Ensure no Homebrew, /usr/local, or host-specific LC_RPATH entries leaked in.
  # Dylibs carry @loader_path first so dlopen from any bundle or external user directory resolves
  # sibling libav* libraries from the same directory even when Hardened Runtime strips DYLD_LIBRARY_PATH.
  local rpaths
  rpaths=$(otool -l "$target" | awk '/cmd LC_RPATH/{f=1;next} f&&/path /{print $2; f=0}')
  if [ "$is_dylib" -eq 1 ]; then
    local first_rpath
    first_rpath=$(echo "$rpaths" | head -n 1)
    [ "$first_rpath" = '@loader_path' ] \
      || fail "$target first LC_RPATH must be @loader_path (got: $rpaths)"
  else
    echo "$rpaths" | grep -Fxq '@executable_path/../lib' \
      || fail "$target missing LC_RPATH @executable_path/../lib (got: $rpaths)"
  fi
  if [ -n "$rpaths" ]; then
    while IFS= read -r rp; do
      [ -n "$rp" ] || continue
      case "$rp" in
        @executable_path/../lib|@loader_path|@loader_path/*) ;;
        *) fail "$target has disallowed LC_RPATH: $rp" ;;
      esac
    done <<< "$rpaths"
  fi

  # Ensure no build-host paths (e.g. /Users/<user>/... or Homebrew prefix) were baked into binaries.
  local leaked
  leaked=$(strings "$target" | grep -E "$HOST_PATH_RE" | head -n 5 || true)
  if [ -n "$leaked" ]; then
    echo "$leaked" >&2
    fail "$target contains leaked build-host path(s)"
  fi
}

# 2. Check all real (non-symlink) dylibs.
found_dylibs=0
for lib in "$STAGE_DIR"/lib/*.dylib; do
  [ -L "$lib" ] && continue
  [ -f "$lib" ] || continue
  check_macho_deps "$lib" 1
  found_dylibs=$((found_dylibs + 1))
done
[ "$found_dylibs" -ge 4 ] || fail "expected at least 4 dylibs in $STAGE_DIR/lib, found $found_dylibs"

# Verify the required helper libraries exist (libswscale too unless it was disabled, i.e. import group on).
required_libs="libavformat libavcodec libavutil libswresample"
grep -q -- '--disable-swscale' "$CONF_TXT" || required_libs="$required_libs libswscale"
for req in $required_libs; do
  [ -L "$STAGE_DIR/lib/$req.dylib" ] || [ -f "$STAGE_DIR/lib/$req.dylib" ] \
    || fail "missing required library $req.dylib in $STAGE_DIR/lib"
done

# 3. Check ffmpeg and ffprobe executables.
for exe in ffmpeg ffprobe; do
  [ -x "$STAGE_DIR/bin/$exe" ] || fail "missing executable $STAGE_DIR/bin/$exe"
  check_macho_deps "$STAGE_DIR/bin/$exe" 0
done

# 4. Also assert ffmpeg -buildconf contains neither gpl nor nonfree.
buildconf=$("$STAGE_DIR/bin/ffmpeg" -hide_banner -buildconf)
if echo "$buildconf" | grep -qiE 'gpl|nonfree'; then
  fail "prohibited token (gpl or nonfree) found in ffmpeg -buildconf"
fi

echo "PASS check-linkage ($found_dylibs dylibs + ffmpeg + ffprobe; system & @rpath deps only; zero build-host paths; zero gpl/nonfree)"
