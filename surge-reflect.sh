#!/usr/bin/env bash
# Surge loopback external reflector via Tailscale
#
# Reflects traffic destined for 10.7.0.1 (the loopback address used by
# SideStore and similar tools) back to one or more iOS devices, via an
# always-on Linux host on the same tailnet. Replaces Surge [IP Rewrite]
# reflect (removed in Surge iOS 6.2.0 / Mac 6.13.0) and LocalDevVPN.
#
# Usage:
#   IOS_IP=100.x.x.x ./surge-reflect.sh                  # single device
#   IOS_IP=100.x.x.1,100.x.x.2 ./surge-reflect.sh        # multiple devices
#   sudo ./surge-reflect.sh remove                       # tear down + restore routes
#   sudo ./surge-reflect.sh status                       # read-only status & counters
#
# IOS_IP is one or more comma-separated iOS Tailscale IPv4 addresses
# (Surge's embedded Tailscale policy). Run apply/remove/status as root.
# Requires: tailscale, nftables, and python3 or jq.
set -euo pipefail

REFLECT_IP="10.7.0.1"
NFT_TABLE="surge_reflect"
IPT_COMMENT="surge-reflect"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-surge-reflect.conf}"
SERVICE_FILE="${SERVICE_FILE:-/etc/systemd/system/surge-reflect.service}"
LOCK_FILE="${LOCK_FILE:-/run/surge-reflect.lock}"
STATE_FILE="${STATE_FILE:-/var/lib/surge-reflect/state}"
TAILSCALE_WAIT_SECS="${TAILSCALE_WAIT_SECS:-15}"
ENABLE_UDP_GRO="${ENABLE_UDP_GRO:-1}"
ALLOW_PRIMARY_ROUTES_FALLBACK="${ALLOW_PRIMARY_ROUTES_FALLBACK:-0}"

