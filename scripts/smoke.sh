#!/usr/bin/env bash
# smoke.sh <staged-dir>
# Verifies license, component allowlist, and encrypted SRT loopback (127.0.0.1 caller -> listener)
# with AES passphrase, plus negative wrong-passphrase rejection.
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: $0 <staged-dir>" >&2
  exit 2
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=../versions.env
. "$ROOT/versions.env"

STAGE=$(cd "$1" && pwd)
FF="$STAGE/bin/ffmpeg"
FP="$STAGE/bin/ffprobe"
FIXTURE="$ROOT/test/fixtures/h264-aac.ts"

[ -x "$FF" ] || { echo "FAIL: missing $FF" >&2; exit 1; }
[ -x "$FP" ] || { echo "FAIL: missing $FP" >&2; exit 1; }
[ -f "$FIXTURE" ] || { echo "FAIL: missing fixture $FIXTURE" >&2; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-live-smoke.XXXXXX")
cleanup() {
  local pids
  pids=$(jobs -p 2>/dev/null || true)
  if [ -n "$pids" ]; then
    kill $pids 2>/dev/null || true
    wait $pids 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ff() { "$FF" -hide_banner -nostdin "$@"; }
fp() { "$FP" -hide_banner "$@"; }

# 1. Version, configure flags, and license check.
version=$(ff -version | sed -n '1p')
echo "== $version"
case "$version" in
  *"-$FFMPEG_EXTRA_VERSION"*) ;;
  *) fail "unexpected ffmpeg version string: $version" ;;
esac

buildconf=$(ff -buildconf)
if echo "$buildconf" | grep -qiE 'gpl|nonfree'; then
  fail "prohibited gpl or nonfree flag in -buildconf"
fi

ff -L > "$TMP/license.txt"
case "$LICENSE_MODE" in
  lgplv3)
    echo "$buildconf" | grep -q -- '--enable-version3' || fail "missing --enable-version3 for lgplv3"
    grep -q "GNU Lesser General Public" "$TMP/license.txt" \
      && grep -q "version 3" "$TMP/license.txt" \
      || fail "ffmpeg -L did not report LGPL version 3"
    echo "ok   license: LGPLv3 (--enable-version3, zero gpl/nonfree)"
    ;;
  lgplv2.1)
    ! echo "$buildconf" | grep -q -- '--enable-version3' || fail "unexpected --enable-version3 for lgplv2.1"
    grep -q "GNU Lesser General Public" "$TMP/license.txt" \
      && grep -q "version 2.1" "$TMP/license.txt" \
      || fail "ffmpeg -L did not report LGPL version 2.1"
    echo "ok   license: LGPLv2.1+ (zero gpl/nonfree/version3)"
    ;;
esac

# 2. Component allowlist verification.
ff -protocols > "$TMP/protocols.txt"
grep -Eq '^[[:space:]]+srt$' "$TMP/protocols.txt" || fail "missing srt protocol"

ff -muxers > "$TMP/muxers.txt"
ff -demuxers > "$TMP/demuxers.txt"
grep -Eq ' mpegts ' "$TMP/muxers.txt" || fail "missing mpegts muxer"
grep -Eq ' mpegts ' "$TMP/demuxers.txt" || fail "missing mpegts demuxer"

ff -encoders > "$TMP/encoders.txt"
for enc in h264_videotoolbox hevc_videotoolbox aac_at; do
  grep -Eq " $enc " "$TMP/encoders.txt" || fail "missing encoder $enc"
done

ff -decoders > "$TMP/decoders.txt"
for dec in h264 hevc aac; do
  grep -Eq " $dec " "$TMP/decoders.txt" || fail "missing decoder $dec"
done

# Ensure no GPL software video encoders sneaked in.
if grep -Eq ' libx264 | libx265 | libxvid ' "$TMP/encoders.txt"; then
  fail "unexpected GPL software encoder found"
fi
echo "ok   components: srt protocol, mpegts mux/demux, h264/hevc/aac decoders, VideoToolbox/AudioToolbox encoders"

