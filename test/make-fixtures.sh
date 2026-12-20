#!/usr/bin/env bash
# Regenerates the committed smoke-test fixtures (runs offline on any macOS host with a full ffmpeg build,
# e.g. Homebrew's; the generator is a test-only tool and never part of the distributed artifacts):
#   test/fixtures/h264-aac.ts   2s 320x180@30fps H.264 + 48 kHz stereo AAC MPEG-TS (SRT/RTMP/RTSP loopback)
#   test/fixtures/import/*      tiny (<= 0.5 s; 64x64 or smaller except DNxHR 256x144) clips, one per import-group container/codec pair,
#                               decoded by scripts/smoke.sh; the expected codecs/frame counts live in smoke.sh.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIX="$ROOT/test/fixtures"
IMP="$FIX/import"
mkdir -p "$FIX" "$IMP"

FFMPEG_BIN="${FFMPEG_BIN:-ffmpeg}"
export SVT_LOG=1  # libsvtav1: errors only
gen() { "$FFMPEG_BIN" -hide_banner -loglevel error -y -bitexact "$@"; }

# Usage: test/make-fixtures.sh [all|import]   (import: only regenerate test/fixtures/import/*)
if [ "${1:-all}" != import ]; then
  "$FFMPEG_BIN" -hide_banner -y \
    -f lavfi -i "testsrc2=size=320x180:rate=30:duration=2" \
    -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=2" \
    -c:v h264_videotoolbox -b:v 300k -pix_fmt yuv420p -g 30 -bf 0 \
    -c:a aac_at -b:a 64k -ac 2 -ar 48000 \
    -f mpegts "$FIX/h264-aac.ts"
fi

# 5 video frames at 10 fps (MXF: 5 frames at 25 fps; DNxHR: 3 frames) + 0.5 s mono audio (Vorbis: stereo, the only layout
# the native Vorbis encoder supports).
V=(-f lavfi -i "testsrc2=size=64x64:rate=10:duration=0.5")
V25=(-f lavfi -i "testsrc2=size=64x64:rate=25:duration=0.2")
A=(-f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=0.5")
MONO=(-ac 1 -shortest)

# WebM / Matroska: VP9 + Opus, VP8 + Vorbis, VP9 with alpha (libvpx), AV1 + FLAC (dav1d), MPEG-4 Part 2 + E-AC-3.
gen "${V[@]}" "${A[@]}" -c:v libvpx-vp9 -b:v 50k -c:a libopus -b:a 24k "${MONO[@]}" "$IMP/vp9-opus.webm"
gen "${V[@]}" "${A[@]}" -c:v libvpx -b:v 50k -c:a vorbis -strict experimental -ac 2 -shortest "$IMP/vp8-vorbis.webm"
gen -f lavfi -i "testsrc2=size=64x64:rate=10:duration=0.5,format=yuva420p,geq=lum='lum(X,Y)':cb='cb(X,Y)':cr='cr(X,Y)':a='X*4'" \
  -c:v libvpx-vp9 -pix_fmt yuva420p -b:v 50k -auto-alt-ref 0 "$IMP/vp9-alpha.webm"
gen "${V[@]}" "${A[@]}" -c:v libsvtav1 -preset 12 -b:v 50k -c:a flac "${MONO[@]}" "$IMP/av1-flac.mkv"
gen "${V[@]}" "${A[@]}" -c:v mpeg4 -q:v 10 -c:a eac3 -b:a 64k "${MONO[@]}" "$IMP/mpeg4-eac3.mkv"

# ASF: WMV2 + WMA v2 video, WMA v1 audio-only.
gen "${V[@]}" "${A[@]}" -c:v wmv2 -b:v 50k -c:a wmav2 -b:a 32k "${MONO[@]}" "$IMP/wmv2-wmav2.wmv"
gen "${A[@]}" -c:a wmav1 -b:a 32k -ac 1 "$IMP/wmav1.wma"

# FLV: Sorenson H.263 + MP3.
gen "${V[@]}" "${A[@]}" -c:v flv -b:v 50k -c:a libmp3lame -b:a 32k -ar 44100 "${MONO[@]}" "$IMP/flv1-mp3.flv"

# MXF: DNxHR LB (encoder minimum 256x120) + 24-bit PCM, MPEG-2 + 16-bit PCM, ProRes 422 Proxy.
gen -f lavfi -i "testsrc2=size=256x144:rate=25:duration=0.12" "${A[@]}" -c:v dnxhd -profile:v dnxhr_lb -pix_fmt yuv422p -c:a pcm_s24le "${MONO[@]}" "$IMP/dnxhr-pcm.mxf"
gen "${V25[@]}" "${A[@]}" -c:v mpeg2video -b:v 200k -c:a pcm_s16le "${MONO[@]}" "$IMP/mpeg2-pcm.mxf"
gen "${V25[@]}" -c:v prores_ks -profile:v 0 "$IMP/prores.mxf"

# MOV legacy alpha: QuickTime Animation (ARGB), PNG (RGBA).
gen -f lavfi -i "testsrc2=size=32x32:rate=10:duration=0.5,format=argb" -c:v qtrle "$IMP/qtrle-alpha.mov"
gen -f lavfi -i "testsrc2=size=32x32:rate=10:duration=0.5,format=rgba" -c:v png "$IMP/png-alpha.mov"

# AVI: MS-MPEG4 v3 (DivX 3) + AC-3, MJPEG + MP2, uncompressed BGRA + 8-bit PCM.
gen "${V[@]}" "${A[@]}" -c:v msmpeg4 -b:v 50k -c:a ac3 -b:a 64k "${MONO[@]}" "$IMP/msmpeg4v3-ac3.avi"
gen "${V[@]}" "${A[@]}" -c:v mjpeg -q:v 10 -c:a mp2 -b:a 64k "${MONO[@]}" "$IMP/mjpeg-mp2.avi"
gen -f lavfi -i "testsrc2=size=16x16:rate=10:duration=0.5,format=bgra" "${A[@]}" \
  -c:v rawvideo -c:a pcm_u8 -ar 8000 "${MONO[@]}" "$IMP/rawvideo-pcm.avi"

ls -l "$FIX" "$IMP"
