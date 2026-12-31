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
  if [[ -n "${MOCK_TS_PREFS_JSON:-}" ]]; then
    printf '%s\n' "${MOCK_TS_PREFS_JSON}"
  else
    exit 1
  fi
elif [[ "$1" == "status" ]]; then
  printf '%s\n' "${MOCK_TS_JSON}"
fi
EOF

cat > "${MOCK_BIN}/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "${MOCK_LOG}"
if [[ "$1" == "-f" && "$2" == "-" ]]; then
  cat > "${MOCK_NFT_DUMP}"
elif [[ "$1" == "list" && "$2" == "ruleset" ]]; then
  printf '%s\n' "${MOCK_NFT_RULESET:-}"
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
  grep -qxF -- "$*" "${MOCK_IPT_STORE}" 2>/dev/null
elif [[ "$1" == "-I" ]]; then
  # Normalize "-I FORWARD 1 ..." to "-C FORWARD ..." for membership checks
  shift 3
  echo "-C FORWARD $*" >> "${MOCK_IPT_STORE}"
elif [[ "$1" == "-D" ]]; then
  shift 2
  if [[ -f "${MOCK_IPT_STORE}" ]]; then
    grep -vxF -- "-C FORWARD $*" "${MOCK_IPT_STORE}" > "${MOCK_IPT_STORE}.tmp" || true
    mv "${MOCK_IPT_STORE}.tmp" "${MOCK_IPT_STORE}"
  fi
fi
EOF

cat > "${MOCK_BIN}/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-o" && "$2" == "route" ]]; then
  echo "1.1.1.1 via 10.0.0.1 dev eth0 src 10.0.0.2 uid 0"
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
  touch "${MOCK_SVC_ACTIVE}"
elif [[ "$1" == "disable" ]]; then
  rm -f "${MOCK_SVC_ACTIVE}"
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
export SKIP_ROOT_CHECK="1"
export TAILSCALE_WAIT_SECS="3"

# Test 1: Reject invalid, octal/leading-zero, loopback, reflect-self, empty list items, and injection IPs
for bad_ip in "100.x.x.x" "999.1.1.1" "100.08.1.2" "100.010.1.2" "10.7.0.1" "127.0.0.1" "0.0.0.0" "100.64.1.2; id" "100.64.1.2," ",100.64.1.2" "100.64.1.2,,100.64.1.3" "100.64.1.2,10.7.0.1" ""; do
  if IOS_IP="${bad_ip}" "${SCRIPT}" >/dev/null 2>&1; then
    echo "FAIL: surge-reflect.sh accepted bad IP '${bad_ip}'" >&2
    exit 1
  fi
done
echo "PASS 1: bad/octal/loopback/injection IOS_IP rejected"

# Test 2: Apply with null PrimaryRoutes + atomic nft transaction + Docker FORWARD DROP + UDP GRO
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
unset MOCK_TS_PREFS_JSON || true
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=10.7.0.1/32$' "${LOG_FILE}"
grep -q '^add table ip surge_reflect$' "${MOCK_NFT_DUMP}"
grep -q '^flush table ip surge_reflect$' "${MOCK_NFT_DUMP}"
grep -q 'iifname "tailscale0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
grep -q 'oifname "tailscale0" ip saddr 100.64.1.2 ip daddr 100.64.1.2 counter snat to 100.64.0.10' "${MOCK_NFT_DUMP}"
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
grep -q '^ethtool -K eth0 rx-udp-gro-forwarding on rx-gro-list off$' "${LOG_FILE}"
grep -q '^net.ipv4.ip_forward = 1$' "${SYSCTL_OUT}"
echo "PASS 2: single-device atomic apply + PrimaryRoutes fallback + Docker FORWARD DROP + UDP GRO"

# Test 3: Preserve pending/HA routes via debug prefs AND strip Exit Node default routes (0.0.0.0/0, ::/0)
: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes":["0.0.0.0/0","::/0","192.168.1.0/24","10.10.0.0/24","10.7.0.1/32"]}'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.1.0/24"],"Addrs":["203.0.113.99:41641"]}}'
IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.10.0.0/24,10.7.0.1/32$' "${LOG_FILE}"
echo "PASS 3: pending & HA routes preserved while Exit Node 0.0.0.0/0 and ::/0 filtered"