# 3. Encrypted SRT loopback (127.0.0.1 caller -> listener) with AES-128 passphrase.
# Units in FFmpeg libsrt: latency/rcvlatency/timeout/listen_timeout are in microseconds; connect_timeout is in milliseconds.
# Ports intentionally avoid the digit 8.
PORT=19101
PASSPHRASE="qhd-live-srt-smoke-aes-key-2026"
OUT_TS="$TMP/received.ts"

echo "== running AES-128 SRT loopback on 127.0.0.1:$PORT"
ff -y -i "srt://127.0.0.1:$PORT?mode=listener&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&listen_timeout=10000000&timeout=5000000&rcvlatency=120000" \
  -c copy -f mpegts "$OUT_TS" > "$TMP/listener.log" 2>&1 &
listener_pid=$!

sleep 1

ff -re -i "$FIXTURE" -c copy -f mpegts \
  "srt://127.0.0.1:$PORT?mode=caller&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&connect_timeout=3000&latency=120000" \
  > "$TMP/caller.log" 2>&1 \
  || { echo "--- caller.log ---"; cat "$TMP/caller.log"; echo "--- listener.log ---"; cat "$TMP/listener.log"; fail "SRT caller failed"; }

wait "$listener_pid" \
  || { echo "--- listener.log ---"; cat "$TMP/listener.log"; fail "SRT listener exited non-zero"; }

[ -s "$OUT_TS" ] || fail "received MPEG-TS is empty"

# Inspect received TS with our built ffprobe.
# Note: MPEG-TS files expose streams both at top-level and under program entries, so take the first match.
fp -v error -select_streams v:0 -count_frames \
  -show_entries stream=codec_name,width,height,nb_read_frames \
  -of default=noprint_wrappers=1 "$OUT_TS" > "$TMP/probe_v.txt"
fp -v error -select_streams a:0 -count_frames \
  -show_entries stream=codec_name,sample_rate,channels,nb_read_frames \
  -of default=noprint_wrappers=1 "$OUT_TS" > "$TMP/probe_a.txt"

head -n 4 "$TMP/probe_v.txt"
head -n 4 "$TMP/probe_a.txt"

grep -qx 'codec_name=h264' "$TMP/probe_v.txt" || fail "received video codec is not h264"
grep -qx 'codec_name=aac' "$TMP/probe_a.txt" || fail "received audio codec is not aac"

v_frames=$(awk -F= '/^nb_read_frames=/{print $2; exit}' "$TMP/probe_v.txt")
a_frames=$(awk -F= '/^nb_read_frames=/{print $2; exit}' "$TMP/probe_a.txt")
[ "${v_frames:-0}" -ge 45 ] || fail "received too few video frames: ${v_frames:-0}"
[ "${a_frames:-0}" -ge 40 ] || fail "received too few audio frames: ${a_frames:-0}"
echo "ok   SRT AES-128 loopback: received h264 ($v_frames frames) + aac ($a_frames frames)"

# 4. Negative AES test: mismatched passphrase MUST be rejected by libsrt/OpenSSL.
BAD_PORT=19102
echo "== verifying wrong AES passphrase is rejected on 127.0.0.1:$BAD_PORT"
ff -y -i "srt://127.0.0.1:$BAD_PORT?mode=listener&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&listen_timeout=4000000&timeout=4000000" \
  -c copy -f null - > "$TMP/bad-listener.log" 2>&1 &
bad_listener_pid=$!

sleep 1

if ff -i "$FIXTURE" -c copy -f mpegts \
  "srt://127.0.0.1:$BAD_PORT?mode=caller&passphrase=wrong-passphrase-must-fail&pbkeylen=16&enforced_encryption=1&connect_timeout=2000" \
  > "$TMP/bad-caller.log" 2>&1; then
  fail "SRT caller with mismatched AES passphrase unexpectedly succeeded"
fi
kill "$bad_listener_pid" 2>/dev/null || true
wait "$bad_listener_pid" 2>/dev/null || true
echo "ok   SRT AES negative check: mismatched passphrase rejected"

echo "PASS smoke"
