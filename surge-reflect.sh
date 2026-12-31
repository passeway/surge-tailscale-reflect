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
# Run install/remove as root (systemd unit does). Requires: tailscale, nftables.
set -euo pipefail

REFLECT_IP="10.7.0.1"
NFT_TABLE="surge_reflect"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-surge-reflect.conf}"
SERVICE_FILE="${SERVICE_FILE:-/etc/systemd/system/surge-reflect.service}"

validate_ipv4() {
  local ip="$1"
  local o1 o2 o3 o4
  if [[ ! "${ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi
  o1="${BASH_REMATCH[1]}"
  o2="${BASH_REMATCH[2]}"
  o3="${BASH_REMATCH[3]}"
  o4="${BASH_REMATCH[4]}"
  (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 ))
}

require_cmd() {
  local cmd="$1"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
}

# Read currently approved routes so we never clobber existing ones.
# PrimaryRoutes lists approved routes; if you advertised routes that are
# still pending approval, approve them first or they will be dropped here.
current_routes() {
  local json
  json="$(tailscale status --self --json)"
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "${json}" | python3 -c '
import json, sys
reflect = sys.argv[1]
data = json.load(sys.stdin)
routes = (data.get("Self") or {}).get("PrimaryRoutes") or []
for r in routes:
    if isinstance(r, str) and r and r != reflect:
        print(r)
' "${REFLECT_IP}/32"
  else
    printf '%s\n' "${json}" \
      | awk '/"PrimaryRoutes": \[/{f=1;next} f&&/\]/{f=0} f{gsub(/[" ,]/,""); if(length($0)) print}' \
      | grep -vx "${REFLECT_IP}/32" || true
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

show_status() {
  local host_ip ios_ip_val ip_fwd
  require_cmd tailscale
  require_cmd nft

  host_ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  ios_ip_val="$(detect_ios_ip || true)"
  ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"

  echo "=== Surge Tailscale Reflector Status ==="
  echo "Reflector IP : ${host_ip:-<offline>}"
  echo "iPhone IP    : ${ios_ip_val:-<unset>}"
  echo "Reflect IP   : ${REFLECT_IP}/32"
  echo "IPv4 Forward : ${ip_fwd}"
  echo "--- PrimaryRoutes (approved) ---"
  tailscale status --self --json | grep -A8 '"PrimaryRoutes"' || true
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

IOS_IP="${IOS_IP:?set IOS_IP to the iPhone Tailscale IP, e.g. IOS_IP=100.64.1.2}"
if ! validate_ipv4 "${IOS_IP}"; then
  echo "Invalid IOS_IP: '${IOS_IP}' (expected an IPv4 address like 100.64.1.2)" >&2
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
  mapfile -t base < <(current_routes)
  tailscale set --advertise-routes="$(join_routes ${base[@]+"${base[@]}"})"
  echo "Removed ${NFT_TABLE} rules and ${REFLECT_IP}/32 advertisement."
  exit 0
fi

HOST_IP="$(tailscale ip -4 | head -n 1)"
if [[ -z "${HOST_IP}" ]] || ! validate_ipv4 "${HOST_IP}"; then
  echo "No valid Tailscale IPv4 found; is tailscaled logged in and online?" >&2
  exit 1
fi

# 1. IPv4 forwarding, persisted across reboot
printf 'net.ipv4.ip_forward = 1\n' > "${SYSCTL_FILE}"
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# 2. Advertise 10.7.0.1/32 alongside whatever is already approved.
#    Approve it afterwards in the Tailscale admin console.
mapfile -t base < <(current_routes)
tailscale set --advertise-routes="$(join_routes ${base[@]+"${base[@]}"} "${REFLECT_IP}/32")"

# 3. Independent nftables table: only this phone's traffic to 10.7.0.1.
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

# 4. Docker sets FORWARD policy DROP; allow the hairpin through.
if command -v iptables >/dev/null 2>&1 && iptables -S FORWARD 2>/dev/null | grep -q '^-P FORWARD DROP'; then
  iptables -C FORWARD -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT 2>/dev/null \
    || iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s "${IOS_IP}" -d "${IOS_IP}" -j ACCEPT
fi

nft list table ip "${NFT_TABLE}"