# Test 4: Multi-device support (comma-separated, whitespace trimmed, deduplicated) + full remove
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
IOS_IP="100.64.1.2, 100.64.1.3, 100.64.1.2" "${SCRIPT}" >/dev/null
[[ "$(grep -c 'dnat to 100.64.1.2' "${MOCK_NFT_DUMP}")" -eq 1 ]]
[[ "$(grep -c 'dnat to 100.64.1.3' "${MOCK_NFT_DUMP}")" -eq 1 ]]
[[ "$(grep -c 'snat to 100.64.0.10' "${MOCK_NFT_DUMP}")" -eq 2 ]]
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
grep -q '^iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.3 -d 100.64.1.3 -j ACCEPT$' "${LOG_FILE}"

: > "${LOG_FILE}"
IOS_IP="100.64.1.2,100.64.1.3" "${SCRIPT}" remove >/dev/null
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
grep -q '^iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.3 -d 100.64.1.3 -j ACCEPT$' "${LOG_FILE}"
grep -q '^tailscale set --advertise-routes=192.168.1.0/24,10.10.0.0/24$' "${LOG_FILE}"
echo "PASS 4: multi-device apply, dedup, and full remove work"

# Test 5: Boot-time retry waits for tailscale ip -4 to become ready
: > "${LOG_FILE}"
export MOCK_TS_RETRY_FILE="${TMPDIR}/retry.cnt"
echo "2" > "${MOCK_TS_RETRY_FILE}"
IOS_IP="100.64.1.2" TAILSCALE_WAIT_SECS="4" "${SCRIPT}" >/dev/null
rm -f "${MOCK_TS_RETRY_FILE}"
unset MOCK_TS_RETRY_FILE
echo "PASS 5: wait_for_host_ip retry succeeds after transient offline"

# Test 6: Remove exits cleanly even when tailscaled is already stopped/offline
: > "${LOG_FILE}"
MOCK_TS_OFFLINE="1" IOS_IP="100.64.1.2" "${SCRIPT}" remove >/dev/null 2>&1
grep -q '^nft delete table ip surge_reflect$' "${LOG_FILE}"
if grep -q '^tailscale set ' "${LOG_FILE}"; then
  echo "FAIL: remove called tailscale set while offline" >&2
  exit 1
fi
echo "PASS 6: remove handles offline tailscaled gracefully"

# Test 7: Status parses quoted Environment="IOS_IP=...", masks public Addrs, warns on nft forward drop
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["10.7.0.1/32"],"Addrs":["203.0.113.99:41641"]}}'
export MOCK_NFT_RULESET='table inet filter { chain forward { type filter hook forward priority 0; policy drop; } }'
STATUS_OK="$("${SCRIPT}" status)"
grep -q 'TS Interface : tailscale0' <<< "${STATUS_OK}"
grep -q 'iOS IP(s)    : 100.64.9.9,100.64.9.10' <<< "${STATUS_OK}"
grep -q 'Reflector IP : 100.64.0.10' <<< "${STATUS_OK}"
grep -q 'Route Status : APPROVED' <<< "${STATUS_OK}"
grep -q 'UDP GRO Fwd  : on (eth0)' <<< "${STATUS_OK}"
grep -q "WARNING: detected an nftables forward chain with 'policy drop'" <<< "${STATUS_OK}"
if grep -q '203.0.113.99' <<< "${STATUS_OK}"; then
  echo "FAIL: status leaked public IP from Addrs!" >&2
  exit 1
fi
unset MOCK_NFT_RULESET
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":null,"Addrs":["203.0.113.99:41641"]}}'
STATUS_PENDING="$("${SCRIPT}" status)"
grep -q 'Route Status : PENDING APPROVAL' <<< "${STATUS_PENDING}"
echo "PASS 7: status handles quoted unit env, masks Addrs, detects nft forward drop"

# Test 8: install.sh full lifecycle (reject bad IP, fresh multi-device install, safe update, uninstall)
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

# Uninstall removes all installed artifacts
mkdir -p "$(dirname "${SYSCTL_DST}")"
touch "${SYSCTL_DST}"
: > "${LOG_FILE}"
"${INSTALLER}" --uninstall >/dev/null
grep -q '^systemctl disable --now surge-reflect.service$' "${LOG_FILE}"
[[ ! -e "${SERVICE_DST}" && ! -e "${BIN_DST}" && ! -e "${SYSCTL_DST}" ]]
echo "PASS 8: install.sh multi-device, safe IP update, and --uninstall work"

