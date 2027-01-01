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
STATE_FILE="${STATE_FILE:-/var/lib/surge-reflect/state}"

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

route_is_advertised() {
  command -v tailscale >/dev/null 2>&1 || return 1
  local prefs_json status_json
  prefs_json="$(tailscale debug prefs 2>/dev/null || true)"
  if [[ -n "${prefs_json}" ]] && grep -qF "\"${REFLECT_IP}/32\"" <<< "${prefs_json}"; then
    return 0
  fi
  status_json="$(tailscale status --self --json 2>/dev/null || true)"
  if [[ -n "${status_json}" ]] && grep -qF "\"${REFLECT_IP}/32\"" <<< "${status_json}"; then
    return 0
  fi
  return 1
}

has_kernel_leftover() {
  if command -v nft >/dev/null 2>&1 && nft list table ip surge_reflect >/dev/null 2>&1; then
    return 0
  fi
  if command -v iptables >/dev/null 2>&1; then
    local chain chain_dump
    for chain in DOCKER-USER FORWARD; do
      chain_dump="$(iptables -S "${chain}" 2>/dev/null || true)"
      if grep -Eq -- '--comment[[:space:]]+"?surge-reflect"?([[:space:]]|$)' <<< "${chain_dump}"; then
        return 0
      fi
    done
  fi
  return 1
}

has_leftover_state() {
  if has_kernel_leftover; then
    return 0
  fi
  if route_is_advertised; then
    return 0
  fi
  if [[ -e "${STATE_FILE}" ]]; then
    return 0
  fi
  return 1
}

if [[ "${ARG}" == "--uninstall" || "${ARG}" == "uninstall" ]]; then
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now surge-reflect.service 2>/dev/null || true
  fi
  # If the service was inactive/failed, rules were applied manually, or ExecStop left
  # behind kernel rules or an advertised 10.7.0.1/32 route, run explicit cleanup now.
  CLEANER=""
  if [[ -x "${BIN_DST}" ]]; then
    CLEANER="${BIN_DST}"
  elif [[ -f "./surge-reflect.sh" ]]; then
    CLEANER="./surge-reflect.sh"
  fi
  REMOVE_RC=0
  if [[ -n "${CLEANER}" ]] && command -v nft >/dev/null 2>&1 && command -v tailscale >/dev/null 2>&1; then
    if has_leftover_state; then
      bash "${CLEANER}" remove || REMOVE_RC=$?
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
  CLEANUP_INCOMPLETE=0
  if [[ -n "${PENDING_ROUTE}" ]]; then
    CLEANUP_INCOMPLETE=1
    echo "WARNING: tailscaled was offline or route withdrawal failed during uninstall; ${PENDING_ROUTE} is still advertised in local Tailscale prefs." >&2
    echo "WARNING: state marker retained at ${STATE_FILE}. Once tailscaled is online, run 'tailscale set --advertise-routes=...' and remove ${STATE_FILE}." >&2
  elif (( REMOVE_RC != 0 )) || route_is_advertised; then
    CLEANUP_INCOMPLETE=1
    echo "WARNING: ${REFLECT_IP}/32 may still be advertised in local Tailscale prefs; verify with 'tailscale debug prefs' and withdraw manually if needed." >&2
  else
    rm -f "${STATE_FILE}"
    STATE_DIR="$(dirname "${STATE_FILE}")"
    if [[ "${STATE_DIR}" == */surge-reflect ]]; then
      rmdir "${STATE_DIR}" 2>/dev/null || true
    fi
  fi
  if (( CLEANUP_INCOMPLETE == 0 )) && has_kernel_leftover; then
    CLEANUP_INCOMPLETE=1
    echo "WARNING: kernel nftables or iptables rules for surge-reflect still remain after uninstall." >&2
  fi
  if (( CLEANUP_INCOMPLETE == 1 )); then
    echo "Removed surge-reflect.service and installed files, but cleanup is INCOMPLETE (see WARNING above)." >&2
    echo "Note: runtime net.ipv4.ip_forward was intentionally left unchanged to avoid disrupting Docker/other routers."
    echo "Remember to revoke 10.7.0.1/32 in Tailscale Admin Console and disable the Surge rule/module."
    exit 1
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

# Fail fast BEFORE stopping or modifying an active service if the user accidentally
# passed this reflector host's own Tailscale IPv4.
HOST_IP_PRECHECK="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
if [[ -n "${HOST_IP_PRECHECK}" ]] && [[ ",${EFFECTIVE_IP}," == *",${HOST_IP_PRECHECK},"* ]]; then
  echo "Invalid IOS_IP: '${HOST_IP_PRECHECK}' is this reflector host's own Tailscale IP; pass your iOS Surge Tailscale IP instead." >&2
  exit 1
