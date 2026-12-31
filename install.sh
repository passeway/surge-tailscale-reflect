#!/usr/bin/env bash
# Install and start the Surge Tailscale reflector systemd service.
#
# Usage:
#   sudo ./install.sh 100.64.1.2     # pass iPhone Tailscale IP directly
#   sudo ./install.sh                # or edit IOS_IP in surge-reflect.service first
set -euo pipefail
cd "$(dirname "$0")"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0 [IOS_IP])." >&2
  exit 1
fi

for cmd in tailscale nft systemctl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
done

IOS_IP_ARG="${1:-}"
SERVICE_SRC="surge-reflect.service"
SERVICE_DST="/etc/systemd/system/surge-reflect.service"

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

if [[ -n "${IOS_IP_ARG}" ]]; then
  if ! validate_ipv4 "${IOS_IP_ARG}"; then
    echo "Invalid IOS_IP: '${IOS_IP_ARG}' (expected IPv4 like 100.64.1.2)" >&2
    exit 1
  fi
  EFFECTIVE_IP="${IOS_IP_ARG}"
else
  EFFECTIVE_IP="$(awk -F= '/^Environment=IOS_IP=/{print $3; exit}' "${SERVICE_SRC}" || true)"
  if [[ -z "${EFFECTIVE_IP}" || "${EFFECTIVE_IP}" == "100.x.x.x" ]] || ! validate_ipv4 "${EFFECTIVE_IP}"; then
    echo "Pass iPhone Tailscale IP (sudo ./install.sh 100.x.x.x) or edit IOS_IP in ${SERVICE_SRC} first." >&2
    exit 1
  fi
fi

install -m 0755 surge-reflect.sh /usr/local/sbin/surge-reflect.sh
sed "s|^Environment=IOS_IP=.*|Environment=IOS_IP=${EFFECTIVE_IP}|" "${SERVICE_SRC}" > "${SERVICE_DST}"
chmod 0644 "${SERVICE_DST}"

systemctl daemon-reload
systemctl enable --now surge-reflect.service
systemctl --no-pager status surge-reflect.service || true
/usr/local/sbin/surge-reflect.sh status
