#!/usr/bin/env bash
# release-assets.sh <tag>: gathers all Release assets into dist/.
# Expects out/ populated by scripts/build-darwin-arm64.sh (or downloaded CI artifact).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

if [ $# -lt 1 ]; then
  echo "Usage: $0 <tag>" >&2
  exit 2
fi

tag=$1
dist="$ROOT/dist"
rm -rf "$dist"
mkdir -p "$dist"

platform="darwin-arm64"

for f in "ffmpeg-live-$platform.tar.gz" "ffmpeg-live-$platform.configure.txt"; do
  [ -f "$OUT/$f" ] || { echo "ERROR: missing $OUT/$f" >&2; exit 1; }
  cp "$OUT/$f" "$dist/"
done

# Copy license texts.
for lic in "$OUT"/licenses/*; do
  [ -f "$lic" ] && cp "$lic" "$dist/"
done

# Copy & verify the exact upstream source tarballs (prefer staged out/sources/, fallback to fetch).
stage_source() {
  local url=$1 expected=$2 name=${3:-${1##*/}}
  if [ -f "$OUT/sources/$name" ]; then
    local got
    got=$(sha256_file "$OUT/sources/$name")
    if [ "$got" != "$expected" ]; then
      echo "ERROR: sha256 mismatch for staged $OUT/sources/$name" >&2
      exit 1
    fi
    cp "$OUT/sources/$name" "$dist/$name"
  else
    fetch "$url" "$expected" "$name"
    cp "$DL/$name" "$dist/$name"
  fi
}

stage_source "$FFMPEG_URL" "$FFMPEG_SHA256"
stage_source "$OPENSSL_URL" "$OPENSSL_SHA256"
stage_source "$LIBSRT_URL" "$LIBSRT_SHA256" "$LIBSRT_ARCHIVE"
if has_group import; then
  stage_source "$LIBVPX_URL" "$LIBVPX_SHA256" "$LIBVPX_ARCHIVE"
  stage_source "$DAV1D_URL" "$DAV1D_SHA256"
fi

# Any local patches applied to upstream sources.
shopt -s nullglob
for p in "$ROOT"/patches/*.patch; do
  cp "$p" "$dist/"
done
shopt -u nullglob

# Exact build scripts and pinned versions for this tag.
git -C "$ROOT" archive --format=tar.gz --prefix="ffmpeg-live-$tag/" \
  -o "$dist/ffmpeg-live-$tag-build-scripts.tar.gz" HEAD

(
  cd "$dist"
  find . -maxdepth 1 -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r rel; do
    printf '%s  %s\n' "$(sha256_file "$rel")" "$rel"
  done > SHA256SUMS
)

ls -la "$dist"
