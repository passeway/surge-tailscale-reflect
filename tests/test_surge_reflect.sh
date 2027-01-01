#!/usr/bin/env bash
# Isolated adversarial test suite for surge-reflect.sh and install.sh.
# Never modifies host system files or real network rules.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${REPO_DIR}/surge-reflect.sh"
INSTALLER="${REPO_DIR}/install.sh"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

MOCK_BIN="${TMPDIR}/bin"
LOG_FILE="${TMPDIR}/calls.log"
SYSCTL_OUT="${TMPDIR}/99-surge-reflect.conf"
SVC_FILE="${TMPDIR}/surge-reflect.service"
mkdir -p "${MOCK_BIN}"

cat > "${SVC_FILE}" <<'EOF'
Environment="IOS_IP=100.64.9.9,100.64.9.10"
EOF

cat > "${MOCK_BIN}/tailscale" <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >> "${MOCK_LOG}"
if [[ "$1" == "ip" && "$2" == "-4" ]]; then
  if [[ "${MOCK_TS_OFFLINE:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ -n "${MOCK_TS_RETRY_FILE:-}" && -f "${MOCK_TS_RETRY_FILE}" ]]; then
    count="$(cat "${MOCK_TS_RETRY_FILE}")"
    if (( count > 0 )); then
      echo "$(( count - 1 ))" > "${MOCK_TS_RETRY_FILE}"
      exit 0
    fi
  fi
  echo "100.64.0.10"
elif [[ "$1" == "debug" && "$2" == "prefs" ]]; then
  if [[ "${MOCK_TS_OFFLINE:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ -n "${MOCK_TS_PREFS_FILE:-}" && -f "${MOCK_TS_PREFS_FILE}" ]]; then
    cat "${MOCK_TS_PREFS_FILE}"
  elif [[ -n "${MOCK_TS_PREFS_JSON:-}" ]]; then
    printf '%s\n' "${MOCK_TS_PREFS_JSON}"
  else
    exit 1
  fi
elif [[ "$1" == "status" ]]; then
  if [[ "${MOCK_TS_OFFLINE:-0}" == "1" ]]; then
    exit 1
  fi
  printf '%s\n' "${MOCK_TS_JSON}"
elif [[ "$1" == "set" ]]; then
  if [[ "${MOCK_TS_SET_FAIL:-0}" == "1" ]]; then
    echo "mock tailscale set failure" >&2
    exit 1
  fi
  if [[ -n "${MOCK_TS_PREFS_FILE:-}" && "${2:-}" == --advertise-routes=* ]]; then
    routes_val="${2#--advertise-routes=}"
    python3 -c '
import json, sys
raw = sys.argv[1]
items = [x for x in raw.split(",") if x]
print(json.dumps({"AdvertiseRoutes": items}))
' "${routes_val}" > "${MOCK_TS_PREFS_FILE}"
  fi
fi
EOF

cat > "${MOCK_BIN}/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "${MOCK_LOG}"
if [[ "$1" == "-f" && "$2" == "-" ]]; then
  if [[ "${MOCK_NFT_FAIL:-0}" == "1" ]]; then
    cat >/dev/null
    echo "mock nft failure" >&2
    exit 1
  fi
  cat > "${MOCK_NFT_DUMP}"
elif [[ "$1" == "delete" ]]; then
  if [[ "${MOCK_NFT_DELETE_FAIL:-0}" == "1" ]]; then
    echo "mock nft delete failure" >&2
    exit 1
  fi
  rm -f "${MOCK_NFT_DUMP}"
elif [[ "$1" == "list" && "$2" == "ruleset" ]]; then
  printf '%s\n' "${MOCK_NFT_RULESET:-}"
elif [[ "$1" == "list" ]]; then
  if [[ -s "${MOCK_NFT_DUMP}" ]]; then
    cat "${MOCK_NFT_DUMP}"
  else
    exit 1
  fi
fi
EOF

cat > "${MOCK_BIN}/sysctl" <<'EOF'
#!/usr/bin/env bash
echo "sysctl $*" >> "${MOCK_LOG}"
if [[ "$1" == "-n" ]]; then
  echo "1"
fi
EOF

cat > "${MOCK_BIN}/iptables" <<'EOF'
#!/usr/bin/env bash
echo "iptables $*" >> "${MOCK_LOG}"
if [[ "$1" == "-S" && "$2" == "DOCKER-USER" ]]; then
  if [[ "${MOCK_DOCKER_USER:-0}" == "1" ]]; then
    echo "-N DOCKER-USER"
    if [[ -f "${MOCK_IPT_STORE}" ]]; then
      sed -n 's/^-C DOCKER-USER /-A DOCKER-USER /p' "${MOCK_IPT_STORE}"
    fi
    exit 0
  fi
  exit 1
elif [[ "$1" == "-S" ]]; then
  echo "-P FORWARD DROP"
  if [[ -f "${MOCK_IPT_STORE}" ]]; then
    sed -n 's/^-C FORWARD /-A FORWARD /p' "${MOCK_IPT_STORE}"
  fi
elif [[ "$1" == "-C" ]]; then
  grep -qxF -- "$*" "${MOCK_IPT_STORE}" 2>/dev/null
elif [[ "$1" == "-I" ]]; then
  if [[ -n "${MOCK_IPT_FAIL_IP:-}" && "$*" == *"${MOCK_IPT_FAIL_IP}"* ]]; then
    echo "mock iptables failure for ${MOCK_IPT_FAIL_IP}" >&2
    exit 1
  fi
  chain="$2"
  shift 3
  echo "-C ${chain} $*" >> "${MOCK_IPT_STORE}"
elif [[ "$1" == "-D" ]]; then
  chain="$2"
  shift 2
  if [[ -f "${MOCK_IPT_STORE}" ]]; then
    grep -vxF -- "-C ${chain} $*" "${MOCK_IPT_STORE}" > "${MOCK_IPT_STORE}.tmp" || true
    mv "${MOCK_IPT_STORE}.tmp" "${MOCK_IPT_STORE}"
  fi
fi
EOF

cat > "${MOCK_BIN}/conntrack" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-L" && "$2" == "-d" && "$3" == "10.7.0.1" ]]; then
  if [[ "${MOCK_CONNTRACK_FAIL:-0}" == "1" ]]; then
    echo "conntrack v1.4.8 (conntrack-tools): Operation not permitted" >&2
    exit 1
  fi
  if [[ "${MOCK_CONNTRACK_EMPTY:-0}" == "1" ]]; then
    exit 0
  fi
  echo "tcp 6 431999 ESTABLISHED src=100.64.1.2 dst=10.7.0.1"
  echo "tcp 6 431998 ESTABLISHED src=100.64.1.2 dst=10.7.0.1"
fi
EOF

cat > "${MOCK_BIN}/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-o" && "$2" == "route" ]]; then
  if [[ "${MOCK_IPV6_ONLY_ROUTE:-0}" == "1" ]]; then
    exit 2
  fi
  echo "1.1.1.1 via 10.0.0.1 dev eth0 src 10.0.0.2 uid 0"
elif [[ "$1" == "-o" && "$2" == "-6" && "$3" == "route" ]]; then
  echo "2606:4700:4700::1111 via fe80::1 dev eth6 src 2001:db8::1"
elif [[ "$1" == "-o" && "$2" == "-4" && "$3" == "addr" ]]; then
  if [[ "${MOCK_IFACE_MISSING:-0}" == "1" ]]; then
    exit 0
  fi
  echo "4: ${MOCK_TS_IFACE_NAME:-tailscale0}    inet 100.64.0.10/32 scope global ${MOCK_TS_IFACE_NAME:-tailscale0}"
elif [[ "$1" == "link" && "$2" == "show" && "$3" == "dev" ]]; then
  if [[ "${MOCK_IFACE_MISSING:-0}" == "1" ]]; then
    exit 1
  fi
  [[ "$4" == "${MOCK_TS_IFACE_NAME:-tailscale0}" ]]
  exit $?
fi
EOF

cat > "${MOCK_BIN}/ethtool" <<'EOF'
#!/usr/bin/env bash
echo "ethtool $*" >> "${MOCK_LOG}"
if [[ "$1" == "-k" ]]; then
  echo "rx-udp-gro-forwarding: on"
fi
EOF

cat > "${MOCK_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "${MOCK_LOG}"
if [[ "$1" == "is-active" ]]; then
  [[ -f "${MOCK_SVC_ACTIVE}" ]]
  exit $?
elif [[ "$1" == "stop" ]]; then
  rm -f "${MOCK_SVC_ACTIVE}"
elif [[ "$1" == "restart" || "$1" == "start" ]]; then
  if [[ -n "${MOCK_RESTART_FAIL_ONCE_FILE:-}" && -f "${MOCK_RESTART_FAIL_ONCE_FILE}" ]]; then
    rm -f "${MOCK_RESTART_FAIL_ONCE_FILE}"
    exit 1
  fi
  if [[ "${MOCK_SYSTEMCTL_RESTART_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  touch "${MOCK_SVC_ACTIVE}"
elif [[ "$1" == "enable" ]]; then
  if [[ "${MOCK_ENABLE_FAIL:-0}" == "1" ]]; then
    echo "mock systemctl enable failure" >&2
    exit 1
  fi
elif [[ "$1" == "disable" ]]; then
  rm -f "${MOCK_SVC_ACTIVE}"
elif [[ "$1" == "--no-pager" && "$2" == "status" ]]; then
  echo "mock systemd status output"
fi
EOF

chmod +x "${MOCK_BIN}"/*

export PATH="${MOCK_BIN}:${PATH}"
export MOCK_LOG="${LOG_FILE}"
export MOCK_NFT_DUMP="${TMPDIR}/nft.rules"
export MOCK_IPT_STORE="${TMPDIR}/ipt.rules"
export MOCK_SVC_ACTIVE="${TMPDIR}/svc.active"
export SYSCTL_FILE="${SYSCTL_OUT}"
export SERVICE_FILE="${SVC_FILE}"
export LOCK_FILE="${TMPDIR}/surge-reflect.lock"
export STATE_FILE="${TMPDIR}/surge-reflect/state"
export SKIP_ROOT_CHECK="1"
export TAILSCALE_WAIT_SECS="3"

# Test 1: Reject invalid, octal/leading-zero, loopback, reflect-self, empty list items, and injection IPs
for bad_ip in "100.x.x.x" "999.1.1.1" "100.08.1.2" "100.010.1.2" "10.7.0.1" "127.0.0.1" "0.0.0.0" "100.64.1.2; id" "100.64.1.2," ",100.64.1.2" "100.64.1.2,,100.64.1.3" "100.64.1.2,10.7.0.1" ""; do
  if IOS_IP="${bad_ip}" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: surge-reflect.sh accepted bad IP '${bad_ip}'" >&2
    exit 1
  fi
done
if IOS_IP="100.64.1.2" "${SCRIPT}" apply extra >/dev/null 2>&1; then
  echo "FAIL: surge-reflect.sh accepted unexpected extra arguments" >&2
  exit 1
fi
echo "PASS 1: bad/octal/loopback/injection IOS_IP and extra args rejected"

# Test 2: Apply order MUST load nft + iptables BEFORE advertising route
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=10.7.0.1/32$' "${LOG_FILE}"
grep -q '^add table ip surge_reflect$' "${MOCK_NFT_DUMP}"
grep -q '^flush table ip surge_reflect$' "${MOCK_NFT_DUMP}"
grep -q 'iifname "tailscale0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
grep -q 'oifname "tailscale0" ip saddr 100.64.1.2 ip daddr 100.64.1.2 counter snat to 100.64.0.10' "${MOCK_NFT_DUMP}"
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
grep -q '^ethtool -K eth0 rx-udp-gro-forwarding on rx-gro-list off$' "${LOG_FILE}"
grep -q '^net.ipv4.ip_forward = 1$' "${SYSCTL_OUT}"
NFT_LINE="$(grep -n '^nft -f -$' "${LOG_FILE}" | head -n 1 | cut -d: -f1)"
IPT_LINE="$(grep -n '^iptables -I FORWARD 1 ' "${LOG_FILE}" | head -n 1 | cut -d: -f1)"
ADV_LINE="$(grep -n '^tailscale set --advertise-routes=' "${LOG_FILE}" | head -n 1 | cut -d: -f1)"
(( NFT_LINE < ADV_LINE && IPT_LINE < ADV_LINE ))
echo "PASS 2: apply builds nft & iptables BEFORE advertising route"

# Test 3: Preserve pending/HA routes via debug prefs, strip Exit Node defaults, and deduplicate
: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":["0.0.0.0/0","::/0","192.168.1.0/24","10.10.0.0/24","192.168.1.0/24","10.7.0.1/32"]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.1.0/24"],"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.10.0.0/24,10.7.0.1/32$' "${LOG_FILE}"
echo "PASS 3: pending & HA routes preserved, deduplicated, and Exit Node defaults filtered"

# Test 4: Malformed/empty/failed debug prefs MUST abort cleanly by default (never clobber pending/HA routes via PrimaryRoutes)
: > "${LOG_FILE}"
for bad_prefs in '{corrupted prefs json' '[]' '{"AdvertiseRoutes":"not-a-list"}' '{"AdvertiseRoutes":[123]}' ''; do
  export MOCK_TS_PREFS_JSON="${bad_prefs}"
  export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.1.0/24"]}}'
  if IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: bad/empty debug prefs '${bad_prefs}' did not abort" >&2
    exit 1
  fi
done
unset MOCK_TS_PREFS_JSON || true
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.1.0/24"]}}'
if IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: failed debug prefs fell back to PrimaryRoutes by default" >&2
  exit 1
fi
if grep -q '^tailscale set ' "${LOG_FILE}"; then
  echo "FAIL: called tailscale set after route read failure" >&2
  exit 1
fi
if grep -q '^nft -f -$' "${LOG_FILE}"; then
  echo "FAIL: mutated nft before validating existing routes" >&2
  exit 1
fi
# Explicit legacy fallback flag allows PrimaryRoutes only when opted in (and still fails closed on empty status)
ALLOW_PRIMARY_ROUTES_FALLBACK="1" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.7.0.1/32$' "${LOG_FILE}"
export MOCK_TS_JSON=''
if ALLOW_PRIMARY_ROUTES_FALLBACK="1" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: empty status JSON did not abort under legacy fallback" >&2
  exit 1
fi
echo "PASS 4: failed/empty/malformed debug prefs fail closed without clobbering pending/HA routes"

# Test 5: Multi-device support (comma-separated, whitespace trimmed, deduplicated) + full remove
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":["192.168.1.0/24","10.10.0.0/24","10.7.0.1/32"]}'
IOS_IP="100.64.1.2, 100.64.1.3, 100.64.1.2" "${SCRIPT}" >/dev/null
[[ "$(grep -c 'dnat to 100.64.1.2' "${MOCK_NFT_DUMP}")" -eq 1 ]]
[[ "$(grep -c 'dnat to 100.64.1.3' "${MOCK_NFT_DUMP}")" -eq 1 ]]
[[ "$(grep -c 'snat to 100.64.0.10' "${MOCK_NFT_DUMP}")" -eq 2 ]]
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.3 -d 100.64.1.3 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"

: > "${LOG_FILE}"
IOS_IP="100.64.1.2,100.64.1.3" "${SCRIPT}" remove >/dev/null
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.3 -d 100.64.1.3 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.10.0.0/24$' "${LOG_FILE}"
echo "PASS 5: multi-device apply, dedup, and full remove work"

# Test 6: Non-CGNAT IP warns to stderr but is still accepted (Headscale custom prefixes)
WARN_OUT="$(IOS_IP="10.99.0.2" "${SCRIPT}" 2>&1 >/dev/null)"
grep -q "WARNING: IOS_IP '10.99.0.2' is outside Tailscale's default 100.64.0.0/10 range" <<< "${WARN_OUT}"
echo "PASS 6: non-CGNAT IP warns without blocking custom Headscale prefixes"

# Test 7: Boot-time retry waits for tailscale ip -4 to become ready
: > "${LOG_FILE}"
export MOCK_TS_RETRY_FILE="${TMPDIR}/retry.cnt"
echo "2" > "${MOCK_TS_RETRY_FILE}"
IOS_IP="100.64.1.2" TAILSCALE_WAIT_SECS="4" "${SCRIPT}" >/dev/null
rm -f "${MOCK_TS_RETRY_FILE}"
unset MOCK_TS_RETRY_FILE
echo "PASS 7: wait_for_host_ip retry succeeds after transient offline"

# Test 8: Remove exits cleanly even when tailscaled is already stopped/offline
: > "${LOG_FILE}"
MOCK_TS_OFFLINE="1" IOS_IP="100.64.1.2" "${SCRIPT}" remove >/dev/null 2>&1
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
if grep -q '^tailscale set ' "${LOG_FILE}"; then
  echo "FAIL: remove called tailscale set while offline" >&2
  exit 1
fi
echo "PASS 8: remove handles offline tailscaled gracefully"

# Test 9: Status parses quoted unit env, masks public Addrs, warns on nft forward drop
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["10.7.0.1/32"],"Addrs":["203.0.113.99:41641"]}}'
export MOCK_NFT_RULESET='table inet filter { chain forward { type filter hook forward priority 0; policy drop; } }'
STATUS_OK="$("${SCRIPT}" status)"
grep -q 'TS Interface : tailscale0' <<< "${STATUS_OK}"
grep -q 'iOS IP(s)    : 100.64.9.9,100.64.9.10' <<< "${STATUS_OK}"
grep -q 'Reflector IP : 100.64.0.10' <<< "${STATUS_OK}"
grep -q 'Route Status : APPROVED' <<< "${STATUS_OK}"
grep -q 'UDP GRO Fwd  : on (eth0)' <<< "${STATUS_OK}"
grep -q 'Active flows : 2' <<< "${STATUS_OK}"
grep -q "NOTE: detected an nftables forward chain with 'policy drop'" <<< "${STATUS_OK}"
if grep -q '203.0.113.99' <<< "${STATUS_OK}"; then
  echo "FAIL: status leaked public IP from Addrs!" >&2
  exit 1
fi
unset MOCK_NFT_RULESET
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
STATUS_PENDING="$("${SCRIPT}" status)"
grep -q 'Route Status : PENDING APPROVAL' <<< "${STATUS_PENDING}"
STATUS_CT_FAIL="$(MOCK_CONNTRACK_FAIL="1" "${SCRIPT}" status)"
grep -q 'Active flows : unavailable' <<< "${STATUS_CT_FAIL}"
if grep -Eq '^0$' <<< "${STATUS_CT_FAIL}"; then
  echo "FAIL: conntrack failure produced stray '0' line" >&2
  exit 1
fi
STATUS_CT_EMPTY="$(MOCK_CONNTRACK_EMPTY="1" "${SCRIPT}" status)"
grep -q 'Active flows : 0' <<< "${STATUS_CT_EMPTY}"
echo "PASS 9: status handles quoted unit env, masks Addrs, detects nft forward drop, and conntrack edge cases"

# Test 10: install.sh full lifecycle (reject bad IP, fresh install, update, restart failure diag, uninstall)
INST_DIR="${TMPDIR}/inst"
export BIN_DST="${INST_DIR}/sbin/surge-reflect.sh"
export SERVICE_DST="${INST_DIR}/systemd/surge-reflect.service"
export SYSCTL_DST="${INST_DIR}/sysctl/99-surge-reflect.conf"
export SERVICE_FILE="${SERVICE_DST}"

for bad_arg in "100.08.1.2" "10.7.0.1" "100.64.1.2,127.0.0.1" "100.64.1.2,"; do
  if "${INSTALLER}" "${bad_arg}" >/dev/null 2>&1; then
    echo "FAIL: install.sh accepted bad arg '${bad_arg}'" >&2
    exit 1
  fi
done

if "${INSTALLER}" "100.64.1.2" "100.64.1.3" >/dev/null 2>&1; then
  echo "FAIL: install.sh silently ignored extra positional argument" >&2
  exit 1
fi

: > "${LOG_FILE}"
"${INSTALLER}" "100.64.1.2, 100.64.1.3, 100.64.1.2" >/dev/null
grep -q '^Environment=IOS_IP=100.64.1.2,100.64.1.3$' "${SERVICE_DST}"
grep -q '^systemctl daemon-reload$' "${LOG_FILE}"
grep -q '^systemctl enable surge-reflect.service$' "${LOG_FILE}"
grep -q '^systemctl restart surge-reflect.service$' "${LOG_FILE}"

# Re-install with new IP while service is active: MUST stop old service first
: > "${LOG_FILE}"
"${INSTALLER}" "100.64.2.9" >/dev/null
grep -q '^systemctl stop surge-reflect.service$' "${LOG_FILE}"
grep -q '^Environment=IOS_IP=100.64.2.9$' "${SERVICE_DST}"
grep -q '^systemctl restart surge-reflect.service$' "${LOG_FILE}"

# Restart failure MUST print status & journalctl hint and exit non-zero
FAIL_OUT="$(MOCK_SYSTEMCTL_RESTART_FAIL="1" "${INSTALLER}" "100.64.2.9" 2>&1 || true)"
grep -q 'mock systemd status output' <<< "${FAIL_OUT}"
grep -q 'journalctl -u surge-reflect.service' <<< "${FAIL_OUT}"
if MOCK_SYSTEMCTL_RESTART_FAIL="1" "${INSTALLER}" "100.64.2.9" >/dev/null 2>&1; then
  echo "FAIL: install.sh exited 0 when systemctl restart failed" >&2
  exit 1
fi

# Uninstall removes all installed artifacts and documents ip_forward behavior
rm -f "${STATE_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
mkdir -p "$(dirname "${SYSCTL_DST}")"
touch "${SYSCTL_DST}"
: > "${LOG_FILE}"
UNINST_OUT="$("${INSTALLER}" --uninstall 2>&1)"
grep -q '^systemctl disable --now surge-reflect.service$' "${LOG_FILE}"
grep -q 'Uninstalled surge-reflect.service and removed installed files.' <<< "${UNINST_OUT}"
grep -q 'net.ipv4.ip_forward was intentionally left unchanged' <<< "${UNINST_OUT}"
if grep -q 'WARNING: tailscaled was offline' <<< "${UNINST_OUT}"; then
  echo "FAIL: clean uninstall emitted unexpected offline warning" >&2
  exit 1
fi
[[ ! -e "${SERVICE_DST}" && ! -e "${BIN_DST}" && ! -e "${SYSCTL_DST}" && ! -e "${STATE_FILE}" ]]
echo "PASS 10: install.sh lifecycle, restart failure diag, and --uninstall work"

# Test 11: Static validation of sgmodule and systemd unit (including Restart=on-failure)
grep -q '^#!arguments=policy:MyTailscale$' "${REPO_DIR}/surge-reflect.sgmodule"
grep -q '^IP-CIDR,10.7.0.1/32,{{{policy}}},no-resolve$' "${REPO_DIR}/surge-reflect.sgmodule"
grep -q '^After=network-online.target tailscaled.service' "${REPO_DIR}/surge-reflect.service"
grep -q '^Wants=network-online.target tailscaled.service$' "${REPO_DIR}/surge-reflect.service"
grep -q '^PartOf=tailscaled.service$' "${REPO_DIR}/surge-reflect.service"
grep -q '^Restart=on-failure$' "${REPO_DIR}/surge-reflect.service"
grep -q '^RestartSec=10$' "${REPO_DIR}/surge-reflect.service"
grep -q '^ExecStart=/usr/local/sbin/surge-reflect.sh$' "${REPO_DIR}/surge-reflect.service"
grep -q '^ExecStop=/usr/local/sbin/surge-reflect.sh remove$' "${REPO_DIR}/surge-reflect.service"
echo "PASS 11: sgmodule and systemd unit static checks passed"

# Test 12: Dynamic Tailscale interface detection, missing iface rejection, and invalid TS_IFACE rejection
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
MOCK_TS_IFACE_NAME="ts0" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q 'iifname "ts0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
grep -q '^iptables -I FORWARD 1 -i ts0 -o ts0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
if TS_IFACE="ts0; id" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: accepted invalid TS_IFACE" >&2
  exit 1
fi
if MOCK_IFACE_MISSING="1" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: apply succeeded when Tailscale interface was missing" >&2
  exit 1
fi
STATUS_MISSING="$(MOCK_IFACE_MISSING="1" "${SCRIPT}" status)"
grep -q 'TS Interface : tailscale0 (missing)' <<< "${STATUS_MISSING}"
echo "PASS 12: dynamic TS_IFACE detection, missing iface check, and injection rejection work"

# Test 13: jq fallback works when python3 is absent (uses real jq when available) and rejects malformed/non-array JSON
JQ_ONLY_BIN="${TMPDIR}/jqonly"
mkdir -p "${JQ_ONLY_BIN}"
for tool in bash awk grep sed cat head tr tailscale nft sysctl iptables ip ethtool flock mkdir dirname mktemp chmod mv rm; do
  tpath="$(command -v "${tool}" || true)"
  [[ -n "${tpath}" ]] && ln -sf "${tpath}" "${JQ_ONLY_BIN}/${tool}"
done
REAL_JQ="$(command -v jq || true)"
if [[ -n "${REAL_JQ}" ]]; then
  ln -sf "${REAL_JQ}" "${JQ_ONLY_BIN}/jq"
else
  cat > "${JQ_ONLY_BIN}/jq" <<'EOF'
#!/usr/bin/env bash
input="$(cat)"
if [[ "${input}" == *"{broken"* || "${input}" == *"not-a-list"* || "${input}" == "[]" || "${input}" == *"[123]"* ]]; then
  echo "parse error" >&2
  exit 5
fi
if [[ "$*" == *"AdvertiseRoutes"* ]]; then
  printf '0.0.0.0/0\n::/0\n192.168.99.0/24\n10.7.0.1/32\n'
fi
EOF
  chmod +x "${JQ_ONLY_BIN}/jq"
fi

: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":["0.0.0.0/0","::/0","192.168.99.0/24","10.7.0.1/32"]}'
PATH="${JQ_ONLY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.99.0/24,10.7.0.1/32$' "${LOG_FILE}"

: > "${LOG_FILE}"
for bad_jq_prefs in '{broken json' '[]' '{"AdvertiseRoutes":"not-a-list"}' '{"AdvertiseRoutes":[123]}'; do
  export MOCK_TS_PREFS_JSON="${bad_jq_prefs}"
  export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.99.0/24"]}}'
  if PATH="${JQ_ONLY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: jq fallback did not abort on bad prefs '${bad_jq_prefs}'" >&2
    exit 1
  fi
done
if grep -q '^tailscale set ' "${LOG_FILE}"; then
  echo "FAIL: called tailscale set after jq parse failure" >&2
  exit 1
fi
echo "PASS 13: jq fallback filters Exit Node routes and aborts on malformed/wrong-type JSON"

# Test 14: Fails cleanly when neither python3 nor jq is installed
NO_JSON_BIN="${TMPDIR}/nojson"
mkdir -p "${NO_JSON_BIN}"
for tool in bash awk grep sed cat head tr tailscale nft sysctl iptables ip ethtool flock mkdir dirname mktemp chmod mv rm; do
  tpath="$(command -v "${tool}" || true)"
  [[ -n "${tpath}" ]] && ln -sf "${tpath}" "${NO_JSON_BIN}/${tool}"
done
ERR_NO_JSON="$(PATH="${NO_JSON_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" 2>&1 || true)"
grep -q 'Missing required JSON parser: install python3 or jq.' <<< "${ERR_NO_JSON}"
if PATH="${NO_JSON_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: succeeded without python3 or jq" >&2
  exit 1
fi
echo "PASS 14: fails cleanly when neither python3 nor jq is installed"

# Test 15: Anti-drift contract check + --help without root + non-root status warning (in non-root CI)
HELP_OUT="$(SKIP_ROOT_CHECK=0 "${INSTALLER}" --help)"
grep -q '^Usage:' <<< "${HELP_OUT}"
if (( EUID != 0 )); then
  NONROOT_STATUS="$(SKIP_ROOT_CHECK=0 "${SCRIPT}" status)"
  grep -q 'WARNING: run with sudo/root' <<< "${NONROOT_STATUS}"
  grep -q '(requires root: run with sudo)' <<< "${NONROOT_STATUS}"
  if SKIP_ROOT_CHECK=0 IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: non-root apply succeeded when SKIP_ROOT_CHECK=0" >&2
    exit 1
  fi
fi
python3 - "${SCRIPT}" "${INSTALLER}" <<'PY'
import re, sys

def extract_fn(path, name):
    text = open(path, encoding="utf-8").read()
    m = re.search(rf"^{name}\(\) \{{.*?^\}}", text, re.M | re.S)
    assert m, f"{name} not found in {path}"
    return m.group(0)

s_path, i_path = sys.argv[1], sys.argv[2]
for fn in ("validate_ipv4", "validate_ios_ip"):
    a, b = extract_fn(s_path, fn), extract_fn(i_path, fn)
    assert a == b, f"{fn} drifted between surge-reflect.sh and install.sh!"
PY
echo "PASS 15: anti-drift validators, --help without root, and non-root guards verified"

# Test 16: ENABLE_UDP_GRO=0 skips ethtool, IPv6-only netdev fallback, missing ethtool INFO, and DOCKER-USER preference
: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
ENABLE_UDP_GRO="0" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
if grep -q '^ethtool ' "${LOG_FILE}"; then
  echo "FAIL: ethtool ran when ENABLE_UDP_GRO=0" >&2
  exit 1
fi
: > "${LOG_FILE}"
MOCK_IPV6_ONLY_ROUTE="1" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^ethtool -K eth6 rx-udp-gro-forwarding on rx-gro-list off$' "${LOG_FILE}"

: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
MOCK_DOCKER_USER="1" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^iptables -I DOCKER-USER 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
if grep -q '^iptables -I FORWARD 1 ' "${LOG_FILE}"; then
  echo "FAIL: inserted into FORWARD when DOCKER-USER was available" >&2
  exit 1
fi
: > "${LOG_FILE}"
MOCK_DOCKER_USER="1" IOS_IP="100.64.1.2" "${SCRIPT}" remove >/dev/null
grep -q '^iptables -D DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"

NO_ETHTOOL_BIN="${TMPDIR}/noethtool"
mkdir -p "${NO_ETHTOOL_BIN}"
for tool in bash awk grep sed cat head tr python3 tailscale nft sysctl iptables ip flock mkdir dirname mktemp chmod mv rm; do
  tpath="$(command -v "${tool}" || true)"
  [[ -n "${tpath}" ]] && ln -sf "${tpath}" "${NO_ETHTOOL_BIN}/${tool}"
done
ETH_INFO="$(PATH="${NO_ETHTOOL_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" 2>&1 >/dev/null)"
grep -q 'INFO: ethtool not installed; skipping UDP GRO forwarding offload.' <<< "${ETH_INFO}"
echo "PASS 16: UDP GRO toggle, IPv6 netdev, missing ethtool INFO, and DOCKER-USER hairpin work"

# Test 17: Kernel comment ownership survives SIGKILL / missing state file, preserves untagged & other-comment user rules, cleans offline, and flags pending route
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
rm -f "${STATE_FILE}" "${MOCK_NFT_DUMP}"
echo "-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -j ACCEPT" >> "${MOCK_IPT_STORE}"
echo "-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment user-custom -j ACCEPT" >> "${MOCK_IPT_STORE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
MOCK_TS_IFACE_NAME="ts-alt0" IOS_IP="100.64.1.2,100.64.1.9" "${SCRIPT}" >/dev/null
grep -qxF -- '-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT' "${MOCK_IPT_STORE}"
grep -qxF -- '-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment surge-reflect -j ACCEPT' "${MOCK_IPT_STORE}"

# Simulate SIGKILL: delete STATE_FILE so only kernel comments remain, then run offline remove
rm -f "${STATE_FILE}"
: > "${LOG_FILE}"
OFFLINE_WARN="$(MOCK_TS_OFFLINE="1" IOS_IP="100.64.1.2" "${SCRIPT}" remove 2>&1 || true)"
grep -q 'WARNING: removed surge_reflect and owned iptables rules, but tailscaled is offline' <<< "${OFFLINE_WARN}"
grep -q '^iptables -D FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
if grep -q 'surge-reflect' "${MOCK_IPT_STORE}"; then
  echo "FAIL: commented surge-reflect rules remained after offline remove without state file" >&2
  exit 1
fi
grep -qxF -- '-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -j ACCEPT' "${MOCK_IPT_STORE}"
grep -qxF -- '-C FORWARD -i ts-alt0 -o ts-alt0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment user-custom -j ACCEPT' "${MOCK_IPT_STORE}"
grep -q '^PENDING_ROUTE_REMOVE=10.7.0.1/32$' "${STATE_FILE}"
PENDING_STATUS="$("${SCRIPT}" status)"
grep -q 'Pending Clean: route 10.7.0.1/32' <<< "${PENDING_STATUS}"
if MOCK_TS_OFFLINE="1" "${INSTALLER}" --uninstall >/dev/null 2>&1; then
  echo "FAIL: --uninstall exited 0 when route cleanup was incomplete (offline)" >&2
  exit 1
fi
UNINST_PENDING="$(MOCK_TS_OFFLINE="1" "${INSTALLER}" --uninstall 2>&1 || true)"
grep -q 'WARNING: tailscaled was offline or route withdrawal failed during uninstall; 10.7.0.1/32 is still advertised' <<< "${UNINST_PENDING}"
grep -q 'cleanup is INCOMPLETE' <<< "${UNINST_PENDING}"
[[ -f "${STATE_FILE}" ]]

# Legacy upgrade cleanup: pre-v1.3.1 state file with uncommented IPT_RULE is cleaned on apply and empty dir removed
: > "${MOCK_IPT_STORE}"
echo "-C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.77 -d 100.64.1.77 -j ACCEPT" >> "${MOCK_IPT_STORE}"
mkdir -p "$(dirname "${STATE_FILE}")"
printf 'NFT_OWNED=1\nIPT_RULE=FORWARD|tailscale0|100.64.1.77\n' > "${STATE_FILE}"
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
if grep -q '100.64.1.77' "${MOCK_IPT_STORE}"; then
  echo "FAIL: legacy uncommented rule from old state file was not cleaned on upgrade apply" >&2
  exit 1
fi
[[ ! -e "${STATE_FILE}" && ! -d "$(dirname "${STATE_FILE}")" ]]
echo "PASS 17: kernel comment ownership survives SIGKILL/missing state, preserves user rules, and handles legacy upgrade"

# Test 18: Partial failure rollback (fresh apply + update apply, iptables failure + tailscale set failure)
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
rm -f "${STATE_FILE}" "${MOCK_NFT_DUMP}"
# 18a: Failure during second iptables rule rolls back first rule and newly created nft table, preserves ip_forward
ROLLBACK_IPT_ERR="$(MOCK_IPT_FAIL_IP="100.64.1.3" IOS_IP="100.64.1.2,100.64.1.3" "${SCRIPT}" 2>&1 || true)"
if MOCK_IPT_FAIL_IP="100.64.1.3" IOS_IP="100.64.1.2,100.64.1.3" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: apply succeeded despite iptables failure" >&2
  exit 1
fi
grep -q 'ERROR: apply failed during iptables hairpin setup' <<< "${ROLLBACK_IPT_ERR}"
grep -q 'ROLLBACK: removed 1 newly inserted iptables hairpin rule' <<< "${ROLLBACK_IPT_ERR}"
grep -q 'ROLLBACK: deleted newly created nftables table ip surge_reflect' <<< "${ROLLBACK_IPT_ERR}"
grep -q 'net.ipv4.ip_forward .* was intentionally preserved' <<< "${ROLLBACK_IPT_ERR}"
[[ ! -f "${MOCK_NFT_DUMP}" ]]
[[ ! -s "${MOCK_IPT_STORE}" ]]

# 18b: Failure during tailscale set on update restores previous nft table and removes newly added iptables rule
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
rm -f "${STATE_FILE}" "${MOCK_NFT_DUMP}"
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q 'dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
ROLLBACK_TS_ERR="$(MOCK_TS_SET_FAIL="1" IOS_IP="100.64.1.8" "${SCRIPT}" 2>&1 || true)"
if MOCK_TS_SET_FAIL="1" IOS_IP="100.64.1.8" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: apply succeeded despite tailscale set failure" >&2
  exit 1
fi
grep -q 'ERROR: apply failed during tailscale route advertisement' <<< "${ROLLBACK_TS_ERR}"
grep -q 'ROLLBACK: removed 1 newly inserted iptables hairpin rule' <<< "${ROLLBACK_TS_ERR}"
grep -q 'ROLLBACK: restored previous nftables table ip surge_reflect' <<< "${ROLLBACK_TS_ERR}"
grep -q 'dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
if grep -q '100.64.1.8' "${MOCK_NFT_DUMP}"; then
  echo "FAIL: rolled-back nft table still contained failed IP 100.64.1.8" >&2
  exit 1
fi
grep -qxF -- '-C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT' "${MOCK_IPT_STORE}"
if grep -q '100.64.1.8' "${MOCK_IPT_STORE}"; then
  echo "FAIL: rolled-back iptables still contained failed IP 100.64.1.8" >&2
  exit 1
fi
echo "PASS 18: partial apply failures safely roll back nft/iptables and preserve prior service & ip_forward"

# Test 19: Reject reflector host's own IP as IOS_IP, support IOS_IP-free remove, and uninstall orphan cleanup when service is inactive
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
rm -f "${STATE_FILE}" "${MOCK_NFT_DUMP}"
for self_ip in "100.64.0.10" "100.64.1.2,100.64.0.10"; do
  SELF_ERR="$(IOS_IP="${self_ip}" "${SCRIPT}" 2>&1 || true)"
  if IOS_IP="${self_ip}" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: accepted reflector host's own IP in '${self_ip}'" >&2
    exit 1
  fi
  grep -q "is this reflector host's own Tailscale IP" <<< "${SELF_ERR}"
done
if grep -q '^nft -f -$' "${LOG_FILE}"; then
  echo "FAIL: mutated nft after rejecting self IP" >&2
  exit 1
fi

# IOS_IP-free remove works cleanly
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
[[ ! -e "${STATE_FILE}" ]]
: > "${LOG_FILE}"
env -u IOS_IP "${SCRIPT}" remove >/dev/null
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT$' "${LOG_FILE}"
[[ ! -s "${MOCK_IPT_STORE}" ]]

# install.sh --uninstall cleans orphaned kernel rules even when systemd service is inactive
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
rm -f "${MOCK_SVC_ACTIVE}"
: > "${LOG_FILE}"
"${INSTALLER}" --uninstall >/dev/null
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
[[ ! -f "${MOCK_NFT_DUMP}" ]]
[[ ! -s "${MOCK_IPT_STORE}" ]]
echo "PASS 19: self-IP rejected, IOS_IP-free remove works, and --uninstall cleans inactive orphans"

# Test 20: Uninstall withdraws lingering route even when kernel rules are gone, and install.sh rolls back failed updates
# 20a: Service inactive, nft/iptables already gone, but Tailscale prefs still advertise 10.7.0.1/32 + pending/HA route
rm -f "${STATE_FILE}" "${MOCK_NFT_DUMP}" "${MOCK_SVC_ACTIVE}"
: > "${MOCK_IPT_STORE}"
: > "${LOG_FILE}"
export MOCK_TS_PREFS_FILE="${TMPDIR}/prefs.state.json"
printf '%s\n' '{"AdvertiseRoutes":["192.168.50.0/24","10.7.0.1/32"]}' > "${MOCK_TS_PREFS_FILE}"
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.50.0/24"]}}'
UNINST_ROUTE_OUT="$("${INSTALLER}" --uninstall 2>&1)"
grep -q '^tailscale set --advertise-routes=192.168.50.0/24$' "${LOG_FILE}"
grep -q 'Uninstalled surge-reflect.service and removed installed files.' <<< "${UNINST_ROUTE_OUT}"
if grep -q '10.7.0.1/32' "${MOCK_TS_PREFS_FILE}"; then
  echo "FAIL: lingering 10.7.0.1/32 route was not withdrawn during --uninstall" >&2
  exit 1
fi
# 20b: When route withdrawal fails during --uninstall, exit non-zero and report INCOMPLETE
printf '%s\n' '{"AdvertiseRoutes":["192.168.50.0/24","10.7.0.1/32"]}' > "${MOCK_TS_PREFS_FILE}"
if MOCK_TS_SET_FAIL="1" "${INSTALLER}" --uninstall >/dev/null 2>&1; then
  echo "FAIL: --uninstall exited 0 when tailscale set failed" >&2
  exit 1
fi
UNINST_FAIL_OUT="$(MOCK_TS_SET_FAIL="1" "${INSTALLER}" --uninstall 2>&1 || true)"
grep -q 'cleanup is INCOMPLETE' <<< "${UNINST_FAIL_OUT}"
rm -f "${MOCK_TS_PREFS_FILE}" "${STATE_FILE}"
rmdir "$(dirname "${STATE_FILE}")" 2>/dev/null || true
unset MOCK_TS_PREFS_FILE

# 20b2: When nft delete fails during --uninstall, detect leftover kernel rules and exit non-zero
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
rm -f "${MOCK_SVC_ACTIVE}"
if MOCK_NFT_DELETE_FAIL="1" "${INSTALLER}" --uninstall >/dev/null 2>&1; then
  echo "FAIL: --uninstall exited 0 when nft delete failed" >&2
  exit 1
fi
NFT_DEL_FAIL_OUT="$(MOCK_NFT_DELETE_FAIL="1" "${INSTALLER}" --uninstall 2>&1 || true)"
grep -q 'WARNING: kernel nftables or iptables rules for surge-reflect still remain' <<< "${NFT_DEL_FAIL_OUT}"
grep -q 'cleanup is INCOMPLETE' <<< "${NFT_DEL_FAIL_OUT}"
rm -f "${MOCK_NFT_DUMP}"
: > "${MOCK_IPT_STORE}"

# 20b3: Fresh initial install cleans up newly written files when systemctl enable fails
rm -f "${BIN_DST}" "${SERVICE_DST}" "${MOCK_SVC_ACTIVE}"
FRESH_FAIL_OUT="$(MOCK_ENABLE_FAIL="1" "${INSTALLER}" "100.64.1.2" 2>&1 || true)"
if MOCK_ENABLE_FAIL="1" "${INSTALLER}" "100.64.1.2" >/dev/null 2>&1; then
  echo "FAIL: fresh install exited 0 when systemctl enable failed" >&2
  exit 1
fi
grep -q 'ROLLBACK: removed newly installed script/unit files after failed initial install.' <<< "${FRESH_FAIL_OUT}"
[[ ! -e "${BIN_DST}" && ! -e "${SERVICE_DST}" ]]

# 20c: install.sh rejects self-IP BEFORE stopping active service, and rolls back failed restart to previous unit & script
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":[]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null}}'
"${INSTALLER}" "100.64.1.2" >/dev/null
grep -q '^Environment=IOS_IP=100.64.1.2$' "${SERVICE_DST}"
echo '# sentinel-old-script' >> "${BIN_DST}"

: > "${LOG_FILE}"
if "${INSTALLER}" "100.64.0.10" >/dev/null 2>&1; then
  echo "FAIL: install.sh accepted reflector host self-IP" >&2
  exit 1
fi
if grep -q '^systemctl stop ' "${LOG_FILE}"; then
  echo "FAIL: install.sh stopped active service before rejecting self-IP" >&2
  exit 1
fi

export MOCK_RESTART_FAIL_ONCE_FILE="${TMPDIR}/fail_once"
touch "${MOCK_RESTART_FAIL_ONCE_FILE}"
ROLLBACK_INST_OUT="$("${INSTALLER}" "100.64.2.9" 2>&1 || true)"
if touch "${MOCK_RESTART_FAIL_ONCE_FILE}" && "${INSTALLER}" "100.64.2.9" >/dev/null 2>&1; then
  echo "FAIL: install.sh exited 0 after failed update restart" >&2
  exit 1
fi
unset MOCK_RESTART_FAIL_ONCE_FILE
grep -q 'ROLLBACK: restored previous script/unit and restarted surge-reflect.service.' <<< "${ROLLBACK_INST_OUT}"
grep -q '^Environment=IOS_IP=100.64.1.2$' "${SERVICE_DST}"
grep -q '^# sentinel-old-script$' "${BIN_DST}"
[[ -f "${MOCK_SVC_ACTIVE}" ]]

# 20d: Failure during systemctl enable also rolls back previous script/unit and restarts service
ENABLE_FAIL_OUT="$(MOCK_ENABLE_FAIL="1" "${INSTALLER}" "100.64.2.9" 2>&1 || true)"
if MOCK_ENABLE_FAIL="1" "${INSTALLER}" "100.64.2.9" >/dev/null 2>&1; then
  echo "FAIL: install.sh exited 0 when systemctl enable failed" >&2
  exit 1
fi
grep -q 'ERROR: install/update failed during systemctl enable.' <<< "${ENABLE_FAIL_OUT}"
grep -q 'ROLLBACK: restored previous script/unit and restarted surge-reflect.service.' <<< "${ENABLE_FAIL_OUT}"
grep -q '^Environment=IOS_IP=100.64.1.2$' "${SERVICE_DST}"
grep -q '^# sentinel-old-script$' "${BIN_DST}"
[[ -f "${MOCK_SVC_ACTIVE}" ]]
echo "PASS 20: --uninstall withdraws lingering routes (exits non-zero on failure) and failed updates restore previous service"

echo "ALL TESTS PASSED"
