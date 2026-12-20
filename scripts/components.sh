# shellcheck shell=bash
# Exact FFmpeg component allowlist checks shared by scripts/check-linkage.sh, scripts/smoke.sh and
# scripts/test-components.sh. Sourced, not run. Requires ROOT plus ENABLED_GROUPS and LICENSE_MODE
# (from versions.env). The allowed sets live only in scripts/components.allow.

COMPONENT_CATEGORIES="switch protocol muxer demuxer encoder decoder parser bsf filter hwaccel"
# Categories the ffmpeg CLI can list at runtime (parser, hwaccel and switch are checked via -buildconf).
RUNTIME_CATEGORIES="protocol muxer demuxer encoder decoder bsf filter"

# allowed_components <category> <explicit|all>: sorted unique configure names for the enabled groups.
allowed_components() {
  awk -v cat="$1" -v scope="$2" -v groups=" $ENABLED_GROUPS license-$LICENSE_MODE " '
    /^[[:space:]]*(#|$)/ { next }
    index(groups, " " $1 " ") && $2 == cat && (scope == "all" || $3 == "explicit") {
      for (i = 4; i <= NF; i++) print $i
    }
  ' "$ROOT/scripts/components.allow" | LC_ALL=C sort -u
}

# configure_components <configure-txt> <category>: names enabled by --enable-<category>=... (configure.txt
# quotes multi-value lists as --enable-x='a,b'), or bare --enable-<name> switches for category "switch".
configure_components() {
  if [ "$2" = switch ]; then
    tr ' ' '\n' < "$1" | sed -n "s/^'\{0,1\}--enable-\([a-z0-9_]*\)'\{0,1\}$/\1/p"
  else
    tr ' ' '\n' < "$1" | sed -n "s/^--enable-$2='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" | tr ',' '\n'
  fi | sed '/^$/d' | LC_ALL=C sort -u
}

# compare_component_sets <label> <expected> <got>: exact set comparison; prints the difference and
# returns 1 on any unexpected or missing name.
compare_component_sets() {
  local label=$1 expected got extra missing
  expected=$(printf '%s\n' "$2" | sed '/^$/d' | LC_ALL=C sort -u)
  got=$(printf '%s\n' "$3" | sed '/^$/d' | LC_ALL=C sort -u)
  extra=$(LC_ALL=C comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$got") | sed '/^$/d' | tr '\n' ' ')
  missing=$(LC_ALL=C comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$got") | sed '/^$/d' | tr '\n' ' ')
  if [ -n "$extra$missing" ]; then
    echo "component allowlist mismatch ($label): unexpected [${extra% }] missing [${missing% }]" >&2
    return 1
  fi
}

# check_configure_components <configure-txt>: every explicit --enable-* request must match
# scripts/components.allow exactly, and no other --enable-<category>= list may appear.
check_configure_components() {
  local conf=$1 cat unknown rc=0
  [ -n "$(configure_components "$conf" encoder)" ] || { echo "no --enable-encoder= entries parsed from $conf" >&2; return 1; }
  unknown=$(tr ' ' '\n' < "$conf" | sed -n "s/^'\{0,1\}--enable-\([a-z_]*\)=.*/\1/p" | LC_ALL=C sort -u |
    grep -vxF -f <(printf '%s\n' $COMPONENT_CATEGORIES) | tr '\n' ' ')
  if [ -n "$unknown" ]; then
    echo "component allowlist mismatch (configure): unexpected --enable-<category>= lists: ${unknown% }" >&2
    rc=1
  fi
  for cat in $COMPONENT_CATEGORIES; do
    compare_component_sets "configure $cat" "$(allowed_components "$cat" explicit)" \
      "$(configure_components "$conf" "$cat")" || rc=1
  done
  return "$rc"
}

# runtime_components <ffmpeg> <category>: components registered in the built binary, mapped to configure names.
runtime_components() {
  local ff=$1 cat=$2
  case "$cat" in
    protocol)
      "$ff" -hide_banner -protocols | awk '/^Input:|^Output:/ { f = 1; next } f && NF { print $1 }' |
        sed 's/^srt$/libsrt/'
      ;;
    bsf)
      "$ff" -hide_banner -bsfs | awk 'f && NF { print $1 } /^Bitstream filters:/ { f = 1 }'
      ;;
    muxer|demuxer|encoder|decoder|filter)
      "$ff" -hide_banner "-${cat}s" | awk 'f && NF { print $2 } /^ *-+$/ { f = 1 }' |
        sed -e 's/,.*//' -e 's/^libvpx$/libvpx_vp8/' -e 's/^libvpx-vp9$/libvpx_vp9/' \
            -e "$( [ "$cat" = decoder ] && echo 's/^msmpeg4$/msmpeg4v3/' || echo 's/^$//' )"
      ;;
  esac | sed '/^$/d' | LC_ALL=C sort -u
}

# check_runtime_components <ffmpeg>: what the binary registers must equal explicit + auto allowed names.
check_runtime_components() {
  local ff=$1 cat got rc=0
  for cat in $RUNTIME_CATEGORIES; do
    got=$(runtime_components "$ff" "$cat")
    [ -n "$got" ] || { echo "could not list runtime ${cat}s from $ff" >&2; rc=1; continue; }
    compare_component_sets "runtime $cat" "$(allowed_components "$cat" all)" "$got" || rc=1
  done
  return "$rc"
}
