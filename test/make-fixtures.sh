#!/usr/bin/env bash
# Generates test/fixtures/h264-aac.ts (2s 320x180@30fps H.264 + 48 kHz stereo AAC MPEG-TS)
# for deterministic SRT loopback smoke tests (runs offline on any macOS host with ffmpeg).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/test/fixtures/h264-aac.ts"
mkdir -p "$(dirname "$OUT")"

FFMPEG_BIN="${FFMPEG_BIN:-ffmpeg}"
"$FFMPEG_BIN" -hide_banner -y \
  -f lavfi -i "testsrc2=size=320x180:rate=30:duration=2" \
  -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=2" \
  -c:v h264_videotoolbox -b:v 300k -pix_fmt yuv420p -g 30 -bf 0 \
  -c:a aac_at -b:a 64k -ac 2 -ar 48000 \
  -f mpegts "$OUT"

ls -lh "$OUT"
