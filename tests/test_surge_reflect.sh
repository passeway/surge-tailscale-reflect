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
Environment=IOS_IP=100.64.9.9
EOF

cat > "${MOCK_BIN}/tailscale" <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >> "${MOCK_LOG}"
if [[ "$1" == "ip" && "$2" == "-4" ]]; then
  if [[ -n "${MOCK_TS_RETRY_FILE:-}" && -f "${MOCK_TS_RETRY_FILE}" ]]; then
    count="$(cat "${MOCK_TS_RETRY_FILE}")"
    if (( count > 0 )); then
      echo "$(( count - 1 ))" > "${MOCK_TS_RETRY_FILE}"
      exit 0
    fi
  fi
  echo "100.64.0.10"
elif [[ "$1" == "status" ]]; then
  printf '%s\n' "${MOCK_TS_JSON}"
fi
EOF

cat > "${MOCK_BIN}/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "${MOCK_LOG}"
if [[ "$1" == "-f" && "$2" == "-" ]]; then
  cat > "${MOCK_NFT_DUMP}"
elif [[ "$1" == "list" ]]; then
  cat "${MOCK_NFT_DUMP}" 2>/dev/null || true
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
if [[ "$1" == "-S" ]]; then
  echo "-P FORWARD DROP"
elif [[ "$1" == "-C" ]]; then
  [[ -f "${MOCK_IPT_FLAG}" ]]
elif [[ "$1" == "-I" ]]; then
  touch "${MOCK_IPT_FLAG}"
elif [[ "$1" == "-D" ]]; then
  rm -f "${MOCK_IPT_FLAG}"
fi
EOF

cat > "${MOCK_BIN}/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-o" && "$2" == "route" ]]; then
  echo "1.1.1.1 via 10.0.0.1 dev eth0 src 10.0.0.2 uid 0"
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
  touch "${MOCK_SVC_ACTIVE}"
elif [[ "$1" == "disable" ]]; then
  rm -f "${MOCK_SVC_ACTIVE}"
fi
EOF

