#!/usr/bin/env bash
# test-components.sh <staged-dir> <configure-txt>
# Regression tests for the exact component allowlist (scripts/components.allow + scripts/components.sh):
#   1. the real build passes both the configure check (via check-linkage.sh) and the runtime check;
#   2. one injected violation per category makes check-linkage.sh FAIL and names that category
#      (switch, protocol, muxer, demuxer, encoder, decoder, parser, bsf, filter, hwaccel, an unknown
#      --enable-<category>= list, and a missing explicit component);
#   3. one extra and one missing runtime component per runtime category makes the runtime comparison FAIL.
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "Usage: $0 <staged-dir> <configure-txt>" >&2
  exit 2
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
STAGE_DIR=$1
CONF_TXT=$2
# shellcheck source=../versions.env
. "$ROOT/versions.env"
# shellcheck source=components.sh
. "$ROOT/scripts/components.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ffmpeg-live-components.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

"$ROOT/scripts/check-linkage.sh" "$STAGE_DIR" "$CONF_TXT" > "$TMP/baseline.log" 2>&1 \
  || { cat "$TMP/baseline.log"; fail "check-linkage.sh fails on the unmodified configure.txt"; }
check_runtime_components "$STAGE_DIR/bin/ffmpeg" || fail "runtime components differ on the unmodified build"
echo "ok   baseline: configure.txt and registered components match the allowlist"

# expect_configure_fail <label> <expected message fragment> <sed expression applied to configure.txt>
expect_configure_fail() {
  local label=$1 fragment=$2 expr=$3 conf="$TMP/configure-$1.txt"
  sed "$expr" "$CONF_TXT" > "$conf"
  cmp -s "$conf" "$CONF_TXT" && fail "injection '$label' did not change configure.txt"
  if "$ROOT/scripts/check-linkage.sh" "$STAGE_DIR" "$conf" > "$TMP/$label.log" 2>&1; then
    fail "check-linkage.sh passed with injected $label violation"
  fi
  grep -Fq "$fragment" "$TMP/$label.log" \
    || { cat "$TMP/$label.log"; fail "check-linkage.sh failed for $label, but not with '$fragment'"; }
  echo "ok   configure $label violation rejected"
}

append() { echo "s|\$| $1|"; }
expect_configure_fail switch   "configure switch): unexpected [libx264]"          "$(append --enable-libx264)"
expect_configure_fail protocol "configure protocol): unexpected [http]"           "$(append --enable-protocol=http)"
expect_configure_fail muxer    "configure muxer): unexpected [mov]"               "$(append --enable-muxer=mov)"
expect_configure_fail demuxer  "configure demuxer): unexpected [hls]"             "$(append --enable-demuxer=hls)"
expect_configure_fail encoder  "configure encoder): unexpected [libvpx_vp9]"      "$(append --enable-encoder=libvpx_vp9)"
expect_configure_fail decoder  "configure decoder): unexpected [vp8]"             "$(append --enable-decoder=vp8)"
expect_configure_fail parser   "configure parser): unexpected [h261]"             "$(append --enable-parser=h261)"
expect_configure_fail bsf      "configure bsf): unexpected [foo]"                 "$(append --enable-bsf=foo)"
expect_configure_fail filter   "configure filter): unexpected [scale]"            "$(append --enable-filter=scale)"
expect_configure_fail hwaccel  "configure hwaccel): unexpected [vp9_videotoolbox]" "$(append --enable-hwaccel=vp9_videotoolbox)"
expect_configure_fail category "unexpected --enable-<category>= lists: indev"     "$(append --enable-indev=avfoundation)"
expect_configure_fail missing  "configure switch): unexpected [] missing [libdav1d]" 's| --enable-libdav1d||'

# Runtime side: the same comparison smoke.sh uses, fed the real registered list plus/minus one name.
for cat in $RUNTIME_CATEGORIES; do
  got=$(runtime_components "$STAGE_DIR/bin/ffmpeg" "$cat")
  allowed=$(allowed_components "$cat" all)
  if compare_component_sets "runtime $cat" "$allowed" "$(printf '%s\nqhd_injected_%s\n' "$got" "$cat")" 2> "$TMP/rt.log"; then
    fail "runtime $cat comparison passed with an extra component"
  fi
  grep -Fq "unexpected [qhd_injected_$cat]" "$TMP/rt.log" || { cat "$TMP/rt.log"; fail "runtime $cat: wrong message"; }
  drop=$(printf '%s\n' "$got" | head -n 1)
  if compare_component_sets "runtime $cat" "$allowed" "$(printf '%s\n' "$got" | sed 1d)" 2> "$TMP/rt.log"; then
    fail "runtime $cat comparison passed with $drop missing"
  fi
  grep -Fq "missing [$drop]" "$TMP/rt.log" || { cat "$TMP/rt.log"; fail "runtime $cat: wrong message"; }
  echo "ok   runtime $cat extra/missing component rejected"
done

echo "PASS test-components"
