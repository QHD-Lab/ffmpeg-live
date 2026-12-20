#!/usr/bin/env bash
# smoke.sh <staged-dir>
# Verifies license, component allowlist, encrypted SRT loopback, RTMP loopback,
# RTMPS TLS certificate + hostname verification (positive & negative), best-effort
# Enhanced RTMP (HEVC via VideoToolbox), RTSP client pull over TCP and UDP with Digest
# authentication (positive & negative) against a test-only Python server, and import-group
# decoding of every committed test/fixtures/import clip. All sockets bind strictly to 127.0.0.1.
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

has_group() {
  local target=$1 g
  for g in $ENABLED_GROUPS; do
    [ "$g" = "$target" ] && return 0
  done
  return 1
}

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

stop_bg() {
  local pid
  for pid in "$@"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
    if [ -n "$pid" ]; then
      wait "$pid" 2>/dev/null || true
    fi
  done
}

# -----------------------------------------------------------------------------
# 1. Version, configure flags, and license check.
# -----------------------------------------------------------------------------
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

# -----------------------------------------------------------------------------
# 2. Component allowlist verification.
# -----------------------------------------------------------------------------
ff -protocols > "$TMP/protocols.txt"
ff -muxers > "$TMP/muxers.txt"
ff -demuxers > "$TMP/demuxers.txt"
ff -bsfs > "$TMP/bsfs.txt"
ff -encoders > "$TMP/encoders.txt"
ff -decoders > "$TMP/decoders.txt"

if has_group srt; then
  grep -Eq '^[[:space:]]+srt$' "$TMP/protocols.txt" || fail "missing srt protocol"
  grep -Eq ' mpegts ' "$TMP/muxers.txt" || fail "missing mpegts muxer"
  grep -Eq ' mpegts ' "$TMP/demuxers.txt" || fail "missing mpegts demuxer"
  for bsf in h264_metadata hevc_metadata; do
    grep -Eq "^[[:space:]]*$bsf$" "$TMP/bsfs.txt" || fail "missing srt bsf $bsf"
  done
fi

if has_group rtmp; then
  echo "$buildconf" | grep -q -- '--enable-openssl' || fail "missing --enable-openssl for rtmp group"
  for proto in tcp tls rtmp rtmps; do
    grep -Eq "^[[:space:]]+$proto$" "$TMP/protocols.txt" || fail "missing $proto protocol"
  done
  for legacy in rtmpe rtmpt rtmpte rtmpts; do
    if grep -Eq "^[[:space:]]+$legacy$" "$TMP/protocols.txt"; then
      fail "unexpected legacy protocol enabled: $legacy"
    fi
  done
  grep -Eq ' flv ' "$TMP/muxers.txt" || fail "missing flv muxer"
  grep -Eq ' flv ' "$TMP/demuxers.txt" || fail "missing flv demuxer"
  grep -Eq '^[[:space:]]*aac_adtstoasc$' "$TMP/bsfs.txt" || fail "missing aac_adtstoasc bsf"
fi

for bsf in h264_mp4toannexb hevc_mp4toannexb extract_extradata; do
  grep -Eq "^[[:space:]]*$bsf$" "$TMP/bsfs.txt" || fail "missing core bsf $bsf"
done

for enc in h264_videotoolbox hevc_videotoolbox aac_at; do
  grep -Eq " $enc " "$TMP/encoders.txt" || fail "missing encoder $enc"
done

for dec in h264 hevc aac; do
  grep -Eq " $dec " "$TMP/decoders.txt" || fail "missing decoder $dec"
done

# Verify required parsers are present in build configuration (used by mpegts and flv demuxers).
for parser in h264 hevc aac; do
  echo "$buildconf" | grep -Eq -- "--enable-parser=[^[:space:]]*[=',]$parser([,'[:space:]]|$)" \
    || fail "missing parser $parser in -buildconf"
done

if has_group rtsp; then
  echo "$buildconf" | grep -q -- '--enable-openssl' || fail "missing --enable-openssl for rtsp group"
  for proto in tcp udp rtp tls; do
    grep -Eq "^[[:space:]]+$proto$" "$TMP/protocols.txt" || fail "missing $proto protocol for rtsp group"
  done
  for dmx in rtsp sdp rtp; do
    grep -Eq "^ D[[:space:]]+$dmx[[:space:]]" "$TMP/demuxers.txt" || fail "missing $dmx demuxer"
  done
fi