chmod +x "${MOCK_BIN}"/*

export PATH="${MOCK_BIN}:${PATH}"
export MOCK_LOG="${LOG_FILE}"
export MOCK_NFT_DUMP="${TMPDIR}/nft.rules"
export MOCK_IPT_FLAG="${TMPDIR}/ipt.present"
export MOCK_SVC_ACTIVE="${TMPDIR}/svc.active"
export SYSCTL_FILE="${SYSCTL_OUT}"
export SERVICE_FILE="${SVC_FILE}"
export SKIP_ROOT_CHECK="1"
export TAILSCALE_WAIT_SECS="3"

# Test 1: Reject invalid, octal/leading-zero, loopback, reflect-self, and injection IPs
for bad_ip in "100.x.x.x" "999.1.1.1" "100.08.1.2" "100.010.1.2" "10.7.0.1" "127.0.0.1" "0.0.0.0" "100.64.1.2; id" ""; do
  if IOS_IP="${bad_ip}" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: surge-reflect.sh accepted bad IP '${bad_ip}'" >&2
    exit 1
  fi
done
echo "PASS 1: bad/octal/loopback/injection IOS_IP rejected"

# Test 2: Apply with null PrimaryRoutes + Docker FORWARD DROP + UDP GRO
: > "${LOG_FILE}"
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=10.7.0.1/32$' "${LOG_FILE}"
grep -q 'iifname "tailscale0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
grep -q 'oifname "tailscale0" ip saddr 100.64.1.2 ip daddr 100.64.1.2 counter snat to 100.64.0.10' "${MOCK_NFT_DUMP}"
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
grep -q '^ethtool -K eth0 rx-udp-gro-forwarding on rx-gro-list off$' "${LOG_FILE}"
grep -q '^net.ipv4.ip_forward = 1$' "${SYSCTL_OUT}"
echo "PASS 2: apply with null PrimaryRoutes + Docker FORWARD DROP + UDP GRO"

# Test 3: Apply preserving existing routes and deduplicating 10.7.0.1/32
: > "${LOG_FILE}"
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.1.0/24","10.7.0.1/32","10.0.0.0/24"],"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.0.0.0/24,10.7.0.1/32$' "${LOG_FILE}"
echo "PASS 3: existing PrimaryRoutes preserved & deduplicated"

# Test 4: Boot-time retry waits for tailscale ip -4 to become ready
: > "${LOG_FILE}"
export MOCK_TS_RETRY_FILE="${TMPDIR}/retry.cnt"
echo "2" > "${MOCK_TS_RETRY_FILE}"
IOS_IP="100.64.1.2" TAILSCALE_WAIT_SECS="4" "${SCRIPT}" >/dev/null
rm -f "${MOCK_TS_RETRY_FILE}"
unset MOCK_TS_RETRY_FILE
echo "PASS 4: wait_for_host_ip retry succeeds after transient offline"

# Test 5: Remove restores routes and cleans iptables + nft table
: > "${LOG_FILE}"
IOS_IP="100.64.1.2" "${SCRIPT}" remove >/dev/null
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.0.0.0/24$' "${LOG_FILE}"
echo "PASS 5: remove restores routes & cleans rules"

# Test 6: Status prints APPROVED/PENDING without leaking public Addrs
STATUS_OK="$("${SCRIPT}" status)"
grep -q 'iPhone IP    : 100.64.9.9' <<< "${STATUS_OK}"
grep -q 'Reflector IP : 100.64.0.10' <<< "${STATUS_OK}"
grep -q 'Route Status : APPROVED' <<< "${STATUS_OK}"
grep -q 'UDP GRO Fwd  : on (eth0)' <<< "${STATUS_OK}"
if grep -q '203.0.113.99' <<< "${STATUS_OK}"; then
  echo "FAIL: status leaked public IP from Addrs!" >&2
  exit 1
fi
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
STATUS_PENDING="$("${SCRIPT}" status)"
grep -q 'Route Status : PENDING APPROVAL' <<< "${STATUS_PENDING}"
echo "PASS 6: status masks public Addrs and reports route & GRO state"

# Test 7: install.sh full lifecycle (reject bad IP, fresh install, IP update stops old service first, uninstall)
INST_DIR="${TMPDIR}/inst"
export BIN_DST="${INST_DIR}/sbin/surge-reflect.sh"
export SERVICE_DST="${INST_DIR}/systemd/surge-reflect.service"
export SYSCTL_DST="${INST_DIR}/sysctl/99-surge-reflect.conf"
export SERVICE_FILE="${SERVICE_DST}"

if "${INSTALLER}" "100.08.1.2" >/dev/null 2>&1; then
  echo "FAIL: install.sh accepted octal IP" >&2
  exit 1
fi
if "${INSTALLER}" "10.7.0.1" >/dev/null 2>&1; then
  echo "FAIL: install.sh accepted reflect IP 10.7.0.1" >&2
  exit 1
fi

: > "${LOG_FILE}"
"${INSTALLER}" "100.64.1.2" >/dev/null
grep -q '^Environment=IOS_IP=100.64.1.2$' "${SERVICE_DST}"
grep -q '^systemctl daemon-reload$' "${LOG_FILE}"
grep -q '^systemctl enable surge-reflect.service$' "${LOG_FILE}"
grep -q '^systemctl restart surge-reflect.service$' "${LOG_FILE}"

# Re-install with new IP while service is active: MUST stop old service first!
: > "${LOG_FILE}"
"${INSTALLER}" "100.64.2.9" >/dev/null
grep -q '^systemctl stop surge-reflect.service$' "${LOG_FILE}"
grep -q '^Environment=IOS_IP=100.64.2.9$' "${SERVICE_DST}"
grep -q '^systemctl restart surge-reflect.service$' "${LOG_FILE}"

# Uninstall removes all installed artifacts
mkdir -p "$(dirname "${SYSCTL_DST}")"
touch "${SYSCTL_DST}"
: > "${LOG_FILE}"
"${INSTALLER}" --uninstall >/dev/null
grep -q '^systemctl disable --now surge-reflect.service$' "${LOG_FILE}"
[[ ! -e "${SERVICE_DST}" && ! -e "${BIN_DST}" && ! -e "${SYSCTL_DST}" ]]
echo "PASS 7: install.sh install, safe IP update, and --uninstall work"

echo "ALL TESTS PASSED"
