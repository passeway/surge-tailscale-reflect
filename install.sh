#!/usr/bin/env bash
# Install, update, or uninstall the Surge Tailscale reflector systemd service.
#
# Usage:
#   sudo ./install.sh 100.64.1.2               # single device
#   sudo ./install.sh 100.64.1.2,100.64.1.3    # multiple devices (e.g. iPhone + iPad)
#   sudo ./install.sh                          # read IOS_IP from surge-reflect.service
#   sudo ./install.sh --uninstall              # stop service and remove installed files
set -euo pipefail
cd "$(dirname "$0")"

REFLECT_IP="10.7.0.1"
BIN_DST="${BIN_DST:-/usr/local/sbin/surge-reflect.sh}"
SERVICE_SRC="surge-reflect.service"
SERVICE_DST="${SERVICE_DST:-/etc/systemd/system/surge-reflect.service}"
SYSCTL_DST="${SYSCTL_DST:-/etc/sysctl.d/99-surge-reflect.conf}"
STATE_FILE="${STATE_FILE:-/run/surge-reflect.state}"

if (( $# > 1 )); then
  echo "Too many arguments. Pass multiple IPs comma-separated, e.g.: sudo $0 100.64.1.2,100.64.1.3" >&2
  exit 1
fi

ARG="${1:-}"

if [[ "${ARG}" == "-h" || "${ARG}" == "--help" ]]; then
  echo "Usage: sudo $0 [IOS_IP[,IOS_IP2...] | --uninstall]"
  exit 0
fi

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

normalize_ios_ips() {
  local raw="$1"
  local item trimmed existing out=""
  local -a parsed=()
  local -a result=()
  local dup=0

  [[ -n "${raw}" && "${raw}" != *, && "${raw}" != ,* && "${raw}" != *,,* ]] || return 1
  IFS=',' read -r -a parsed <<< "${raw}"
  for item in "${parsed[@]}"; do
    trimmed="${item#"${item%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    validate_ios_ip "${trimmed}" || return 1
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
      out="${out:+${out},}${trimmed}"
    fi
  done

  [[ -n "${out}" ]] || return 1
  printf '%s\n' "${out}"
}

warn_if_non_cgnat_list() {
  local raw="$1"
  local ip o1 o2
  local -a ips=()
  IFS=',' read -r -a ips <<< "${raw}"
  for ip in "${ips[@]}"; do
    IFS='.' read -r o1 o2 _ _ <<< "${ip}"
    if ! (( 10#${o1} == 100 && 10#${o2} >= 64 && 10#${o2} <= 127 )); then
      echo "WARNING: IOS_IP '${ip}' is outside Tailscale's default 100.64.0.0/10 range (ignore if using custom Headscale prefixes)." >&2
    fi
  done
}

if [[ "${ARG}" == "--uninstall" || "${ARG}" == "uninstall" ]]; then
  WAS_ACTIVE=0
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet surge-reflect.service 2>/dev/null; then
      WAS_ACTIVE=1
    fi
    systemctl disable --now surge-reflect.service 2>/dev/null || true
  fi
  # If the service was inactive/failed (or rules were applied manually / left after SIGKILL),
  # systemd won't invoke ExecStop. Detect leftover kernel rules and clean them explicitly.
  if (( WAS_ACTIVE == 0 )); then
    CLEANER=""
    if [[ -x "${BIN_DST}" ]]; then
      CLEANER="${BIN_DST}"
    elif [[ -f "./surge-reflect.sh" ]]; then
      CLEANER="./surge-reflect.sh"
    fi
    if [[ -n "${CLEANER}" ]] && command -v nft >/dev/null 2>&1 && command -v tailscale >/dev/null 2>&1; then
      HAS_ORPHAN=0
      if nft list table ip surge_reflect >/dev/null 2>&1; then
        HAS_ORPHAN=1
      elif command -v iptables >/dev/null 2>&1; then
        for chain in DOCKER-USER FORWARD; do
          CHAIN_DUMP="$(iptables -S "${chain}" 2>/dev/null || true)"
          if grep -Eq -- '--comment[[:space:]]+"?surge-reflect"?([[:space:]]|$)' <<< "${CHAIN_DUMP}"; then
            HAS_ORPHAN=1
            break
          fi
        done
      fi
      if (( HAS_ORPHAN == 1 )); then
        bash "${CLEANER}" remove || true
      fi
    fi
  fi
  rm -f "${SERVICE_DST}" "${BIN_DST}" "${SYSCTL_DST}"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload
  fi
  PENDING_ROUTE=""
  if [[ -r "${STATE_FILE}" ]]; then
    PENDING_ROUTE="$(awk -F= '$1=="PENDING_ROUTE_REMOVE"{print $2; exit}' "${STATE_FILE}" || true)"
  fi
  if [[ -n "${PENDING_ROUTE}" ]]; then
    echo "WARNING: tailscaled was offline during uninstall; ${PENDING_ROUTE} is still advertised in local Tailscale prefs." >&2
    echo "WARNING: state marker retained at ${STATE_FILE}. Once tailscaled is online, run 'tailscale set --advertise-routes=...' and remove ${STATE_FILE}." >&2
  else
    rm -f "${STATE_FILE}"
  fi
  echo "Uninstalled surge-reflect.service and removed installed files."
  echo "Note: runtime net.ipv4.ip_forward was intentionally left unchanged to avoid disrupting Docker/other routers."
  echo "Remember to revoke 10.7.0.1/32 in Tailscale Admin Console and disable the Surge rule/module."
  exit 0
fi

for cmd in tailscale nft systemctl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Missing required command: ${cmd}" >&2
    exit 1
  fi
done

if ! command -v python3 >/dev/null 2>&1 && ! command -v jq >/dev/null 2>&1; then
  echo "Missing required JSON parser: install python3 or jq." >&2
  exit 1
fi

for req_file in surge-reflect.sh "${SERVICE_SRC}"; do
  if [[ ! -f "${req_file}" ]]; then
    echo "Missing required file in $(pwd): ${req_file}" >&2
    exit 1
  fi
done

if [[ -n "${ARG}" ]]; then
  EFFECTIVE_IP="$(normalize_ios_ips "${ARG}" || true)"
  if [[ -z "${EFFECTIVE_IP}" ]]; then
    echo "Invalid IOS_IP: '${ARG}' (expected valid non-loopback IPv4 like 100.64.1.2 or 100.64.1.2,100.64.1.3)" >&2
    exit 1
  fi
else
  RAW_SVC_IP="$(awk '/^Environment=/{sub(/^Environment=/,""); gsub(/^"|"$/,""); if(sub(/^IOS_IP=/,"")){print; exit}}' "${SERVICE_SRC}" || true)"
  EFFECTIVE_IP="$(normalize_ios_ips "${RAW_SVC_IP}" || true)"
  if [[ -z "${EFFECTIVE_IP}" || "${RAW_SVC_IP}" == "100.x.x.x" ]]; then
    echo "Pass iOS Tailscale IP(s) (sudo ./install.sh 100.x.x.x) or edit IOS_IP in ${SERVICE_SRC} first." >&2
    exit 1
  fi
fi

warn_if_non_cgnat_list "${EFFECTIVE_IP}"

# Stop any running instance BEFORE replacing the unit so ExecStop cleans up
# the previous IOS_IP's iptables/nft rules cleanly (also ensures oneshot re-runs).
if systemctl is-active --quiet surge-reflect.service 2>/dev/null; then
  systemctl stop surge-reflect.service || true
fi

mkdir -p "$(dirname "${BIN_DST}")" "$(dirname "${SERVICE_DST}")"
install -m 0755 surge-reflect.sh "${BIN_DST}"

TMP_SVC="$(mktemp "$(dirname "${SERVICE_DST}")/.surge-reflect.service.XXXXXX")"
trap 'rm -f "${TMP_SVC}"' EXIT
sed "s|^Environment=.*IOS_IP=.*|Environment=IOS_IP=${EFFECTIVE_IP}|" "${SERVICE_SRC}" > "${TMP_SVC}"
if ! grep -qx "Environment=IOS_IP=${EFFECTIVE_IP}" "${TMP_SVC}"; then
  echo "Failed to inject Environment=IOS_IP into ${SERVICE_SRC} (missing Environment=IOS_IP= line)." >&2
  exit 1
fi
chmod 0644 "${TMP_SVC}"
mv -f "${TMP_SVC}" "${SERVICE_DST}"
trap - EXIT

systemctl daemon-reload
systemctl enable surge-reflect.service
if ! systemctl restart surge-reflect.service; then
  systemctl --no-pager status surge-reflect.service || true
  echo "Restart failed. Inspect logs with: journalctl -u surge-reflect.service -n 50 --no-pager" >&2
  exit 1
fi
systemctl --no-pager status surge-reflect.service || true
"${BIN_DST}" status