if has_group import; then
  for dmx in 'matroska,webm' asf flv mxf avi 'mov,mp4,m4a,3gp,3g2,mj2'; do
    grep -Fq " $dmx " "$TMP/demuxers.txt" || fail "missing import demuxer $dmx"
  done
  for dec in libvpx libvpx-vp9 libdav1d wmv1 wmv2 wmv3 vc1 dnxhd prores mpeg4 msmpeg4v2 msmpeg4 mpeg2video \
             mjpeg dvvideo flv qtrle png rawvideo vp6 vp6f vp6a wmav1 wmav2 wmapro vorbis opus flac ac3 eac3 \
             mp3float mp2float pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le pcm_f32le pcm_u8; do
    grep -Eq " $dec " "$TMP/decoders.txt" || fail "missing import decoder $dec"
  done
  # VP8/VP9 must decode through libvpx and AV1 through dav1d (native decoders stay disabled).
  for dec in vp8 vp9 av1; do
    if grep -Eq "^ [A-Z.]{6} $dec " "$TMP/decoders.txt"; then
      fail "unexpected native $dec decoder (import group uses libvpx/dav1d)"
    fi
  done
  echo "$buildconf" | grep -q -- '--enable-libvpx' || fail "missing --enable-libvpx"
  echo "$buildconf" | grep -q -- '--enable-libdav1d' || fail "missing --enable-libdav1d"
fi

# Strict encoder and muxer allowlists: encoding is VideoToolbox/AudioToolbox only, and the rtsp and
# import groups add no muxers (no RTSP/RTP publishing, no remuxing in FFmpeg).
allowed_encoders="aac_at h264_videotoolbox hevc_videotoolbox"
got_encoders=$(awk 'f && NF {print $2} /^ ------/ {f=1}' "$TMP/encoders.txt" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
[ "$got_encoders" = "$allowed_encoders" ] || fail "encoder allowlist mismatch: got '$got_encoders', expected '$allowed_encoders'"
allowed_muxers="null"
has_group srt && allowed_muxers="$allowed_muxers mpegts adts latm"
has_group rtmp && allowed_muxers="$allowed_muxers flv"
got_muxers=$(awk 'f && NF {print $2} /^ ---/ {f=1}' "$TMP/muxers.txt")
[ -n "$got_muxers" ] || fail "could not parse ffmpeg -muxers output"
for mux in $got_muxers; do
  case " $allowed_muxers " in
    *" $mux "*) ;;
    *) fail "unexpected muxer enabled: $mux" ;;
  esac
done
echo "ok   components: enabled groups ($ENABLED_GROUPS) allowlist verified"

# Baseline fixture frame counts for loopback comparison.
src_v_frames=$(fp -v error -select_streams v:0 -count_frames \
  -show_entries stream=nb_read_frames -of default=noprint_wrappers=1:nokey=1 "$FIXTURE" | head -n 1)
src_a_frames=$(fp -v error -select_streams a:0 -count_frames \
  -show_entries stream=nb_read_frames -of default=noprint_wrappers=1:nokey=1 "$FIXTURE" | head -n 1)
echo "== fixture baseline: h264=${src_v_frames} frames, aac=${src_a_frames} frames"
min_v=$(( src_v_frames > 10 ? src_v_frames - 10 : 1 ))
min_a=$(( src_a_frames > 10 ? src_a_frames - 10 : 1 ))

probe_media_file() {
  local file=$1 expected_vcodec=$2 expected_acodec=$3 min_v=$4 min_a=$5 label=$6
  [ -s "$file" ] || fail "$label: output file is empty"

  fp -v error -select_streams v:0 -count_frames \
    -show_entries stream=codec_name,width,height,nb_read_frames \
    -of default=noprint_wrappers=1 "$file" > "$TMP/probe_v.txt"
  fp -v error -select_streams a:0 -count_frames \
    -show_entries stream=codec_name,sample_rate,channels,nb_read_frames \
    -of default=noprint_wrappers=1 "$file" > "$TMP/probe_a.txt"

  head -n 4 "$TMP/probe_v.txt"
  head -n 4 "$TMP/probe_a.txt"

  grep -qx "codec_name=$expected_vcodec" "$TMP/probe_v.txt" \
    || fail "$label: received video codec is not $expected_vcodec"
  grep -qx "codec_name=$expected_acodec" "$TMP/probe_a.txt" \
    || fail "$label: received audio codec is not $expected_acodec"

  local v_frames a_frames
  v_frames=$(awk -F= '/^nb_read_frames=/{print $2; exit}' "$TMP/probe_v.txt")
  a_frames=$(awk -F= '/^nb_read_frames=/{print $2; exit}' "$TMP/probe_a.txt")
  [ "${v_frames:-0}" -ge "$min_v" ] || fail "$label: received too few video frames: ${v_frames:-0} (expected >= $min_v)"
  [ "${a_frames:-0}" -ge "$min_a" ] || fail "$label: received too few audio frames: ${a_frames:-0} (expected >= $min_a)"
  echo "ok   $label: received $expected_vcodec ($v_frames frames) + $expected_acodec ($a_frames frames)"
}

