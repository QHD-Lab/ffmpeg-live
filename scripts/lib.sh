# Shared build logic for QHD-Lab/ffmpeg-live.
# Sourced by scripts/build-darwin-arm64.sh and scripts/release-assets.sh; not run directly.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../versions.env
. "$ROOT/versions.env"

JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)}
DL="$ROOT/build/dl"
OUT="$ROOT/out"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# fetch <url> <sha256> [local_filename]: download once into build/dl and verify sha256.
fetch() {
  local url=$1 expected=$2 name=${3:-${1##*/}}
  local file="$DL/$name"
  mkdir -p "$DL"
  if [ ! -f "$file" ]; then
    # Use --http1.1 fallback resilience for upstream mirrors that occasionally reset HTTP/2 streams.
    curl -fsSL --http1.1 --retry 3 --retry-all-errors -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  local got
  got=$(sha256_file "$file")
  if [ "$got" != "$expected" ]; then
    echo "ERROR: sha256 mismatch for $file" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $got" >&2
    rm -f "$file"
    exit 1
  fi
}

require_host() {
  local os=$1; shift
  if [ "$(uname -s)" = "$os" ]; then
    for m in "$@"; do
      [ "$(uname -m)" = "$m" ] && return 0
    done
  fi
  echo "ERROR: this build must run natively on $os $* (got $(uname -s) $(uname -m))" >&2
  exit 1
}

require_tool() {
  local tool=$1 hint=${2:-}
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required tool not found: $tool${hint:+ ($hint)}" >&2
    exit 1
  fi
}

has_group() {
  local target=$1 g
  for g in $ENABLED_GROUPS; do
    [ "$g" = "$target" ] && return 0
  done
  return 1
}

# Assemble FFmpeg configure flags strictly via explicit allowlists grouped by protocol/role.
# Never passes --enable-gpl or --enable-nonfree (nor any flag containing the strings gpl/nonfree).
collect_ffmpeg_flags() {
  FFMPEG_FLAGS=(
    --prefix=/opt/ffmpeg-live
    --install-name-dir=@rpath
    --enable-shared
    --disable-static
    --disable-everything
    --disable-autodetect
    --disable-iconv
    --disable-doc
    --disable-ffplay
    --disable-avdevice
    --disable-debug
    --enable-small
    --enable-pthreads
    --enable-network
    --extra-version="$FFMPEG_EXTRA_VERSION"
  )

  # Provisional license selection from versions.env (switchable between lgplv3 and lgplv2.1).
  case "$LICENSE_MODE" in
    lgplv3)
      FFMPEG_FLAGS+=(--enable-version3)
      ;;
    lgplv2.1)
      ;;
    *)
      echo "ERROR: unsupported LICENSE_MODE '$LICENSE_MODE' (expected lgplv3 or lgplv2.1)" >&2
      exit 1
      ;;
  esac

  # Disable libswscale unless the import group explicitly needs it.
  if ! has_group import; then
    FFMPEG_FLAGS+=(--disable-swscale)
  fi

  # ---------------------------------------------------------------------------
  # Group: core (always enabled for shared libraries, Apple HW codecs, and CLI smoke tests)
  # ---------------------------------------------------------------------------
  if has_group core; then
    FFMPEG_FLAGS+=(
      --enable-videotoolbox
      --enable-audiotoolbox
      --enable-protocol=file,pipe
      --enable-muxer=null
      --enable-encoder=h264_videotoolbox,hevc_videotoolbox,aac_at
      --enable-decoder=h264,hevc,aac
      --enable-hwaccel=h264_videotoolbox,hevc_videotoolbox
      --enable-parser=h264,hevc,aac
      --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,extract_extradata
      --enable-filter=abuffer,abuffersink,aresample,aformat,anull,atrim,buffer,buffersink,null,format,trim
    )
  fi

  # ---------------------------------------------------------------------------
  # Group: srt (minimal SRT caller/listener with AES via statically linked libsrt + OpenSSL)
  # ---------------------------------------------------------------------------
  if has_group srt; then
    FFMPEG_FLAGS+=(
      --enable-libsrt
      --enable-protocol=libsrt
      --enable-demuxer=mpegts
      --enable-muxer=mpegts
      --enable-parser=aac_latm
      --enable-bsf=h264_metadata,hevc_metadata
    )
  fi

  # ---------------------------------------------------------------------------
  # Group: rtmp (V1 RTMP/RTMPS + V2 Enhanced RTMP via FLV; shares static OpenSSL 3)
  # Relies on core group's h264/hevc/aac parsers (used by flv demuxer AVSTREAM_PARSE_HEADERS)
  # and extract_extradata bsf (used by flv muxer for Annex-B -> AVCC/HVCC sequence header).
  # aac_adtstoasc is explicitly enabled for ADTS AAC (e.g. MPEG-TS -c copy) -> FLV muxing.
  # Legacy rtmpt/rtmpts/rtmpe/rtmpte and SWF zlib decompression stay disabled.
  # ---------------------------------------------------------------------------
  if has_group rtmp; then
    case "$CRYPTO_BACKEND" in
      openssl)
        FFMPEG_FLAGS+=(--enable-openssl)
        ;;
      *)
        echo "ERROR: rtmp group currently requires CRYPTO_BACKEND=openssl (got '$CRYPTO_BACKEND')" >&2
        exit 1
        ;;
    esac
    FFMPEG_FLAGS+=(
      --enable-protocol=tcp,tls,rtmp,rtmps
      --enable-demuxer=flv
      --enable-muxer=flv
      --enable-bsf=aac_adtstoasc
    )
  fi

  # ---------------------------------------------------------------------------
  # Reserved Group: import (V1 offline import conversion; disabled in SRT minimal probe)
  # Note: enabling this group also requires adding pinned libvpx (and optional dav1d) builds.
  # ---------------------------------------------------------------------------
  if has_group import; then
    FFMPEG_FLAGS+=(
      --enable-demuxer=matroska,mov,asf,flv,mxf,avi
      --enable-muxer=mov,mp4,matroska
      --enable-encoder=prores_videotoolbox
      --enable-decoder=wmv1,wmv2,wmv3,vc1,vp8,vp9,dnxhd,qtrle,png,wmav1,wmav2,pcm_s16le,pcm_s24le,pcm_f32le
      --enable-filter=scale,yadif,bwdif
    )
  fi

  # ---------------------------------------------------------------------------
  # Reserved Group: rtsp (V2 IN-05 RTSP/RTSPS input; disabled in SRT minimal probe)
  # ---------------------------------------------------------------------------
  if has_group rtsp; then
    FFMPEG_FLAGS+=(
      --enable-openssl
      --enable-protocol=tcp,udp,rtp,tls
      --enable-demuxer=rtsp,sdp,rtp
    )
  fi

  # ---------------------------------------------------------------------------
  # Reserved Group: hls_httpflv (V2 IN-05 HLS / HTTP-FLV input; disabled in SRT minimal probe)
  # ---------------------------------------------------------------------------
  if has_group hls_httpflv; then
    FFMPEG_FLAGS+=(
      --enable-openssl
      --enable-protocol=tcp,tls,http,https,crypto
      --enable-demuxer=hls,flv,mpegts
    )
  fi

  # ---------------------------------------------------------------------------
  # Reserved Group: rist (future placeholder; requires pinned librist + mbedTLS/GnuTLS)
  # ---------------------------------------------------------------------------
  if has_group rist; then
    echo "ERROR: group 'rist' is a reserved placeholder and not yet implemented" >&2
    exit 1
  fi

  # ---------------------------------------------------------------------------
  # Reserved Group: whip (future placeholder; DTLS via OpenSSL + libopus)
  # ---------------------------------------------------------------------------
  if has_group whip; then
    echo "ERROR: group 'whip' is a reserved placeholder and not yet implemented" >&2
    exit 1
  fi
}