fi

# Prepare and verify rendered unit file BEFORE stopping or mutating existing files.
WORK_TMP="$(mktemp -d)"
cleanup_work_tmp() {
  rm -rf "${WORK_TMP}"
}
trap cleanup_work_tmp EXIT

TMP_SVC="${WORK_TMP}/surge-reflect.service"
sed "s|^Environment=.*IOS_IP=.*|Environment=IOS_IP=${EFFECTIVE_IP}|" "${SERVICE_SRC}" > "${TMP_SVC}"
if ! grep -qx "Environment=IOS_IP=${EFFECTIVE_IP}" "${TMP_SVC}"; then
  echo "Failed to inject Environment=IOS_IP into ${SERVICE_SRC} (missing Environment=IOS_IP= line)." >&2
  exit 1
fi
chmod 0644 "${TMP_SVC}"

# Snapshot existing installation so failed updates can restore the previous service.
WAS_ACTIVE_BEFORE=0
HAD_PREV_BIN=0
HAD_PREV_SVC=0
if systemctl is-active --quiet surge-reflect.service 2>/dev/null; then
  WAS_ACTIVE_BEFORE=1
fi
if [[ -f "${BIN_DST}" ]]; then
  cp -p "${BIN_DST}" "${WORK_TMP}/prev.surge-reflect.sh"
  HAD_PREV_BIN=1
fi
if [[ -f "${SERVICE_DST}" ]]; then
  cp -p "${SERVICE_DST}" "${WORK_TMP}/prev.surge-reflect.service"
  HAD_PREV_SVC=1
fi

rollback_install() {
  local failed_step="$1"
  echo "ERROR: install/update failed during ${failed_step}." >&2
  systemctl --no-pager status surge-reflect.service || true
  if (( HAD_PREV_BIN == 1 || HAD_PREV_SVC == 1 )); then
    if (( HAD_PREV_BIN == 1 )); then
      install -m 0755 "${WORK_TMP}/prev.surge-reflect.sh" "${BIN_DST}" || true
    else
      rm -f "${BIN_DST}"
    fi
    if (( HAD_PREV_SVC == 1 )); then
      install -m 0644 "${WORK_TMP}/prev.surge-reflect.service" "${SERVICE_DST}" || true
    else
      rm -f "${SERVICE_DST}"
    fi
    systemctl daemon-reload 2>/dev/null || true
    if (( WAS_ACTIVE_BEFORE == 1 )); then
      if systemctl restart surge-reflect.service 2>/dev/null; then
        echo "ROLLBACK: restored previous script/unit and restarted surge-reflect.service." >&2
      else
        echo "WARNING: restored previous script/unit, but failed to restart the previous service." >&2
      fi
    else
      echo "ROLLBACK: restored previous script/unit files." >&2
    fi
  else
    systemctl disable surge-reflect.service 2>/dev/null || true
    rm -f "${BIN_DST}" "${SERVICE_DST}"
    systemctl daemon-reload 2>/dev/null || true
    echo "ROLLBACK: removed newly installed script/unit files after failed initial install." >&2
  fi
  echo "Restart failed. Inspect logs with: journalctl -u surge-reflect.service -n 50 --no-pager" >&2
}

# Stop any running instance BEFORE replacing the unit so ExecStop cleans up
# the previous IOS_IP's rules cleanly (also ensures oneshot re-runs).
if (( WAS_ACTIVE_BEFORE == 1 )); then
  systemctl stop surge-reflect.service || true
fi

mkdir -p "$(dirname "${BIN_DST}")" "$(dirname "${SERVICE_DST}")"
if ! install -m 0755 surge-reflect.sh "${BIN_DST}"; then
  rollback_install "installing script"
  exit 1
fi
if ! install -m 0644 "${TMP_SVC}" "${SERVICE_DST}"; then
  rollback_install "installing systemd unit"
  exit 1
fi
if ! systemctl daemon-reload; then
  rollback_install "systemctl daemon-reload"
  exit 1
fi
if ! systemctl enable surge-reflect.service; then
  rollback_install "systemctl enable"
  exit 1
fi
if ! systemctl restart surge-reflect.service; then
  rollback_install "systemctl restart"
  exit 1
fi
systemctl --no-pager status surge-reflect.service || true
"${BIN_DST}" status