# -----------------------------------------------------------------------------
# 3. Encrypted SRT loopback (127.0.0.1 caller -> listener) + wrong-passphrase check.
# -----------------------------------------------------------------------------
if has_group srt; then
  # Units in FFmpeg libsrt: latency/rcvlatency/timeout/listen_timeout are in microseconds; connect_timeout is in milliseconds.
  # Ports intentionally avoid the digit 8.
  SRT_PORT=19101
  PASSPHRASE="qhd-live-srt-smoke-aes-key-2026"
  OUT_TS="$TMP/received.ts"

  echo "== running AES-128 SRT loopback on 127.0.0.1:$SRT_PORT"
  ff -y -i "srt://127.0.0.1:$SRT_PORT?mode=listener&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&listen_timeout=10000000&timeout=5000000&rcvlatency=120000" \
    -c copy -f mpegts "$OUT_TS" > "$TMP/srt-listener.log" 2>&1 &
  srt_listener_pid=$!

  sleep 1

  ff -re -i "$FIXTURE" -c copy -f mpegts \
    "srt://127.0.0.1:$SRT_PORT?mode=caller&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&connect_timeout=3000&latency=120000" \
    > "$TMP/srt-caller.log" 2>&1 \
    || { echo "--- srt-caller.log ---"; cat "$TMP/srt-caller.log"; echo "--- srt-listener.log ---"; cat "$TMP/srt-listener.log"; fail "SRT caller failed"; }

  wait "$srt_listener_pid" \
    || { echo "--- srt-listener.log ---"; cat "$TMP/srt-listener.log"; fail "SRT listener exited non-zero"; }

  probe_media_file "$OUT_TS" h264 aac 45 40 "SRT AES-128 loopback"

  SRT_BAD_PORT=19102
  echo "== verifying wrong AES passphrase is rejected on 127.0.0.1:$SRT_BAD_PORT"
  ff -y -i "srt://127.0.0.1:$SRT_BAD_PORT?mode=listener&passphrase=$PASSPHRASE&pbkeylen=16&enforced_encryption=1&listen_timeout=4000000&timeout=4000000" \
    -c copy -f null - > "$TMP/srt-bad-listener.log" 2>&1 &
  srt_bad_listener_pid=$!

  sleep 1

  if ff -i "$FIXTURE" -c copy -f mpegts \
    "srt://127.0.0.1:$SRT_BAD_PORT?mode=caller&passphrase=wrong-passphrase-must-fail&pbkeylen=16&enforced_encryption=1&connect_timeout=2000" \
    > "$TMP/srt-bad-caller.log" 2>&1; then
    stop_bg "$srt_bad_listener_pid"
    fail "SRT caller with mismatched AES passphrase unexpectedly succeeded"
  fi
  stop_bg "$srt_bad_listener_pid"
  echo "ok   SRT AES negative check: mismatched passphrase rejected"
fi

# -----------------------------------------------------------------------------
# 4. RTMP / RTMPS / Enhanced RTMP tests (all bound strictly to 127.0.0.1).
# -----------------------------------------------------------------------------
if has_group rtmp; then
  # 4a. Plain RTMP loopback (H.264 + AAC via -c copy -f flv, exercising aac_adtstoasc + extract_extradata).
  RTMP_PORT=19103
  OUT_RTMP_FLV="$TMP/rtmp-received.flv"

  echo "== running RTMP loopback on 127.0.0.1:$RTMP_PORT"
  ff -y -listen 1 -timeout 10 -i "rtmp://127.0.0.1:$RTMP_PORT/live/smoke" \
    -c copy -f flv "$OUT_RTMP_FLV" > "$TMP/rtmp-rx.log" 2>&1 &
  rtmp_rx_pid=$!

  sleep 1

  ff -re -i "$FIXTURE" -c copy -f flv "rtmp://127.0.0.1:$RTMP_PORT/live/smoke" \
    > "$TMP/rtmp-tx.log" 2>&1 \
    || { echo "--- rtmp-tx.log ---"; cat "$TMP/rtmp-tx.log"; echo "--- rtmp-rx.log ---"; cat "$TMP/rtmp-rx.log"; fail "RTMP publisher failed"; }

  wait "$rtmp_rx_pid" \
    || { echo "--- rtmp-rx.log ---"; cat "$TMP/rtmp-rx.log"; fail "RTMP listener exited non-zero"; }

  probe_media_file "$OUT_RTMP_FLV" h264 aac "$min_v" "$min_a" "RTMP loopback"

  # 4b. Ephemeral CA + server certificate generation for RTMPS tests (deleted on EXIT; never printed).
  # Note: FFmpeg's libavformat/rtmpproto.c explicitly disallows listen mode for rtmps
  # ("rtmp_listen not available for rtmps"), so this test places a tiny Python 3 stdlib TLS
  # terminator in front of `ffmpeg -listen 1 rtmp://127.0.0.1:<backend>` without adding any
  # dependency to the distributed artifacts.
  OPENSSL_BIN=$(command -v openssl || true)
  [ -n "$OPENSSL_BIN" ] || fail "openssl CLI not found for generating ephemeral RTMPS test certs"
  PYTHON_BIN=$(command -v python3 || true)
  [ -n "$PYTHON_BIN" ] || fail "python3 not found for test-only RTMPS TLS terminator"

  CERT_DIR="$TMP/certs"
  mkdir -p "$CERT_DIR"
  chmod 700 "$CERT_DIR"

  cat > "$CERT_DIR/ca.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = QHD-Live-Smoke-CA

