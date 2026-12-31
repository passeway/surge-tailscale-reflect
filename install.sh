#!/usr/bin/env bash
# Install, update, or uninstall the Surge Tailscale reflector systemd service.
#
# Usage:
#   sudo ./install.sh 100.64.1.2     # install or update iPhone Tailscale IP
#   sudo ./install.sh                # read IOS_IP from surge-reflect.service
#   sudo ./install.sh --uninstall    # stop service and remove installed files
set -euo pipefail
cd "$(dirname "$0")"

REFLECT_IP="10.7.0.1"
BIN_DST="${BIN_DST:-/usr/local/sbin/surge-reflect.sh}"
SERVICE_SRC="surge-reflect.service"
SERVICE_DST="${SERVICE_DST:-/etc/systemd/system/surge-reflect.service}"
SYSCTL_DST="${SYSCTL_DST:-/etc/sysctl.d/99-surge-reflect.conf}"

if [[ "${SKIP_ROOT_CHECK:-0}" != "1" && "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0 [IOS_IP|--uninstall])." >&2
  exit 1
fi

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

ARG="${1:-}"

if [[ "${ARG}" == "-h" || "${ARG}" == "--help" ]]; then
  echo "Usage: sudo $0 [IOS_IP | --uninstall]"
  exit 0
fi

if [[ "${ARG}" == "--uninstall" || "${ARG}" == "uninstall" ]]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now surge-reflect.service 2>/dev/null || true
  fi
  rm -f "${SERVICE_DST}" "${BIN_DST}" "${SYSCTL_DST}"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
  fi
  echo "Uninstalled surge-reflect.service and removed installed files."
  echo "Remember to revoke 10.7.0.1/32 in Tailscale Admin Console and disable the Surge rule/module."
  exit 0
fi

for cmd in tailscale nft systemctl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
done

if [[ -n "${ARG}" ]]; then
  if ! validate_ios_ip "${ARG}"; then
    echo "Invalid IOS_IP: '${ARG}' (expected a valid non-loopback IPv4 like 100.64.1.2)" >&2
    exit 1
  fi
  EFFECTIVE_IP="${ARG}"
else
  EFFECTIVE_IP="$(awk -F= '/^Environment=IOS_IP=/{print $3; exit}' "${SERVICE_SRC}" || true)"
  if [[ -z "${EFFECTIVE_IP}" || "${EFFECTIVE_IP}" == "100.x.x.x" ]] || ! validate_ios_ip "${EFFECTIVE_IP}"; then
    echo "Pass iPhone Tailscale IP (sudo ./install.sh 100.x.x.x) or edit IOS_IP in ${SERVICE_SRC} first." >&2
    exit 1
  fi
fi

# Stop any running instance BEFORE replacing the unit so ExecStop cleans up
# the previous IOS_IP's iptables/nft rules cleanly (also ensures oneshot re-runs).
if systemctl is-active --quiet surge-reflect.service 2>/dev/null; then
  systemctl stop surge-reflect.service || true
fi

mkdir -p "$(dirname "${BIN_DST}")" "$(dirname "${SERVICE_DST}")"
install -m 0755 surge-reflect.sh "${BIN_DST}"

TMP_SVC="$(mktemp "$(dirname "${SERVICE_DST}")/.surge-reflect.service.XXXXXX")"
trap 'rm -f "${TMP_SVC}"' EXIT
sed "s|^Environment=IOS_IP=.*|Environment=IOS_IP=${EFFECTIVE_IP}|" "${SERVICE_SRC}" > "${TMP_SVC}"
chmod 0644 "${TMP_SVC}"
mv -f "${TMP_SVC}" "${SERVICE_DST}"
trap - EXIT

systemctl daemon-reload
systemctl enable surge-reflect.service
systemctl restart surge-reflect.service
systemctl --no-pager status surge-reflect.service || true
"${BIN_DST}" status
