#!/usr/bin/env bash
# Surge loopback external reflector via Tailscale
#
# Reflects traffic destined for 10.7.0.1 (the loopback address used by
# SideStore and similar tools) back to the iPhone, via an always-on
# Linux host on the same tailnet. Replaces Surge [IP Rewrite] reflect
# (removed in Surge iOS 6.2.0 / Mac 6.13.0) and LocalDevVPN.
#
# Usage:
#   IOS_IP=100.x.x.x ./surge-reflect.sh          # install rules + advertise route
#   IOS_IP=100.x.x.x ./surge-reflect.sh remove   # tear down rules + restore routes
#   ./surge-reflect.sh status                    # read-only status & counters
#
# IOS_IP is the iPhone's Tailscale IP (Surge's embedded Tailscale policy).
# Run apply/remove as root (systemd unit does). Requires: tailscale, nftables.
set -euo pipefail

REFLECT_IP="10.7.0.1"
NFT_TABLE="surge_reflect"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-surge-reflect.conf}"
SERVICE_FILE="${SERVICE_FILE:-/etc/systemd/system/surge-reflect.service}"
TAILSCALE_WAIT_SECS="${TAILSCALE_WAIT_SECS:-15}"
ENABLE_UDP_GRO="${ENABLE_UDP_GRO:-1}"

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

require_cmd() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
}

require_root() {
  if [[ "${SKIP_ROOT_CHECK:-0}" != "1" && "${EUID}" -ne 0 ]]; then
    echo "Please run as root (e.g. sudo $0 $*)." >&2
    exit 1
  fi
}

# Read currently approved PrimaryRoutes from tailscale JSON.
# Optional arg 1: route to exclude (e.g. 10.7.0.1/32).
read_primary_routes() {
  local exclude="${1:-}"
  local json
  json="$(tailscale status --self --json 2>/dev/null || true)"
  [[ -n "${json}" ]] || return 0
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "${json}" | python3 -c '
import json, sys
exclude = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
routes = (data.get("Self") or {}).get("PrimaryRoutes") or []
for r in routes:
    if isinstance(r, str) and r and r != exclude:
        print(r)
' "${exclude}"
  else
    printf '%s\n' "${json}" \
      | awk '/"PrimaryRoutes": \[/{f=1;next} f&&/\]/{f=0} f{gsub(/[" ,]/,""); if(length($0)) print}' \
      | { if [[ -n "${exclude}" ]]; then grep -vx "${exclude}" || true; else cat; fi; }
  fi
}

join_routes() {
  local out="" r
  for r in "$@"; do
    [[ -n "${r}" ]] || continue
    out="${out:+${out},}${r}"
  done
  printf '%s\n' "${out}"
}

detect_ios_ip() {
  if [[ -n "${IOS_IP:-}" ]]; then
    printf '%s\n' "${IOS_IP}"
    return 0
  fi
  if [[ -r "${SERVICE_FILE}" ]]; then
    awk -F= '/^Environment=IOS_IP=/{print $3; exit}' "${SERVICE_FILE}" || true
  fi
}

detect_default_netdev() {
  if ! command -v ip >/dev/null 2>&1; then
    return 0
  fi
  ip -o route get 1.1.1.1 2>/dev/null \
    | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true
}