[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

  cat > "$CERT_DIR/other-ca.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = QHD-Live-Untrusted-CA

[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

  cat > "$CERT_DIR/server-ext.cnf" <<'EOF'
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,IP:127.0.0.1
EOF

  "$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
    -config "$CERT_DIR/ca.cnf" -extensions v3_ca \
    -keyout "$CERT_DIR/ca.key" -out "$CERT_DIR/ca.crt" >/dev/null 2>&1 \
    || fail "failed to generate ephemeral test CA"

  "$OPENSSL_BIN" req -newkey rsa:2048 -nodes \
    -subj "/CN=localhost" \
    -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.csr" >/dev/null 2>&1 \
    || fail "failed to generate ephemeral server CSR"

  "$OPENSSL_BIN" x509 -req -in "$CERT_DIR/server.csr" \
    -CA "$CERT_DIR/ca.crt" -CAkey "$CERT_DIR/ca.key" -CAcreateserial \
    -out "$CERT_DIR/server.crt" -days 1 -sha256 \
    -extfile "$CERT_DIR/server-ext.cnf" >/dev/null 2>&1 \
    || fail "failed to sign ephemeral server certificate"

  "$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
    -config "$CERT_DIR/other-ca.cnf" -extensions v3_ca \
    -keyout "$CERT_DIR/other-ca.key" -out "$CERT_DIR/other-ca.crt" >/dev/null 2>&1 \
    || fail "failed to generate ephemeral untrusted CA"

  # Test-only single-connection TLS -> TCP loopback relay (127.0.0.1 only).
  cat > "$TMP/tls_relay.py" <<'PY'
import os, socket, ssl, sys, threading

tls_port = int(sys.argv[1])
backend_port = int(sys.argv[2])
cert_file = sys.argv[3]
key_file = sys.argv[4]
ready_file = sys.argv[5]

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
ctx.load_cert_chain(certfile=cert_file, keyfile=key_file)

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", tls_port))
srv.listen(4)
srv.settimeout(12.0)

with open(ready_file, "w") as f:
    f.write("ready\n")

try:
    conn, _ = srv.accept()
except socket.timeout:
    sys.stderr.write("tls_relay: timed out waiting for client\n")
    srv.close()
    sys.exit(1)

srv.close()
conn.settimeout(12.0)

try:
    tls_conn = ctx.wrap_socket(conn, server_side=True)
except Exception as e:
    sys.stderr.write(f"tls_relay: handshake failed: {type(e).__name__}: {e}\n")
    conn.close()
    sys.exit(0)

backend = socket.create_connection(("127.0.0.1", backend_port), timeout=5.0)
backend.settimeout(None)
tls_conn.settimeout(None)

def pipe(src, dst, half_close_dst):
    try:
        while True:
            data = src.recv(16384)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    finally:
        if half_close_dst:
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass

t1 = threading.Thread(target=pipe, args=(tls_conn, backend, True), daemon=True)
t2 = threading.Thread(target=pipe, args=(backend, tls_conn, False), daemon=True)
t1.start()
t2.start()
t1.join(timeout=20.0)
t2.join(timeout=5.0)

for s in (tls_conn, backend):
    try:
        s.close()
    except Exception:
        pass
PY

  wait_ready() {
    local ready_file=$1 i=0
    while [ ! -f "$ready_file" ] && [ "$i" -lt 50 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -f "$ready_file" ] || fail "TLS test relay did not become ready ($ready_file)"
  }

  # 4c. RTMPS positive test: trusted test CA + hostname verification (localhost SAN) MUST succeed.
  RTMPS_TLS_PORT=19104
  RTMPS_BACK_PORT=19105
  OUT_RTMPS_FLV="$TMP/rtmps-received.flv"
  READY_OK="$TMP/relay-ok.ready"

  echo "== running RTMPS trusted-CA loopback on 127.0.0.1:$RTMPS_TLS_PORT -> 127.0.0.1:$RTMPS_BACK_PORT"
  ff -y -listen 1 -timeout 10 -i "rtmp://127.0.0.1:$RTMPS_BACK_PORT/live/smoke" \
    -c copy -f flv "$OUT_RTMPS_FLV" > "$TMP/rtmps-rx.log" 2>&1 &
  rtmps_rx_pid=$!

  sleep 1

  "$PYTHON_BIN" "$TMP/tls_relay.py" "$RTMPS_TLS_PORT" "$RTMPS_BACK_PORT" \
    "$CERT_DIR/server.crt" "$CERT_DIR/server.key" "$READY_OK" > "$TMP/rtmps-relay.log" 2>&1 &
  rtmps_relay_pid=$!
  wait_ready "$READY_OK"

  env -u SSL_CERT_FILE -u SSL_CERT_DIR \
    "$FF" -hide_banner -nostdin -re -i "$FIXTURE" -c copy \
    -tls_verify 1 -ca_file "$CERT_DIR/ca.crt" -verifyhost localhost \
    -f flv "rtmps://127.0.0.1:$RTMPS_TLS_PORT/live/smoke" \
    > "$TMP/rtmps-tx.log" 2>&1 \
    || { echo "--- rtmps-tx.log ---"; cat "$TMP/rtmps-tx.log"; echo "--- rtmps-relay.log ---"; cat "$TMP/rtmps-relay.log"; echo "--- rtmps-rx.log ---"; cat "$TMP/rtmps-rx.log"; stop_bg "$rtmps_relay_pid" "$rtmps_rx_pid"; fail "RTMPS trusted-CA publisher failed"; }

  wait "$rtmps_relay_pid" || true
  wait "$rtmps_rx_pid" \
    || { echo "--- rtmps-rx.log ---"; cat "$TMP/rtmps-rx.log"; fail "RTMPS backend listener exited non-zero"; }

  probe_media_file "$OUT_RTMPS_FLV" h264 aac "$min_v" "$min_a" "RTMPS trusted-CA loopback"

  # Helper for RTMPS negative verification tests: publisher MUST fail and backend MUST receive zero bytes.
  run_rtmps_negative() {
    local label=$1 tls_port=$2 back_port=$3
    shift 3
    local out_file="$TMP/rtmps-neg-${tls_port}.flv"
    local ready_file="$TMP/relay-neg-${tls_port}.ready"

    echo "== verifying RTMPS rejection ($label) on 127.0.0.1:$tls_port"
    ff -y -listen 1 -timeout 6 -i "rtmp://127.0.0.1:$back_port/live/smoke" \
      -c copy -f flv "$out_file" > "$TMP/rtmps-neg-${tls_port}-rx.log" 2>&1 &
    local rx_pid=$!

    sleep 0.5

    "$PYTHON_BIN" "$TMP/tls_relay.py" "$tls_port" "$back_port" \
      "$CERT_DIR/server.crt" "$CERT_DIR/server.key" "$ready_file" \
      > "$TMP/rtmps-neg-${tls_port}-relay.log" 2>&1 &
    local relay_pid=$!
    wait_ready "$ready_file"

    if env -u SSL_CERT_FILE -u SSL_CERT_DIR \
      "$FF" -hide_banner -nostdin -i "$FIXTURE" -c copy "$@" \
      -f flv "rtmps://127.0.0.1:$tls_port/live/smoke" \
      > "$TMP/rtmps-neg-${tls_port}-tx.log" 2>&1; then
      stop_bg "$relay_pid" "$rx_pid"
      fail "RTMPS publisher unexpectedly succeeded for negative case: $label"
    fi

    stop_bg "$relay_pid" "$rx_pid"

    if ! grep -q 'certificate verify failed' "$TMP/rtmps-neg-${tls_port}-tx.log"; then
      echo "--- rtmps-neg-${tls_port}-tx.log ---"
      cat "$TMP/rtmps-neg-${tls_port}-tx.log"
      fail "RTMPS negative case ($label) failed, but not due to TLS certificate verification"
    fi

    if [ -s "$out_file" ]; then
      fail "RTMPS receiver unexpectedly wrote data for negative case: $label"
    fi
    echo "ok   RTMPS negative check ($label): certificate verify failed, receiver got 0 bytes"
  }

  # 4d. Negative check 1: tls_verify=1 with NO ca_file (static OpenSSL has no CA at neutral openssldir).
  run_rtmps_negative "no-ca-file" 19106 19107 -tls_verify 1 -verifyhost localhost

  # 4e. Negative check 2: tls_verify=1 with a different untrusted CA.
  run_rtmps_negative "wrong-ca-file" 19112 19113 -tls_verify 1 -ca_file "$CERT_DIR/other-ca.crt" -verifyhost localhost

  # 4f. Negative check 3: trusted CA, but mismatched hostname (verifyhost=wrong.invalid vs SAN DNS:localhost).
  run_rtmps_negative "hostname-mismatch" 19109 19110 -tls_verify 1 -ca_file "$CERT_DIR/ca.crt" -verifyhost wrong.invalid

  # 4g. Negative check 4: omitting -tls_verify altogether MUST also fail (verifies FFmpeg 9.0.2 default tls_verify=1).
  run_rtmps_negative "default-verify-no-ca" 19114 19115 -verifyhost localhost

  # 4h. Enhanced RTMP (best-effort): encode short HEVC clip with hevc_videotoolbox over RTMP loopback.
  echo "== probing hevc_videotoolbox availability for Enhanced RTMP"
  if ! ff -y -i "$FIXTURE" -t 0.5 -an -c:v hevc_videotoolbox -b:v 400k -g 30 -bf 0 -f null - \
      > "$TMP/hevc-probe.log" 2>&1; then
    skip_reason=$(tail -n 5 "$TMP/hevc-probe.log" | tr '\n' ' ')
    echo "SKIP Enhanced RTMP (HEVC): hevc_videotoolbox unavailable on this host ($skip_reason)"
  else
    ER_PORT=19111
    OUT_HEVC_FLV="$TMP/rtmp-hevc-received.flv"

    echo "== running Enhanced RTMP (HEVC) loopback on 127.0.0.1:$ER_PORT"
    ff -y -listen 1 -timeout 10 -i "rtmp://127.0.0.1:$ER_PORT/live/hevc" \
      -c copy -f flv "$OUT_HEVC_FLV" > "$TMP/rtmp-hevc-rx.log" 2>&1 &
    hevc_rx_pid=$!

    sleep 1

    ff -re -i "$FIXTURE" \
      -c:v hevc_videotoolbox -b:v 400k -g 30 -bf 0 \
      -c:a copy \
      -rtmp_enhanced_codecs hvc1 \
      -f flv "rtmp://127.0.0.1:$ER_PORT/live/hevc" \
      > "$TMP/rtmp-hevc-tx.log" 2>&1 \
      || { echo "--- rtmp-hevc-tx.log ---"; cat "$TMP/rtmp-hevc-tx.log"; echo "--- rtmp-hevc-rx.log ---"; cat "$TMP/rtmp-hevc-rx.log"; stop_bg "$hevc_rx_pid"; fail "Enhanced RTMP (HEVC) publisher failed"; }

    wait "$hevc_rx_pid" \
      || { echo "--- rtmp-hevc-rx.log ---"; cat "$TMP/rtmp-hevc-rx.log"; fail "Enhanced RTMP (HEVC) listener exited non-zero"; }

    probe_media_file "$OUT_HEVC_FLV" hevc aac "$min_v" "$min_a" "Enhanced RTMP (HEVC) loopback"
  fi
fi

# -----------------------------------------------------------------------------
# 5. RTSP client pull (TCP interleaved / UDP) + Digest authentication.
# test/rtsp-server.py is a test-only stdlib server (DESCRIBE/SETUP/PLAY, RTP H.264 + AAC, RTCP BYE
# at the end); FFmpeg's own -rtsp_flags listen mode would only exercise the server side and needs an
# RTSP muxer, which the distributed build deliberately does not enable.
# Every pull uses the PRD 4.2A protocol whitelist and an explicit -f rtsp input format.
# -----------------------------------------------------------------------------
if has_group rtsp; then
  PYTHON_BIN=$(command -v python3 || true)
  [ -n "$PYTHON_BIN" ] || fail "python3 not found for test-only RTSP server"
  RTSP_SERVER="$ROOT/test/rtsp-server.py"
  [ -f "$RTSP_SERVER" ] || fail "missing $RTSP_SERVER"
  RTSP_WHITELIST="rtsp,rtp,tcp,udp,tls"

  # Ephemeral Digest credentials (random, never printed, deleted with $TMP on EXIT).
  RTSP_CRED_DIR="$TMP/rtsp-creds"
  mkdir -p "$RTSP_CRED_DIR"
  chmod 700 "$RTSP_CRED_DIR"
  RTSP_USER="smoke$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  RTSP_SECRET=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
  ( umask 077; printf '%s:%s\n' "$RTSP_USER" "$RTSP_SECRET" > "$RTSP_CRED_DIR/creds" )

  # Logs may contain the URL (ffmpeg prints its input URL, including userinfo): redact before printing.
  show_log() { echo "--- ${1##*/} ---"; sed "s/$RTSP_SECRET/***/g" "$1"; }

  start_rtsp_server() {
    local port=$1 events=$2
    shift 2
    local ready="$TMP/rtsp-$port.ready" i=0
    "$PYTHON_BIN" -I "$RTSP_SERVER" "$port" "$FIXTURE" "$ready" "$events" "$@" \
      > "$TMP/rtsp-$port-server.log" 2>&1 &
    rtsp_server_pid=$!
    while [ ! -f "$ready" ] && [ "$i" -lt 50 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -f "$ready" ] || { show_log "$TMP/rtsp-$port-server.log"; fail "RTSP test server on 127.0.0.1:$port did not become ready"; }
  }

  rtsp_pull() {
    local port=$1 transport=$2 userinfo=$3 out=$4 log=$5
    ff -y -protocol_whitelist "$RTSP_WHITELIST" -rtsp_transport "$transport" -timeout 5000000 \
      -f rtsp -i "rtsp://${userinfo}127.0.0.1:$port/live/smoke" -c copy -f mpegts "$out" > "$log" 2>&1
  }

  # run_rtsp_positive <label> <port> <tcp|udp> <userinfo> [creds-file]
  run_rtsp_positive() {
    local label=$1 port=$2 transport=$3 userinfo=$4
    shift 4
    local out="$TMP/rtsp-$port.ts" log="$TMP/rtsp-$port-client.log" events="$TMP/rtsp-$port.events"
    echo "== running RTSP pull ($label) on 127.0.0.1:$port"
    start_rtsp_server "$port" "$events" "$@"
    rtsp_pull "$port" "$transport" "$userinfo" "$out" "$log" \
      || { show_log "$log"; show_log "$TMP/rtsp-$port-server.log"; stop_bg "$rtsp_server_pid"; fail "RTSP pull failed ($label)"; }
    wait "$rtsp_server_pid" \
      || { show_log "$TMP/rtsp-$port-server.log"; fail "RTSP test server exited non-zero ($label)"; }
    cat "$events"
    grep -qx "transport=$transport track=0" "$events" && grep -qx "transport=$transport track=1" "$events" \
      || fail "RTSP ($label): server did not see $transport transport for both tracks"
    grep -qx 'bye' "$events" || fail "RTSP ($label): server did not finish the stream"
    probe_media_file "$out" h264 aac "$min_v" "$min_a" "RTSP $label"
  }

  # run_rtsp_negative <label> <port> <userinfo>: Digest-protected server MUST reject and send no media.
  run_rtsp_negative() {
    local label=$1 port=$2 userinfo=$3
    local out="$TMP/rtsp-$port.ts" log="$TMP/rtsp-$port-client.log" events="$TMP/rtsp-$port.events"
    echo "== verifying RTSP rejection ($label) on 127.0.0.1:$port"
    start_rtsp_server "$port" "$events" "$RTSP_CRED_DIR/creds"
    if rtsp_pull "$port" tcp "$userinfo" "$out" "$log"; then
      stop_bg "$rtsp_server_pid"
      fail "RTSP pull unexpectedly succeeded for negative case: $label"
    fi
    stop_bg "$rtsp_server_pid"
    grep -q '401 Unauthorized' "$log" \
      || { show_log "$log"; fail "RTSP negative case ($label) failed, but not with 401 Unauthorized"; }
    if grep -q '^auth=ok' "$events" || grep -q '^sent' "$events"; then
      cat "$events"
      fail "RTSP negative case ($label): server accepted credentials or sent media"
    fi
    [ ! -s "$out" ] || fail "RTSP negative case ($label): client wrote media"
    echo "ok   RTSP negative check ($label): 401 Unauthorized, no media sent"
  }

  run_rtsp_positive "TCP interleaved" 19121 tcp ""
  run_rtsp_positive "UDP" 19122 udp ""
  run_rtsp_positive "TCP + Digest auth" 19123 tcp "$RTSP_USER:$RTSP_SECRET@" "$RTSP_CRED_DIR/creds"
  grep -qx 'auth=ok method=PLAY' "$TMP/rtsp-19123.events" || fail "RTSP Digest: PLAY was not authenticated"
  run_rtsp_negative "wrong password" 19124 "$RTSP_USER:x$RTSP_SECRET@"
  run_rtsp_negative "no credentials" 19125 ""
fi

# -----------------------------------------------------------------------------
# 6. Import-group decoding: every committed fixture (test/make-fixtures.sh) must decode with no errors.
# ffprobe -count_frames runs the real decoders; `ffmpeg -f null` is not usable because it re-encodes
# to wrapped_avframe/pcm and this build intentionally has no such encoders.
# -----------------------------------------------------------------------------
if has_group import; then
  IMPORT_DIR="$ROOT/test/fixtures/import"
  decode_stream() {
    local file=$1 sel=$2 label=$3
    fp -v error -select_streams "$sel" -count_frames -show_entries stream=codec_name,nb_read_frames \
      -of default=noprint_wrappers=1 "$file" > "$TMP/import-probe.txt" 2> "$TMP/import-probe.err" \
      || { cat "$TMP/import-probe.err"; fail "import decode ($label): ffprobe failed"; }
    if [ -s "$TMP/import-probe.err" ]; then
      cat "$TMP/import-probe.err"
      fail "import decode ($label): decoder reported errors"
    fi
    decoded_codec=$(awk -F= '/^codec_name=/{print $2; exit}' "$TMP/import-probe.txt")
    decoded_frames=$(awk -F= '/^nb_read_frames=/{print $2; exit}' "$TMP/import-probe.txt")
  }

  # file | video codec | decoded video frames | audio codec | decoded audio frames ("-" = no such stream)
  import_cases=0
  while read -r file vcodec vframes acodec aframes; do
    [ -n "$file" ] || continue
    path="$IMPORT_DIR/$file"
    [ -f "$path" ] || fail "missing import fixture $path"
    result="ok   import decode $file:"
    if [ "$vcodec" != - ]; then
      decode_stream "$path" v:0 "$file video"
      [ "$decoded_codec" = "$vcodec" ] || fail "import decode ($file): video codec '$decoded_codec', expected '$vcodec'"
      [ "${decoded_frames:-0}" = "$vframes" ] || fail "import decode ($file): decoded ${decoded_frames:-0} video frames, expected $vframes"
      result="$result $vcodec ($decoded_frames frames)"
    fi
    if [ "$acodec" != - ]; then
      decode_stream "$path" a:0 "$file audio"
      [ "$decoded_codec" = "$acodec" ] || fail "import decode ($file): audio codec '$decoded_codec', expected '$acodec'"
      [ "${decoded_frames:-0}" = "$aframes" ] || fail "import decode ($file): decoded ${decoded_frames:-0} audio frames, expected $aframes"
      result="$result $acodec ($decoded_frames frames)"
    fi
    echo "$result"
    import_cases=$((import_cases + 1))
  done <<'CASES'
vp9-opus.webm      vp9        5 opus      26
vp8-vorbis.webm    vp8        5 vorbis    24
vp9-alpha.webm     vp9        5 -         -
av1-flac.mkv       av1        5 flac      24
mpeg4-eac3.mkv     mpeg4      5 eac3      16
wmv2-wmav2.wmv     wmv2       5 wmav2     11
wmav1.wma          -          - wmav1     11
flv1-mp3.flv       flv1       5 mp3       21
dnxhr-pcm.mxf      dnxhd      3 pcm_s24le 3
mpeg2-pcm.mxf      mpeg2video 5 pcm_s16le 5
prores.mxf         prores     5 -         -
qtrle-alpha.mov    qtrle      5 -         -
png-alpha.mov      png        5 -         -
msmpeg4v3-ac3.avi  msmpeg4v3  5 ac3       16
mjpeg-mp2.avi      mjpeg      5 mp2       21
rawvideo-pcm.avi   rawvideo   5 pcm_u8    25
CASES
  fixture_count=$(find "$IMPORT_DIR" -type f | wc -l | tr -d ' ')
  [ "$import_cases" = "$fixture_count" ] || fail "import fixtures ($fixture_count) and decode cases ($import_cases) differ"

  # Alpha must survive decoding: libvpx exposes the WebM alpha plane (FFmpeg's native vp9 decoder drops it).
  for spec in vp9-alpha.webm:yuva420p qtrle-alpha.mov:argb png-alpha.mov:rgba; do
    file=${spec%%:*}
    want=${spec#*:}
    got=$(fp -v error -select_streams v:0 -read_intervals '%+#1' -show_entries frame=pix_fmt \
      -of default=noprint_wrappers=1:nokey=1 "$IMPORT_DIR/$file" | head -n 1)
    [ "$got" = "$want" ] || fail "import decode ($file): decoded pixel format '$got', expected alpha format '$want'"
    echo "ok   import alpha $file: decoded as $got"
  done
fi

echo "PASS smoke"