# Test 9: Static validation of sgmodule and systemd unit consistency
grep -q '^#!arguments=policy:MyTailscale$' "${REPO_DIR}/surge-reflect.sgmodule"
grep -q '^IP-CIDR,10.7.0.1/32,{{{policy}}},no-resolve$' "${REPO_DIR}/surge-reflect.sgmodule"
grep -q '^After=network-online.target tailscaled.service' "${REPO_DIR}/surge-reflect.service"
grep -q '^Wants=network-online.target tailscaled.service$' "${REPO_DIR}/surge-reflect.service"
grep -q '^ExecStart=/usr/local/sbin/surge-reflect.sh$' "${REPO_DIR}/surge-reflect.service"
grep -q '^ExecStop=/usr/local/sbin/surge-reflect.sh remove$' "${REPO_DIR}/surge-reflect.service"
echo "PASS 9: sgmodule and systemd unit static checks passed"

# Test 10: Pure awk fallback handles compact empty "[]", single-line arrays, and Exit Node filtering
NO_PY_BIN="${TMPDIR}/nopy"
mkdir -p "${NO_PY_BIN}"
for tool in bash awk grep sed cat head tr tailscale nft sysctl iptables ip ethtool; do
  tpath="$(command -v "${tool}" || true)"
  [[ -n "${tpath}" ]] && ln -sf "${tpath}" "${NO_PY_BIN}/${tool}"
done
: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes": [], "OtherList": ["should-not-leak"]}'
PATH="${NO_PY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=10.7.0.1/32$' "${LOG_FILE}"

: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{"AdvertiseRoutes": ["0.0.0.0/0", "::/0", "192.168.50.0/24", "10.7.0.1/32"], "OtherList": ["should-not-leak"]}'
PATH="${NO_PY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.50.0/24,10.7.0.1/32$' "${LOG_FILE}"
echo "PASS 10: pure awk fallback handles compact empty/single-line JSON & Exit Node filtering"

# Test 11: Dynamic Tailscale interface detection, missing iface rejection, and invalid TS_IFACE rejection
: > "${LOG_FILE}"
: > "${MOCK_IPT_STORE}"
MOCK_TS_IFACE_NAME="ts0" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q 'iifname "ts0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter dnat to 100.64.1.2' "${MOCK_NFT_DUMP}"
grep -q '^iptables -I FORWARD 1 -i ts0 -o ts0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT$' "${LOG_FILE}"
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
echo "PASS 11: dynamic TS_IFACE detection, missing iface check, and injection rejection work"

# Test 12: jq fallback propagates parse errors (falls back to PrimaryRoutes; aborts if both corrupted)
JQ_ONLY_BIN="${TMPDIR}/jqonly"
mkdir -p "${JQ_ONLY_BIN}"
for tool in bash awk grep sed cat head tr tailscale nft sysctl iptables ip ethtool flock mkdir dirname; do
  tpath="$(command -v "${tool}" || true)"
  [[ -n "${tpath}" ]] && ln -sf "${tpath}" "${JQ_ONLY_BIN}/${tool}"
done
cat > "${JQ_ONLY_BIN}/jq" <<'EOF'
#!/usr/bin/env bash
input="$(cat)"
if [[ "${input}" == *"{broken"* ]]; then
  echo "parse error" >&2
  exit 5
fi
if [[ "$*" == *".Self.PrimaryRoutes"* ]]; then
  echo "192.168.99.0/24"
fi
EOF
chmod +x "${JQ_ONLY_BIN}/jq"

: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{broken json'
export MOCK_TS_JSON='{"Self":{"PrimaryRoutes":["192.168.99.0/24"]}}'
PATH="${JQ_ONLY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null
grep -q '^tailscale set --advertise-routes=192.168.99.0/24,10.7.0.1/32$' "${LOG_FILE}"

: > "${LOG_FILE}"
export MOCK_TS_PREFS_JSON='{broken json'
export MOCK_TS_JSON='{broken status json'
if PATH="${JQ_ONLY_BIN}" IOS_IP="100.64.1.2" "${SCRIPT}" >/dev/null 2>&1; then
  echo "FAIL: jq fallback silently clobbered routes on corrupted JSON" >&2
  exit 1
fi
if grep -q '^tailscale set ' "${LOG_FILE}"; then
  echo "FAIL: called tailscale set after JSON parse failure" >&2
  exit 1
fi
echo "PASS 12: jq fallback propagates errors, falls back safely, and never clobbers routes"

# Test 13: Anti-drift contract check between surge-reflect.sh and install.sh validators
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
echo "PASS 13: validate_ipv4 and validate_ios_ip are identical across scripts"

echo "ALL TESTS PASSED"