apply_udp_gro() {
  [[ "${ENABLE_UDP_GRO}" == "1" ]] || return 0
  command -v ethtool >/dev/null 2>&1 || return 0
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

show_status() {
  local host_ip ios_ip_val ip_fwd dev gro_state route_label="PENDING APPROVAL" r
  local -a routes=()
  require_cmd tailscale
  require_cmd nft

  host_ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  ios_ip_val="$(detect_ios_ip || true)"
  ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
  mapfile -t routes < <(read_primary_routes)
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
  echo "Reflector IP : ${host_ip:-<offline>}"
  echo "iPhone IP    : ${ios_ip_val:-<unset>}"
  echo "Reflect IP   : ${REFLECT_IP}/32"
  echo "Route Status : ${route_label}"
  echo "IPv4 Forward : ${ip_fwd}"
  echo "UDP GRO Fwd  : ${gro_state}"
  echo "--- PrimaryRoutes (approved) ---"
  if (( ${#routes[@]} > 0 )); then
    printf '  - %s\n' "${routes[@]}"
  else
    echo "  (none)"
  fi
  echo "--- nftables table ip ${NFT_TABLE} ---"
  nft list table ip "${NFT_TABLE}" 2>/dev/null || echo "(table not loaded)"
  if command -v iptables >/dev/null 2>&1; then
    echo "--- iptables FORWARD policy ---"
    iptables -S FORWARD 2>/dev/null | head -n 5 || true
  fi
}

MODE="${1:-apply}"

if [[ "${MODE}" == "status" ]]; then
  show_status
  exit 0
fi

if [[ "${MODE}" != "apply" && "${MODE}" != "remove" ]]; then
  echo "Usage: IOS_IP=100.x.x.x $0 [apply|remove|status]" >&2
  exit 1
fi

require_root "${MODE}"

IOS_IP="${IOS_IP:?set IOS_IP to the iPhone Tailscale IP, e.g. IOS_IP=100.64.1.2}"
if ! validate_ios_ip "${IOS_IP}"; then
  echo "Invalid IOS_IP: '${IOS_IP}' (expected a valid non-loopback IPv4 like 100.64.1.2)" >&2
  exit 1
fi

require_cmd tailscale
require_cmd nft

if [[ "${MODE}" == "remove" ]]; then
  nft delete table ip "${NFT_TABLE}" 2>/dev/null || true
  if command -v iptables >/dev/null 2>&1; then
    while iptables -C FORWARD -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT 2>/dev/null; do
      iptables -D FORWARD -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT 2>/dev/null || break
    done
  fi
  mapfile -t base < <(read_primary_routes "${REFLECT_IP}/32")
  if (( ${#base[@]} > 0 )); then
    tailscale set --advertise-routes="$(join_routes "${base[@]}")"
  else
    tailscale set --advertise-routes=""
  fi
  echo "Removed ${NFT_TABLE} rules and ${REFLECT_IP}/32 advertisement."
  exit 0
fi

HOST_IP="$(wait_for_host_ip || true)"
if [[ -z "${HOST_IP}" ]]; then
  echo "No valid Tailscale IPv4 found after ${TAILSCALE_WAIT_SECS}s; is tailscaled logged in and online?" >&2
  exit 1
fi

# 1. IPv4 forwarding, persisted across reboot
printf 'net.ipv4.ip_forward = 1\n' > "${SYSCTL_FILE}"
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# 2. Optional UDP GRO forwarding acceleration (best-effort, non-fatal)
apply_udp_gro

# 3. Advertise 10.7.0.1/32 alongside whatever is already approved.
#    Approve it afterwards in the Tailscale admin console.
mapfile -t base < <(read_primary_routes "${REFLECT_IP}/32")
if (( ${#base[@]} > 0 )); then
  tailscale set --advertise-routes="$(join_routes "${base[@]}" "${REFLECT_IP}/32")"
else
  tailscale set --advertise-routes="${REFLECT_IP}/32"
fi

# 4. Independent nftables table: only this phone's traffic to 10.7.0.1.
#    DNAT rewrites destination to the phone itself; SNAT makes the
#    return path symmetric through this host.
nft delete table ip "${NFT_TABLE}" 2>/dev/null || true
nft -f - <<EOF
table ip ${NFT_TABLE} {
    chain prerouting {
        type nat hook prerouting priority dstnat - 10; policy accept;
        iifname "tailscale0" ip saddr ${IOS_IP} ip daddr ${REFLECT_IP} counter dnat to ${IOS_IP}
    }
    chain postrouting {
        type nat hook postrouting priority srcnat - 10; policy accept;
        oifname "tailscale0" ip saddr ${IOS_IP} ip daddr ${IOS_IP} counter snat to ${HOST_IP}
    }
}
EOF

# 5. Docker sets FORWARD policy DROP; allow the hairpin through.
if command -v iptables >/dev/null 2>&1 && iptables -S FORWARD 2>/dev/null | grep -q '^-P FORWARD DROP'; then
  iptables -C FORWARD -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT
fi

nft list table ip "${NFT_TABLE}"