# Validate a strict canonical IPv4 address (no octal / leading zeros).
validate_ipv4() {
  local ip="$1"
  local o1 o2 o3 o4 oct
  if [[ ! "${ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi
  o1="${BASH_REMATCH[1]}"
  o2="${BASH_REMATCH[2]}"
  o3="${BASH_REMATCH[3]}"
  o4="${BASH_REMATCH[4]}"
  for oct in "${o1}" "${o2}" "${o3}" "${o4}"; do
    [[ "${oct}" =~ ^0[0-9] ]] && return 1
    (( 10#${oct} <= 255 )) || return 1
  done
  return 0
}

validate_ios_ip() {
  local ip="$1"
  validate_ipv4 "${ip}" || return 1
  if [[ "${ip}" == "${REFLECT_IP}" || "${ip}" == "0.0.0.0" || "${ip}" == 127.* ]]; then
    return 1
  fi
  return 0
}

is_tailscale_cgnat() {
  local ip="$1"
  local o1 o2
  IFS='.' read -r o1 o2 _ _ <<< "${ip}"
  (( 10#${o1} == 100 && 10#${o2} >= 64 && 10#${o2} <= 127 ))
}

warn_if_non_cgnat() {
  local ip="$1"
  if ! is_tailscale_cgnat "${ip}"; then
    echo "WARNING: IOS_IP '${ip}' is outside Tailscale's default 100.64.0.0/10 range (ignore if using custom Headscale prefixes)." >&2
  fi
}

validate_iface() {
  local iface="$1"
  [[ -n "${iface}" && "${iface}" =~ ^[a-zA-Z0-9_.-]+$ ]]
}

# Parse comma-separated IOS_IP into validated, deduplicated lines.
parse_ios_ips() {
  local raw="$1"
  local item trimmed existing
  local -a parsed=()
  local -a result=()
  local dup=0

  [[ -n "${raw}" && "${raw}" != *, && "${raw}" != ,* && "${raw}" != *,,* ]] || return 1
  IFS=',' read -r -a parsed <<< "${raw}"
  for item in "${parsed[@]}"; do
    trimmed="${item#"${item%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    if ! validate_ios_ip "${trimmed}"; then
      return 1
    fi
    dup=0
    if (( ${#result[@]} > 0 )); then
      for existing in "${result[@]}"; do
        if [[ "${existing}" == "${trimmed}" ]]; then
          dup=1
          break
        fi
      done
    fi
    if (( dup == 0 )); then
      result+=("${trimmed}")
    fi
  done

  (( ${#result[@]} > 0 )) || return 1
  printf '%s\n' "${result[@]}"
}

require_cmd() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
}

require_json_parser() {
  if ! command -v python3 >/dev/null 2>&1 && ! command -v jq >/dev/null 2>&1; then
    echo "Missing required JSON parser: install python3 or jq." >&2
    exit 1
  fi
}

require_root() {
  if [[ "${SKIP_ROOT_CHECK:-0}" != "1" && "${EUID}" -ne 0 ]]; then
    echo "Please run as root (e.g. sudo $0 $*)." >&2
    exit 1
  fi
}

# Extract string items from a JSON array field (top-level or under "Self").
# Requires python3 or jq; fails loudly on malformed JSON instead of guessing.
extract_routes_json() {
  local json="$1"
  local field="$2"
  local scope="$3"          # "top" or "self"
  local exclude="${4:-}"
  local filter_defaults="${5:-0}"

  [[ -n "${json}" ]] || return 0

  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "${json}" | python3 -c '
import json, sys
field, scope, exclude, filter_def = sys.argv[1:5]
try:
    data = json.load(sys.stdin)
    if not isinstance(data, dict):
        sys.exit(1)
    obj = data.get("Self") if scope == "self" else data
    if obj is None:
        obj = {}
    if not isinstance(obj, dict):
        sys.exit(1)
    routes = obj.get(field)
    if routes is None:
        routes = []
    if not isinstance(routes, list):
        sys.exit(1)
    for r in routes:
        if not isinstance(r, str):
            sys.exit(1)
except Exception:
    sys.exit(1)
skip = {"0.0.0.0/0", "::/0"} if filter_def == "1" else set()
for r in routes:
    if r and r != exclude and r not in skip:
        print(r)
' "${field}" "${scope}" "${exclude}" "${filter_defaults}"
    return $?
  fi

  if command -v jq >/dev/null 2>&1; then
    local jq_expr jq_out
    if [[ "${scope}" == "self" ]]; then
      jq_expr="if type != \"object\" then error else (.Self // {}) | if type != \"object\" then error else (.${field} // []) | if type != \"array\" then error else .[] | if type != \"string\" then error else . end end end end"
    else
      jq_expr="if type != \"object\" then error else (.${field} // []) | if type != \"array\" then error else .[] | if type != \"string\" then error else . end end end"
    fi
    jq_out="$(printf '%s\n' "${json}" | jq -r "${jq_expr}" 2>/dev/null)" || return 1
    if [[ -n "${jq_out}" ]]; then
      printf '%s\n' "${jq_out}" | awk -v ex="${exclude}" -v fd="${filter_defaults}" '
        NF && $0 != ex && (fd != "1" || ($0 != "0.0.0.0/0" && $0 != "::/0")) { print }
      '
    fi
    return 0
  fi

  echo "Missing required JSON parser: install python3 or jq." >&2
  return 1
}

# Read currently approved PrimaryRoutes from tailscale status JSON.
read_primary_routes() {
  local exclude="${1:-}"
  local json
  json="$(tailscale status --self --json 2>/dev/null)" || return 1
  [[ -n "${json}" ]] || return 1
  extract_routes_json "${json}" "PrimaryRoutes" "self" "${exclude}" "1"
}

# Read currently advertised subnet routes from local Tailscale prefs so
# pending or HA routes are never dropped, while excluding exit-node default
# routes (0.0.0.0/0, ::/0). Fails closed whenever `debug prefs` fails, returns
# empty output, or has malformed JSON so transient IPC issues never overwrite
# pending/HA routes with an incomplete PrimaryRoutes list. Set
# ALLOW_PRIMARY_ROUTES_FALLBACK=1 only on legacy Tailscale lacking debug prefs.
read_advertised_routes() {
  local exclude="${1:-}"
  local prefs_json=""
  if prefs_json="$(tailscale debug prefs 2>/dev/null)" && [[ -n "${prefs_json}" ]]; then
    extract_routes_json "${prefs_json}" "AdvertiseRoutes" "top" "${exclude}" "1"
    return $?
  fi
  if [[ "${ALLOW_PRIMARY_ROUTES_FALLBACK}" == "1" ]]; then
    read_primary_routes "${exclude}"
    return $?
  fi
  echo "Failed to read local Tailscale prefs via 'tailscale debug prefs'; aborting to avoid clobbering pending/HA routes (set ALLOW_PRIMARY_ROUTES_FALLBACK=1 only for legacy Tailscale)." >&2
  return 1
}

join_routes() {
  local out="" r existing dup
  local -a seen=()
  for r in "$@"; do
    [[ -n "${r}" ]] || continue
    dup=0
    if (( ${#seen[@]} > 0 )); then
      for existing in "${seen[@]}"; do
        if [[ "${existing}" == "${r}" ]]; then
          dup=1
          break
        fi
      done
    fi
    if (( dup == 0 )); then
      seen+=("${r}")
      out="${out:+${out},}${r}"
    fi
  done
  printf '%s\n' "${out}"
}

detect_ios_ip() {
  local raw=""
  if [[ -n "${IOS_IP:-}" ]]; then
    printf '%s\n' "${IOS_IP}"
    return 0
  fi
  if [[ -r "${SERVICE_FILE}" ]]; then
    raw="$(awk '/^Environment=/{sub(/^Environment=/,""); gsub(/^"|"$/,""); if(sub(/^IOS_IP=/,"")){print; exit}}' "${SERVICE_FILE}" || true)"
    printf '%s\n' "${raw}"
  fi
}

detect_ts_iface() {
  local host_ip="${1:-}"
  local detected=""
  if [[ -n "${TS_IFACE:-}" ]]; then
    if validate_iface "${TS_IFACE}"; then
      printf '%s\n' "${TS_IFACE}"
      return 0
    fi
    echo "Invalid TS_IFACE: '${TS_IFACE}'" >&2
    exit 1
  fi
  if [[ -n "${host_ip}" ]] && command -v ip >/dev/null 2>&1; then
    detected="$(ip -o -4 addr show to "${host_ip}/32" 2>/dev/null | awk '{print $2; exit}' || true)"
    if [[ -n "${detected}" ]] && validate_iface "${detected}"; then
      printf '%s\n' "${detected}"
      return 0
    fi
  fi
  printf '%s\n' "tailscale0"
}

detect_default_netdev() {
  local dev=""
  if ! command -v ip >/dev/null 2>&1; then
    return 0
  fi
  dev="$(ip -o route get 1.1.1.1 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
  if [[ -z "${dev}" ]]; then
    dev="$(ip -o -6 route get 2606:4700:4700::1111 2>/dev/null \
      | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
  fi
  printf '%s\n' "${dev}"
}

read_ip_forward() {
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown
  elif [[ -r /proc/sys/net/ipv4/ip_forward ]]; then
    cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown
  else
    echo unknown
  fi
}

enable_ip_forward() {
  mkdir -p "$(dirname "${SYSCTL_FILE}")"
  printf 'net.ipv4.ip_forward = 1\n' > "${SYSCTL_FILE}"
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
  elif [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
    printf '1\n' > /proc/sys/net/ipv4/ip_forward
  else
    echo "Cannot enable net.ipv4.ip_forward (missing sysctl and unwritable /proc/sys/net/ipv4/ip_forward)." >&2
    exit 1
  fi
}

apply_udp_gro() {
  [[ "${ENABLE_UDP_GRO}" == "1" ]] || return 0
  if ! command -v ethtool >/dev/null 2>&1; then
    echo "INFO: ethtool not installed; skipping UDP GRO forwarding offload." >&2
    return 0
  fi
  local dev
  dev="$(detect_default_netdev)"
  [[ -n "${dev}" ]] || return 0
  ethtool -K "${dev}" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
}

wait_for_host_ip() {
  local ip_val="" i
  local max_tries="${TAILSCALE_WAIT_SECS}"
  [[ "${max_tries}" =~ ^[0-9]+$ ]] && (( max_tries >= 1 )) || max_tries=1
  for (( i = 1; i <= max_tries; i++ )); do
    ip_val="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
    if [[ -n "${ip_val}" ]] && validate_ipv4 "${ip_val}"; then
      printf '%s\n' "${ip_val}"
      return 0
    fi
    (( i < max_tries )) && sleep 1
  done
  return 1
}

acquire_lock() {
  if command -v flock >/dev/null 2>&1; then
    mkdir -p "$(dirname "${LOCK_FILE}")" 2>/dev/null || true
    exec 9>"${LOCK_FILE}"
    if ! flock -w 10 9; then
      echo "Failed to acquire lock (${LOCK_FILE}); another surge-reflect instance is running." >&2
      exit 1
    fi
  fi
}

iface_exists() {
  local iface="$1"
  if ! command -v ip >/dev/null 2>&1; then
    return 0
  fi
  ip link show dev "${iface}" >/dev/null 2>&1
}

in_array() {
  local needle="$1"
  shift
  local item
  for item in "$@"; do
    [[ "${item}" == "${needle}" ]] && return 0
  done
  return 1
}

STATE_PENDING_ROUTE=""
STATE_IPT_RULES=()

read_state_file() {
  STATE_PENDING_ROUTE=""
  STATE_IPT_RULES=()
  [[ -r "${STATE_FILE}" ]] || return 0

  local line key val chain iface ip
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -n "${line}" && "${line}" != \#* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    case "${key}" in
      PENDING_ROUTE_REMOVE)
        if [[ "${val}" == "${REFLECT_IP}/32" ]]; then
          STATE_PENDING_ROUTE="${val}"
        fi
        ;;
      IPT_RULE)
        IFS='|' read -r chain iface ip <<< "${val}"
        if [[ ( "${chain}" == "DOCKER-USER" || "${chain}" == "FORWARD" ) ]] \
          && validate_iface "${iface}" && validate_ipv4 "${ip}"; then
          if (( ${#STATE_IPT_RULES[@]} == 0 )) || ! in_array "${val}" "${STATE_IPT_RULES[@]}"; then
            STATE_IPT_RULES+=("${val}")
          fi
        fi
        ;;
      *)
        ;;
    esac
  done < "${STATE_FILE}"
}

write_pending_route_state() {
  local pending_route="$1"
  local dir tmp_state
  dir="$(dirname "${STATE_FILE}")"
  mkdir -p "${dir}"
  tmp_state="$(mktemp "${dir}/.surge-reflect.state.XXXXXX")"
  if {
    printf '# Managed by surge-reflect.sh\n'
    printf 'PENDING_ROUTE_REMOVE=%s\n' "${pending_route}"
  } > "${tmp_state}"; then
    chmod 0644 "${tmp_state}"
    mv -f "${tmp_state}" "${STATE_FILE}"
  else
    rm -f "${tmp_state}"
    return 1
  fi
}

remove_state_file() {
  rm -f "${STATE_FILE}"
  local state_dir
  state_dir="$(dirname "${STATE_FILE}")"
  if [[ "${state_dir}" == */surge-reflect ]]; then
    rmdir "${state_dir}" 2>/dev/null || true
  fi
}

# List iptables hairpin rules owned by this script (tagged with IPT_COMMENT)
# as "chain|iface|ip" lines. Kernel comments remain authoritative even after SIGKILL.
list_commented_ipt_rules() {
  command -v iptables >/dev/null 2>&1 || return 0
  local chain rules
  for chain in DOCKER-USER FORWARD; do
    rules="$(iptables -S "${chain}" 2>/dev/null || true)"
    [[ -n "${rules}" ]] || continue
    awk -v ch="${chain}" -v tag="${IPT_COMMENT}" '
      $1 == "-A" && $2 == ch {
        in_if = ""; out_if = ""; src = ""; dst = ""; cmt = ""; tgt = ""
        for (i = 3; i <= NF; i++) {
          if ($i == "-i" && i < NF) { in_if = $(++i) }
          else if ($i == "-o" && i < NF) { out_if = $(++i) }
          else if ($i == "-s" && i < NF) { src = $(++i) }
          else if ($i == "-d" && i < NF) { dst = $(++i) }
          else if ($i == "--comment" && i < NF) { cmt = $(++i) }
          else if ($i == "-j" && i < NF) { tgt = $(++i) }
        }
        gsub(/^"|"$/, "", cmt)
        sub(/\/32$/, "", src)
        sub(/\/32$/, "", dst)
        if (cmt == tag && tgt == "ACCEPT" && in_if != "" && in_if == out_if && src != "" && src == dst) {
          print ch "|" in_if "|" src
        }
      }
    ' <<< "${rules}"
  done
}

delete_ipt_rule_spec() {
  local spec="$1"
  local mode="${2:-all}"          # "all" or "once"
  local style="${3:-commented}"   # "commented" or "legacy"
  local chain iface ip
  IFS='|' read -r chain iface ip <<< "${spec}"
  [[ "${chain}" == "DOCKER-USER" || "${chain}" == "FORWARD" ]] || return 0
  validate_iface "${iface}" || return 0
  validate_ipv4 "${ip}" || return 0
  command -v iptables >/dev/null 2>&1 || return 0

  if [[ "${style}" == "commented" ]]; then
    if [[ "${mode}" == "once" ]]; then
      iptables -D "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -m comment --comment "${IPT_COMMENT}" -j ACCEPT 2>/dev/null || true
      return 0
    fi
    while iptables -C "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -m comment --comment "${IPT_COMMENT}" -j ACCEPT 2>/dev/null; do
      iptables -D "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -m comment --comment "${IPT_COMMENT}" -j ACCEPT 2>/dev/null || break
    done
    return 0
  fi

  if [[ "${mode}" == "once" ]]; then
    iptables -D "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -j ACCEPT 2>/dev/null || true
    return 0
  fi
  while iptables -C "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -j ACCEPT 2>/dev/null; do
    iptables -D "${chain}" -i "${iface}" -o "${iface}" -s "${ip}" -d "${ip}" -j ACCEPT 2>/dev/null || break
  done
}

STEP_IP_FWD=0
NFT_HAD_TABLE=0
NFT_MUTATED=0
PREV_NFT_DUMP=""
NEW_ADDED_IPT=()

rollback_apply() {
  local failed_step="$1"
  local rule reverted_ipt=0

  echo "ERROR: apply failed during ${failed_step}; rolling back resources created by this run." >&2

  if (( ${#NEW_ADDED_IPT[@]} > 0 )); then
    for rule in "${NEW_ADDED_IPT[@]}"; do
      delete_ipt_rule_spec "${rule}" "once"
      reverted_ipt=$(( reverted_ipt + 1 ))
    done
    echo "ROLLBACK: removed ${reverted_ipt} newly inserted iptables hairpin rule(s)." >&2
  fi

  if (( NFT_MUTATED == 1 )); then
    if (( NFT_HAD_TABLE == 1 )) && [[ -n "${PREV_NFT_DUMP}" ]]; then
      if {
        printf 'add table ip %s\n' "${NFT_TABLE}"
        printf 'flush table ip %s\n' "${NFT_TABLE}"
        printf '%s\n' "${PREV_NFT_DUMP}"
      } | nft -f - 2>/dev/null; then
        echo "ROLLBACK: restored previous nftables table ip ${NFT_TABLE}." >&2
      else
        echo "WARNING: failed to restore previous nftables table ip ${NFT_TABLE}." >&2
      fi
    else
      nft delete table ip "${NFT_TABLE}" 2>/dev/null || true
      echo "ROLLBACK: deleted newly created nftables table ip ${NFT_TABLE}." >&2
    fi
  fi

  if (( STEP_IP_FWD == 1 )); then
    echo "NOTE: net.ipv4.ip_forward (and ${SYSCTL_FILE}) was intentionally preserved to avoid disrupting other services." >&2
  fi
}

show_status() {
  local host_ip ios_ip_val ts_iface ts_iface_note="" ip_fwd dev gro_state route_label="PENDING APPROVAL" r
  local is_root=1
  local -a routes=()
  require_cmd tailscale
  require_cmd nft
  require_json_parser

  if [[ "${SKIP_ROOT_CHECK:-0}" != "1" && "${EUID}" -ne 0 ]]; then
    is_root=0
  fi

  host_ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  ios_ip_val="$(detect_ios_ip || true)"
  ts_iface="$(detect_ts_iface "${host_ip}")"
  if ! iface_exists "${ts_iface}"; then
    ts_iface_note=" (missing)"
  fi
  ip_fwd="$(read_ip_forward)"
  mapfile -t routes < <(read_primary_routes 2>/dev/null || true)
  if (( ${#routes[@]} > 0 )); then
    for r in "${routes[@]}"; do
      if [[ "${r}" == "${REFLECT_IP}/32" ]]; then
        route_label="APPROVED"
        break
      fi
    done
  fi

  dev="$(detect_default_netdev)"
  gro_state="n/a"
  if [[ -n "${dev}" ]] && command -v ethtool >/dev/null 2>&1; then
    gro_state="$(ethtool -k "${dev}" 2>/dev/null | awk '/rx-udp-gro-forwarding:/{print $2; exit}' || true)"
    gro_state="${gro_state:-unknown} (${dev})"
  fi

  echo "=== Surge Tailscale Reflector Status ==="
  if (( is_root == 0 )); then
    echo "WARNING: run with sudo/root to inspect nftables counters and iptables FORWARD rules."
  fi
  echo "Reflector IP : ${host_ip:-<offline>}"
  echo "TS Interface : ${ts_iface}${ts_iface_note}"
  echo "iOS IP(s)    : ${ios_ip_val:-<unset>}"
  echo "Reflect IP   : ${REFLECT_IP}/32"
  echo "Route Status : ${route_label}"
  echo "IPv4 Forward : ${ip_fwd}"
  echo "UDP GRO Fwd  : ${gro_state}"
  read_state_file
  if [[ -n "${STATE_PENDING_ROUTE}" ]]; then
    echo "Pending Clean: route ${STATE_PENDING_ROUTE} (tailscaled was offline during remove)"
  fi
  echo "--- PrimaryRoutes (approved) ---"
  if (( ${#routes[@]} > 0 )); then
    printf '  - %s\n' "${routes[@]}"
  else
    echo "  (none)"
  fi
  echo "--- nftables table ip ${NFT_TABLE} ---"
  if (( is_root == 0 )); then
    echo "(requires root: run with sudo)"
  else
    nft list table ip "${NFT_TABLE}" 2>/dev/null || echo "(table not loaded)"
    local nft_ruleset
    nft_ruleset="$(nft list ruleset 2>/dev/null || true)"
    if grep -Eq 'hook forward .*policy drop' <<< "${nft_ruleset}"; then
      echo "NOTE: detected an nftables forward chain with 'policy drop' (ensure ${ts_iface} hairpin is allowed if return traffic stalls)."
    fi
  fi
  if command -v iptables >/dev/null 2>&1; then
    echo "--- iptables FORWARD policy ---"
    if (( is_root == 0 )); then
      echo "(requires root: run with sudo)"
    else
      iptables -S FORWARD 2>/dev/null | head -n 5 || true
      if iptables -S DOCKER-USER >/dev/null 2>&1; then
        echo "--- iptables DOCKER-USER ---"
        iptables -S DOCKER-USER 2>/dev/null | head -n 5 || true
      fi
    fi
  fi
  if (( is_root == 1 )) && command -v conntrack >/dev/null 2>&1; then
    local ct_out ct_count="0"
    if ct_out="$(conntrack -L -d "${REFLECT_IP}" 2>/dev/null)"; then
      if [[ -n "${ct_out}" ]]; then
        ct_count="$(printf '%s\n' "${ct_out}" | wc -l | tr -d ' ')"
      fi
    else
      ct_count="unavailable"
    fi
    echo "--- conntrack active flows (${REFLECT_IP}) ---"
    echo "Active flows : ${ct_count}"
  fi
}

if (( $# > 1 )); then
  echo "Usage: IOS_IP=100.x.x.x[,100.x.x.y] $0 [apply|remove|status]" >&2
  exit 1
fi

MODE="${1:-apply}"

if [[ "${MODE}" == "status" ]]; then
  show_status
  exit 0
fi

if [[ "${MODE}" != "apply" && "${MODE}" != "remove" ]]; then
  echo "Usage: IOS_IP=100.x.x.x[,100.x.x.y] $0 [apply|remove|status]" >&2
  exit 1
fi

require_root "${MODE}"
require_cmd tailscale
require_cmd nft
require_json_parser
acquire_lock

if [[ "${MODE}" == "remove" ]]; then
  read_state_file
  HOST_IP_NOW="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  if nft list table ip "${NFT_TABLE}" >/dev/null 2>&1; then
    if ! nft delete table ip "${NFT_TABLE}" 2>/dev/null; then
      echo "WARNING: failed to delete nftables table ip ${NFT_TABLE}." >&2
    fi
  fi
  # Always remove all iptables rules tagged with IPT_COMMENT (works without IOS_IP,
  # after SIGKILL, or when STATE_FILE is missing, and never touches untagged user rules).
  mapfile -t COMMENTED_IPT < <(list_commented_ipt_rules)
  if (( ${#COMMENTED_IPT[@]} > 0 )); then
    for rule in "${COMMENTED_IPT[@]}"; do
      delete_ipt_rule_spec "${rule}" "all" "commented"
    done
  fi
  # Clean up any legacy uncommented rules recorded by pre-v1.3.1 state files.
  if (( ${#STATE_IPT_RULES[@]} > 0 )); then
    for rule in "${STATE_IPT_RULES[@]}"; do
      delete_ipt_rule_spec "${rule}" "all" "legacy"
    done
  fi
  if [[ -n "${HOST_IP_NOW}" ]]; then
    BASE_ROUTES_RAW="$(read_advertised_routes "${REFLECT_IP}/32")" || {
      echo "Failed to parse existing Tailscale routes; skipped route update to avoid clobbering routes." >&2
      write_pending_route_state "${REFLECT_IP}/32"
      exit 1
    }
    base=()
    if [[ -n "${BASE_ROUTES_RAW}" ]]; then
      mapfile -t base <<< "${BASE_ROUTES_RAW}"
    fi
    if (( ${#base[@]} > 0 )); then
      RESTORE_ROUTES="$(join_routes "${base[@]}")"
    else
      RESTORE_ROUTES=""
    fi
    if ! tailscale set --advertise-routes="${RESTORE_ROUTES}"; then
      write_pending_route_state "${REFLECT_IP}/32"
      echo "WARNING: removed local rules, but failed to withdraw ${REFLECT_IP}/32 via tailscale set; retained pending cleanup marker at ${STATE_FILE}." >&2
      exit 1
    fi
    remove_state_file
    echo "Removed ${NFT_TABLE} rules and ${REFLECT_IP}/32 advertisement."
  else
    write_pending_route_state "${REFLECT_IP}/32"
    echo "WARNING: removed ${NFT_TABLE} and owned iptables rules, but tailscaled is offline so ${REFLECT_IP}/32 is still advertised in Tailscale prefs. Once tailscaled is online, re-run remove or 'tailscale set --advertise-routes=...' to finish cleanup." >&2
  fi
  exit 0
fi

IOS_IP="${IOS_IP:?set IOS_IP to the iOS Tailscale IP(s), e.g. IOS_IP=100.64.1.2}"
PARSED_IOS_IPS="$(parse_ios_ips "${IOS_IP}")" || {
  echo "Invalid IOS_IP: '${IOS_IP}' (expected valid non-loopback IPv4 address(es), comma-separated)" >&2
  exit 1
}
mapfile -t IOS_IPS <<< "${PARSED_IOS_IPS}"
for ip in "${IOS_IPS[@]}"; do
  warn_if_non_cgnat "${ip}"
done

HOST_IP="$(wait_for_host_ip || true)"
if [[ -z "${HOST_IP}" ]]; then
  echo "No valid Tailscale IPv4 found after ${TAILSCALE_WAIT_SECS}s; is tailscaled logged in and online?" >&2
  exit 1
fi
if in_array "${HOST_IP}" "${IOS_IPS[@]}"; then
  echo "Invalid IOS_IP: '${HOST_IP}' is this reflector host's own Tailscale IP; pass your iOS Surge Tailscale IP instead." >&2
  exit 1
fi
TS_IFACE_RESOLVED="$(detect_ts_iface "${HOST_IP}")"
if ! iface_exists "${TS_IFACE_RESOLVED}"; then
  echo "Tailscale interface '${TS_IFACE_RESOLVED}' not found (check TS_IFACE or ensure tailscaled is not running in userspace-networking mode)." >&2
  exit 1
fi

# Read existing advertised routes upfront before mutating host state so
# malformed prefs abort cleanly without leaving partial state.
BASE_ROUTES_RAW="$(read_advertised_routes "${REFLECT_IP}/32")" || {
  echo "Failed to parse existing Tailscale routes; aborting to avoid clobbering routes." >&2
  exit 1
}
base=()
if [[ -n "${BASE_ROUTES_RAW}" ]]; then
  mapfile -t base <<< "${BASE_ROUTES_RAW}"
fi

# Capture previous state ownership before mutating host rules.
read_state_file
PREV_OWNED_IPT=()
if (( ${#STATE_IPT_RULES[@]} > 0 )); then
  PREV_OWNED_IPT=("${STATE_IPT_RULES[@]}")
fi

# 1. IPv4 forwarding, persisted across reboot
enable_ip_forward
STEP_IP_FWD=1

# 2. Optional UDP GRO forwarding acceleration (best-effort, non-fatal)
apply_udp_gro

# 3. Atomic nftables table update BEFORE advertising the subnet route so
#    packets arriving immediately after route advertisement are never dropped.
if PREV_NFT_DUMP="$(nft list table ip "${NFT_TABLE}" 2>/dev/null)" && [[ -n "${PREV_NFT_DUMP}" ]]; then
  NFT_HAD_TABLE=1
else
  PREV_NFT_DUMP=""
  NFT_HAD_TABLE=0
fi

if ! {
  printf 'add table ip %s\n' "${NFT_TABLE}"
  printf 'flush table ip %s\n' "${NFT_TABLE}"
  printf 'table ip %s {\n' "${NFT_TABLE}"
  printf '    chain prerouting {\n'
  printf '        type nat hook prerouting priority dstnat - 10; policy accept;\n'
  for ip in "${IOS_IPS[@]}"; do
    printf '        iifname "%s" ip saddr %s ip daddr %s counter dnat to %s\n' \
      "${TS_IFACE_RESOLVED}" "${ip}" "${REFLECT_IP}" "${ip}"
  done
  printf '    }\n'
  printf '    chain postrouting {\n'
  printf '        type nat hook postrouting priority srcnat - 10; policy accept;\n'
  for ip in "${IOS_IPS[@]}"; do
    printf '        oifname "%s" ip saddr %s ip daddr %s counter snat to %s\n' \
      "${TS_IFACE_RESOLVED}" "${ip}" "${ip}" "${HOST_IP}"
  done
  printf '    }\n'
  printf '}\n'
} | nft -f -; then
  rollback_apply "nftables update"
  exit 1
fi
NFT_MUTATED=1

# 4. Allow hairpin through Docker/iptables firewalls using IPT_COMMENT so ownership
#    lives in the kernel itself (survives SIGKILL and missing state files, and never
#    touches untagged user rules). Prefer DOCKER-USER when present; else FORWARD DROP.
DESIRED_IPT=()
IPT_TARGET_CHAIN=""
if command -v iptables >/dev/null 2>&1; then
  if iptables -S DOCKER-USER >/dev/null 2>&1; then
    IPT_TARGET_CHAIN="DOCKER-USER"
  else
    IPT_FWD_RULES="$(iptables -S FORWARD 2>/dev/null || true)"
    if grep -q '^-P FORWARD DROP' <<< "${IPT_FWD_RULES}"; then
      IPT_TARGET_CHAIN="FORWARD"
    fi
  fi
fi

if [[ -n "${IPT_TARGET_CHAIN}" ]]; then
  for ip in "${IOS_IPS[@]}"; do
    rule_spec="${IPT_TARGET_CHAIN}|${TS_IFACE_RESOLVED}|${ip}"
    DESIRED_IPT+=("${rule_spec}")
    if ! iptables -C "${IPT_TARGET_CHAIN}" -i "${TS_IFACE_RESOLVED}" -o "${TS_IFACE_RESOLVED}" -s "${ip}" -d "${ip}" -m comment --comment "${IPT_COMMENT}" -j ACCEPT 2>/dev/null; then
      if ! iptables -I "${IPT_TARGET_CHAIN}" 1 -i "${TS_IFACE_RESOLVED}" -o "${TS_IFACE_RESOLVED}" -s "${ip}" -d "${ip}" -m comment --comment "${IPT_COMMENT}" -j ACCEPT; then
        rollback_apply "iptables hairpin setup (${IPT_TARGET_CHAIN})"
        exit 1
      fi
      NEW_ADDED_IPT+=("${rule_spec}")
    fi
  done
fi

# 5. Advertise 10.7.0.1/32 only after local reflection rules are active.
#    Approve it afterwards in the Tailscale admin console.
if (( ${#base[@]} > 0 )); then
  TARGET_ROUTES="$(join_routes "${base[@]}" "${REFLECT_IP}/32")"
else
  TARGET_ROUTES="${REFLECT_IP}/32"
fi
if ! tailscale set --advertise-routes="${TARGET_ROUTES}"; then
  rollback_apply "tailscale route advertisement"
  exit 1
fi

# 6. Remove any stale commented rules (changed IOS_IP/TS_IFACE or SIGKILL orphans)
#    plus any legacy uncommented rules from pre-v1.3.1 state files, then persist state.
mapfile -t EXISTING_COMMENTED_IPT < <(list_commented_ipt_rules)
if (( ${#EXISTING_COMMENTED_IPT[@]} > 0 )); then
  for old_rule in "${EXISTING_COMMENTED_IPT[@]}"; do
    if (( ${#DESIRED_IPT[@]} == 0 )) || ! in_array "${old_rule}" "${DESIRED_IPT[@]}"; then
      delete_ipt_rule_spec "${old_rule}" "all" "commented"
    fi
  done
fi
if (( ${#PREV_OWNED_IPT[@]} > 0 )); then
  for old_rule in "${PREV_OWNED_IPT[@]}"; do
    delete_ipt_rule_spec "${old_rule}" "all" "legacy"
  done
fi

remove_state_file

nft list table ip "${NFT_TABLE}"