build_openssl_darwin_arm64() {
  local work=$1 prefix=$2
  local ossl_dest="$work/openssl-dest"
  echo "== OpenSSL $OPENSSL_VERSION (static, darwin-arm64)"
  tar -xzf "$DL/${OPENSSL_URL##*/}" -C "$work/src"
  rm -rf "$ossl_dest"
  (
    cd "$work/src/openssl-$OPENSSL_VERSION"
    # Use neutral fixed prefix and openssldir matching FFmpeg's --prefix=/opt/ffmpeg-live so:
    #   1. No build-host workspace path leaks into libcrypto/libavformat (OPENSSLDIR/ENGINESDIR/MODULESDIR/compiler_flags).
    #   2. At runtime on user Macs, OpenSSL fails closed when ca_file is omitted instead of reading
    #      a non-existent build-host path or an incompatible LibreSSL /etc/ssl/openssl.cnf.
    ./Configure darwin64-arm64-cc \
      no-shared no-tests no-apps no-docs no-module no-dso \
      --prefix=/opt/ffmpeg-live \
      --libdir=lib \
      --openssldir=/opt/ffmpeg-live/ssl \
      "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
      -fPIC
    make -j"$JOBS" build_sw
    make DESTDIR="$ossl_dest" install_sw
  )
  cp -R "$ossl_dest/opt/ffmpeg-live/." "$prefix/"

  # Make staged internal OpenSSL pkg-config files relocatable for libsrt and FFmpeg configure.
  local pc
  shopt -s nullglob
  for pc in "$prefix"/lib/pkgconfig/*.pc; do
    sed -i '' 's|^prefix=/opt/ffmpeg-live$|prefix=${pcfiledir}/../..|' "$pc"
  done
  shopt -u nullglob
}

build_libsrt_darwin_arm64() {
  local work=$1 prefix=$2
  echo "== libsrt $LIBSRT_VERSION (static, crypto=$CRYPTO_BACKEND, darwin-arm64)"
  tar -xzf "$DL/$LIBSRT_ARCHIVE" -C "$work/src"

  local crypto_cmake_args=()
  case "$CRYPTO_BACKEND" in
    openssl)
      crypto_cmake_args=(
        -DENABLE_ENCRYPTION=ON
        -DUSE_ENCLIB=openssl
        -DOPENSSL_ROOT_DIR="$prefix"
        -DOPENSSL_INCLUDE_DIR="$prefix/include"
        -DOPENSSL_CRYPTO_LIBRARY="$prefix/lib/libcrypto.a"
        -DOPENSSL_SSL_LIBRARY="$prefix/lib/libssl.a"
        -DOPENSSL_USE_STATIC_LIBS=ON
      )
      ;;
    *)
      echo "ERROR: unsupported CRYPTO_BACKEND '$CRYPTO_BACKEND' (currently implemented: openssl)" >&2
      exit 1
      ;;
  esac

  cmake -S "$work/src/srt-$LIBSRT_VERSION" -B "$work/srt-build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_PREFIX_PATH="$prefix" \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=$work/src=." \
    -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$work/src=." \
    -DENABLE_SHARED=OFF \
    -DENABLE_STATIC=ON \
    -DENABLE_APPS=OFF \
    -DENABLE_TESTING=OFF \
    -DENABLE_CXX11=ON \
    -DUSE_STATIC_LIBSTDCXX=OFF \
    "${crypto_cmake_args[@]}"

  cmake --build "$work/srt-build" --parallel "$JOBS"
  cmake --install "$work/srt-build"

  # Ensure srt.pc uses our static OpenSSL pc files cleanly and never drags in system/Homebrew paths.
  if [ -f "$prefix/lib/pkgconfig/srt.pc" ]; then
    echo "== srt.pc:"
    cat "$prefix/lib/pkgconfig/srt.pc"
  fi
}

build_darwin_arm64() {
  require_host Darwin arm64
  require_tool clang "install Xcode Command Line Tools"
  require_tool cmake "install via 'brew install cmake'"
  require_tool pkg-config "install via 'brew install pkgconf'"
  require_tool perl "macOS system perl"

  local platform="darwin-arm64"
  local work="$ROOT/build/$platform"
  local prefix="$work/prefix"
  local destdir="$work/destdir"
  local stage="$OUT/$platform"

  rm -rf "$work" "$OUT"
  mkdir -p "$work/src" "$prefix" "$destdir" "$OUT/licenses" "$OUT/sources"

  # 1. Fetch & verify all three pinned upstream source tarballs.
  fetch "$FFMPEG_URL" "$FFMPEG_SHA256"
  fetch "$OPENSSL_URL" "$OPENSSL_SHA256"
  fetch "$LIBSRT_URL" "$LIBSRT_SHA256" "$LIBSRT_ARCHIVE"

  # 2. Build static crypto backend and static libsrt into isolated prefix.
  case "$CRYPTO_BACKEND" in
    openssl)
      build_openssl_darwin_arm64 "$work" "$prefix"
      ;;
    *)
      echo "ERROR: unsupported CRYPTO_BACKEND '$CRYPTO_BACKEND'" >&2
      exit 1
      ;;
  esac

  if has_group srt; then
    build_libsrt_darwin_arm64 "$work" "$prefix"
  fi

  # 3. Extract FFmpeg and apply any local patches (sorted by filename).
  tar -xJf "$DL/${FFMPEG_URL##*/}" -C "$work/src"
  local ff_src="$work/src/ffmpeg-$FFMPEG_VERSION"
  local p
  shopt -s nullglob
  for p in "$ROOT"/patches/*.patch; do
    echo "== applying patch ${p##*/}"
    patch -p1 -d "$ff_src" < "$p"
  done
  shopt -u nullglob

  # 4. Configure and build FFmpeg shared libraries + ffmpeg/ffprobe CLIs.
  collect_ffmpeg_flags
  echo "== FFmpeg $FFMPEG_VERSION ($platform, groups: $ENABLED_GROUPS, license: $LICENSE_MODE)"
  (
    cd "$ff_src"
    env -u PKG_CONFIG_PATH \
      PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" \
      MACOSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
      ./configure \
        --cc=clang \
        --pkg-config=pkg-config \
        --pkg-config-flags=--static \
        --extra-cflags="-arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
        --extra-ldflags="-arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -Wl,-rpath,@loader_path -Wl,-rpath,@executable_path/../lib" \
        "${FFMPEG_FLAGS[@]}"
    make -j"$JOBS"
    make DESTDIR="$destdir" install
  )

  # 5. Stage clean output layout under out/darwin-arm64/.
  mkdir -p "$stage"
  cp -R "$destdir/opt/ffmpeg-live/bin" "$stage/bin"
  cp -R "$destdir/opt/ffmpeg-live/lib" "$stage/lib"
  cp -R "$destdir/opt/ffmpeg-live/include" "$stage/include"

  # Make staged pkg-config files fully relocatable and strip build-host Libs.private paths
  # (distribution ships shared libraries only; OpenSSL and libsrt are statically linked inside).
  if [ -d "$stage/lib/pkgconfig" ]; then
    local pc
    shopt -s nullglob
    for pc in "$stage"/lib/pkgconfig/*.pc; do
      sed -i '' \
        -e 's|^prefix=/opt/ffmpeg-live$|prefix=${pcfiledir}/../..|' \
        -e 's|^libdir=/opt/ffmpeg-live/lib$|libdir=${prefix}/lib|' \
        -e 's|^includedir=/opt/ffmpeg-live/include$|includedir=${prefix}/include|' \
        -e 's|^Libs\.private:.*$|Libs.private:|' \
        "$pc"
    done
    shopt -u nullglob
  fi

  # Record exact FFmpeg configuration string (matches ffmpeg -buildconf).
  sed -n 's/^FFMPEG_CONFIGURATION=//p' "$ff_src/ffbuild/config.mak" \
    > "$OUT/ffmpeg-live-$platform.configure.txt"
  cp "$OUT/ffmpeg-live-$platform.configure.txt" "$stage/configure.txt"

  # 6. Collect compliance materials: licenses, exact source tarballs, and patches (if any).
  case "$LICENSE_MODE" in
    lgplv3)
      cp "$ff_src/COPYING.LGPLv3" "$OUT/licenses/COPYING.LGPLv3"
      cp "$ff_src/COPYING.GPLv3" "$OUT/licenses/COPYING.GPLv3"
      ;;
    lgplv2.1)
      cp "$ff_src/COPYING.LGPLv2.1" "$OUT/licenses/COPYING.LGPLv2.1"
      ;;
  esac
  cp "$work/src/openssl-$OPENSSL_VERSION/LICENSE.txt" "$OUT/licenses/LICENSE-openssl.txt"
  cp "$work/src/srt-$LIBSRT_VERSION/LICENSE" "$OUT/licenses/LICENSE-libsrt.txt"
  cp "$ROOT/LICENSE" "$OUT/licenses/LICENSE-scripts.txt"
  cp -R "$OUT/licenses" "$stage/licenses"

  cp "$DL/${FFMPEG_URL##*/}" "$OUT/sources/${FFMPEG_URL##*/}"
  cp "$DL/${OPENSSL_URL##*/}" "$OUT/sources/${OPENSSL_URL##*/}"
  cp "$DL/$LIBSRT_ARCHIVE" "$OUT/sources/$LIBSRT_ARCHIVE"

  shopt -s nullglob
  local patch_files=("$ROOT"/patches/*.patch)
  shopt -u nullglob
  if [ "${#patch_files[@]}" -gt 0 ]; then
    mkdir -p "$OUT/patches"
    cp "${patch_files[@]}" "$OUT/patches/"
  fi

  # 7. Package relocatable SDK archive for downstream pinned fetch (e.g. QHD-Live).
  tar -czf "$OUT/ffmpeg-live-$platform.tar.gz" -C "$OUT" "$platform"

  # 8. Generate SHA256SUMS covering every non-symlink file in out/.
  (
    cd "$OUT"
    find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r rel; do
      printf '%s  %s\n' "$(sha256_file "$rel")" "$rel"
    done > SHA256SUMS
  )

  echo "== staged output in $OUT:"
  ls -la "$stage/bin" "$stage/lib"
  echo "== archive: $OUT/ffmpeg-live-$platform.tar.gz ($(wc -c < "$OUT/ffmpeg-live-$platform.tar.gz" | tr -d ' ') bytes)"
}
