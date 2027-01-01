#!/usr/bin/env bash
# Real kernel nftables/iptables integration test inside an isolated Linux network namespace.
# Only mocks `tailscale` and `ethtool`; executes real `ip`, `nft`, `iptables`, and `sysctl`
# inside a throwaway netns without touching host network rules or host /etc files.
#
# Usage:
#   sudo bash tests/test_netns_integration.sh
#   sudo bash tests/test_netns_integration.sh --require-root   # fail instead of skipping without root
set -euo pipefail

REQUIRE_ROOT=0
if [[ "${1:-}" == "--require-root" ]]; then
  REQUIRE_ROOT=1
elif (( $# > 0 )); then
  echo "Usage: $0 [--require-root]" >&2
  exit 1
fi

if (( EUID != 0 )); then
  if (( REQUIRE_ROOT == 1 )); then
    echo "FAIL: --require-root set, but current user is not root." >&2
    exit 1
  fi
  echo "SKIP: netns integration tests require root (run with sudo)."
  exit 0
fi

for cmd in ip nft iptables sysctl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "FAIL: missing required system binary for netns test: ${cmd}" >&2
    exit 1
  fi
done

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${REPO_DIR}/surge-reflect.sh"
NS="sr-netns-$$"
TMPDIR="$(mktemp -d)"

cleanup() {
  ip netns del "${NS}" 2>/dev/null || true
  rm -rf "${TMPDIR}"
}
on_err() {
  echo "FAIL: netns test failed at line ${1}: ${2}" >&2
}
trap cleanup EXIT
trap 'on_err "${LINENO}" "${BASH_COMMAND}"' ERR

ip netns add "${NS}"

run_ns() {
  ip netns exec "${NS}" "$@"
}

# Create dummy interfaces inside the isolated netns
run_ns ip link set lo up
run_ns ip link add tailscale0 type dummy
run_ns ip addr add 100.64.0.10/32 dev tailscale0
run_ns ip link set tailscale0 up
run_ns ip link add ts-custom0 type dummy
run_ns ip link set ts-custom0 up

# Mock only tailscale and ethtool; nft, iptables, ip, and sysctl are real kernel tools
MOCK_BIN="${TMPDIR}/bin"
mkdir -p "${MOCK_BIN}"

cat > "${MOCK_BIN}/tailscale" <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >> "${MOCK_LOG}"
if [[ "$1" == "ip" && "$2" == "-4" ]]; then
  if [[ "${MOCK_TS_OFFLINE:-0}" == "1" ]]; then
    exit 1
  fi
  echo "100.64.0.10"
elif [[ "$1" == "debug" && "$2" == "prefs" ]]; then
  if [[ "${MOCK_TS_PREFS_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ -n "${MOCK_TS_PREFS_JSON:-}" ]]; then
    printf '%s\n' "${MOCK_TS_PREFS_JSON}"
  else
    printf '%s\n' '{"AdvertiseRoutes":[]}'
  fi
elif [[ "$1" == "status" ]]; then
  if [[ -n "${MOCK_TS_JSON:-}" ]]; then
    printf '%s\n' "${MOCK_TS_JSON}"
  else
    printf '%s\n' '{"Self":{"PrimaryRoutes":["10.7.0.1/32"]}}'
  fi
elif [[ "$1" == "set" ]]; then
  if [[ "${MOCK_TS_SET_FAIL:-0}" == "1" ]]; then
    echo "mock tailscale set failure" >&2
    exit 1
  fi
fi
EOF

cat > "${MOCK_BIN}/ethtool" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

chmod +x "${MOCK_BIN}"/*

NS_ENV=(
  "PATH=${MOCK_BIN}:${PATH}"
  "MOCK_LOG=${TMPDIR}/calls.log"
  "SYSCTL_FILE=${TMPDIR}/99-surge-reflect.conf"
  "SERVICE_FILE=${TMPDIR}/surge-reflect.service"
  "LOCK_FILE=${TMPDIR}/surge-reflect.lock"
  "STATE_FILE=${TMPDIR}/surge-reflect.state"
  "ENABLE_UDP_GRO=0"
  "TAILSCALE_WAIT_SECS=2"
)

run_script() {
  run_ns env "${NS_ENV[@]}" "$@" "${SCRIPT}"
}

run_script_mode() {
  local mode="$1"
  shift
  run_ns env "${NS_ENV[@]}" "$@" "${SCRIPT}" "${mode}"
}

# Netns Test 1: Real nftables table + FORWARD DROP hairpin + idempotency
: > "${TMPDIR}/calls.log"
run_ns iptables -P FORWARD DROP
run_script IOS_IP="100.64.1.2,100.64.1.3" >/dev/null

NFT_OUT="$(run_ns nft list table ip surge_reflect)"
grep -q 'iifname "tailscale0" ip saddr 100.64.1.2 ip daddr 10.7.0.1 counter packets 0 bytes 0 dnat to 100.64.1.2' <<< "${NFT_OUT}"
grep -q 'iifname "tailscale0" ip saddr 100.64.1.3 ip daddr 10.7.0.1 counter packets 0 bytes 0 dnat to 100.64.1.3' <<< "${NFT_OUT}"
grep -q 'oifname "tailscale0" ip saddr 100.64.1.2 ip daddr 100.64.1.2 counter packets 0 bytes 0 snat to 100.64.0.10' <<< "${NFT_OUT}"
run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT
run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.3 -d 100.64.1.3 -m comment --comment surge-reflect -j ACCEPT
[[ "$(run_ns sysctl -n net.ipv4.ip_forward)" == "1" ]]

# Idempotent re-apply must not duplicate commented iptables rules
run_script IOS_IP="100.64.1.2,100.64.1.3" >/dev/null
RULE_COUNT="$(run_ns iptables -S FORWARD | awk '
  index($0, "-s 100.64.1.2/32") && index($0, "-d 100.64.1.2/32") &&
  index($0, "-i tailscale0") && index($0, "-o tailscale0") &&
  index($0, "surge-reflect") && index($0, "-j ACCEPT") { c++ }
  END { print c + 0 }
')"
[[ "${RULE_COUNT}" -eq 1 ]]
echo "PASS NETNS 1: real nftables atomic load, commented FORWARD DROP hairpin, and idempotency work"

# Netns Test 2: Preserve pre-existing untagged & custom-comment user iptables rules on remove
run_script_mode remove IOS_IP="100.64.1.2,100.64.1.3" >/dev/null
if run_ns nft list table ip surge_reflect >/dev/null 2>&1; then
  echo "FAIL: nft table still exists after remove" >&2
  exit 1
fi
run_ns iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -j ACCEPT
run_ns iptables -I FORWARD 1 -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment user-custom -j ACCEPT
run_script IOS_IP="100.64.1.2,100.64.1.9" >/dev/null
run_script_mode remove IOS_IP="100.64.1.2,100.64.1.9" >/dev/null
if run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: owned FORWARD rule 100.64.1.2 was not removed" >&2
  exit 1
fi
if run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: owned FORWARD rule 100.64.1.9 was not removed" >&2
  exit 1
fi
run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -j ACCEPT
run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment user-custom -j ACCEPT
run_ns iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -j ACCEPT
run_ns iptables -D FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.9 -d 100.64.1.9 -m comment --comment user-custom -j ACCEPT
echo "PASS NETNS 2: pre-existing untagged & custom-comment user rules are preserved on remove"

# Netns Test 3: Real DOCKER-USER chain preference + stale rule cleanup on IOS_IP change
run_ns iptables -N DOCKER-USER
run_script IOS_IP="100.64.1.2" >/dev/null
run_ns iptables -C DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT
if run_ns iptables -C FORWARD -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: inserted into FORWARD when DOCKER-USER existed" >&2
  exit 1
fi
# Switch IOS_IP without calling remove first: stale 100.64.1.2 rule must be cleaned
run_script IOS_IP="100.64.1.5" >/dev/null
run_ns iptables -C DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.1.5 -d 100.64.1.5 -m comment --comment surge-reflect -j ACCEPT
if run_ns iptables -C DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: stale DOCKER-USER rule 100.64.1.2 was not cleaned on IOS_IP update" >&2
  exit 1
fi
run_script_mode remove IOS_IP="100.64.1.5" >/dev/null
if run_ns iptables -C DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.1.5 -d 100.64.1.5 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: DOCKER-USER rule 100.64.1.5 remained after remove" >&2
  exit 1
fi
echo "PASS NETNS 3: DOCKER-USER preference and stale rule cleanup on IOS_IP update work"

# Netns Test 4: Custom interface (ts-custom0) + offline tailscaled cleanup
run_ns ip addr del 100.64.0.10/32 dev tailscale0
run_ns ip addr add 100.64.0.10/32 dev ts-custom0
run_script IOS_IP="100.64.1.2" >/dev/null
NFT_CUSTOM="$(run_ns nft list table ip surge_reflect)"
grep -q 'iifname "ts-custom0"' <<< "${NFT_CUSTOM}"
run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT

OFFLINE_MSG="$(run_script_mode remove MOCK_TS_OFFLINE=1 IOS_IP="100.64.1.2" 2>&1)"
grep -q 'WARNING: removed surge_reflect and owned iptables rules, but tailscaled is offline' <<< "${OFFLINE_MSG}"
if run_ns nft list table ip surge_reflect >/dev/null 2>&1; then
  echo "FAIL: nft table remained after offline remove" >&2
  exit 1
fi
if run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: ts-custom0 rule remained after offline remove" >&2
  exit 1
fi
grep -q '^PENDING_ROUTE_REMOVE=10.7.0.1/32$' "${TMPDIR}/surge-reflect.state"
PENDING_STATUS="$(run_script_mode status)"
grep -q 'Pending Clean: route 10.7.0.1/32' <<< "${PENDING_STATUS}"
rm -f "${TMPDIR}/surge-reflect.state"
echo "PASS NETNS 4: custom interface cleanup succeeds even when tailscaled is offline"

# Netns Test 5: Fresh apply failure during tailscale set rolls back real nft table & iptables rule
FAIL_FRESH="$(run_script MOCK_TS_SET_FAIL=1 IOS_IP="100.64.1.2" 2>&1 || true)"
if run_script MOCK_TS_SET_FAIL=1 IOS_IP="100.64.1.2" >/dev/null 2>&1; then
  echo "FAIL: fresh apply succeeded despite tailscale set failure" >&2
  exit 1
fi
grep -q 'ROLLBACK: deleted newly created nftables table ip surge_reflect' <<< "${FAIL_FRESH}"
if run_ns nft list table ip surge_reflect >/dev/null 2>&1; then
  echo "FAIL: nft table leaked after failed fresh apply" >&2
  exit 1
fi
if run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: iptables rule leaked after failed fresh apply" >&2
  exit 1
fi
echo "PASS NETNS 5: failed fresh apply cleanly rolls back real nftables and iptables"

# Netns Test 6: Failed update apply restores previous real nftables table & preserves old iptables rule
run_script IOS_IP="100.64.1.2" >/dev/null
FAIL_UPD="$(run_script MOCK_TS_SET_FAIL=1 IOS_IP="100.64.1.8" 2>&1 || true)"
if run_script MOCK_TS_SET_FAIL=1 IOS_IP="100.64.1.8" >/dev/null 2>&1; then
  echo "FAIL: update apply succeeded despite tailscale set failure" >&2
  exit 1
fi
grep -q 'ROLLBACK: restored previous nftables table ip surge_reflect' <<< "${FAIL_UPD}"
RESTORED_NFT="$(run_ns nft list table ip surge_reflect)"
grep -q 'dnat to 100.64.1.2' <<< "${RESTORED_NFT}"
if grep -q '100.64.1.8' <<< "${RESTORED_NFT}"; then
  echo "FAIL: failed IP 100.64.1.8 remained in restored nft table" >&2
  exit 1
fi
run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT
if run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.8 -d 100.64.1.8 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: failed IP 100.64.1.8 remained in DOCKER-USER after rollback" >&2
  exit 1
fi
echo "PASS NETNS 6: failed update restores previous real nftables table and preserves active service"

# Netns Test 7: SIGKILL orphan recovery (missing state file + commented orphans in DOCKER-USER/FORWARD)
run_ns iptables -I DOCKER-USER 1 -i tailscale0 -o tailscale0 -s 100.64.9.9 -d 100.64.9.9 -m comment --comment surge-reflect -j ACCEPT
run_ns iptables -I FORWARD 1 -i ts-custom0 -o ts-custom0 -s 100.64.9.8 -d 100.64.9.8 -m comment --comment surge-reflect -j ACCEPT
run_ns iptables -I DOCKER-USER 1 -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT
rm -f "${TMPDIR}/surge-reflect.state"
run_script IOS_IP="100.64.1.2" >/dev/null
if run_ns iptables -C DOCKER-USER -i tailscale0 -o tailscale0 -s 100.64.9.9 -d 100.64.9.9 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: SIGKILL orphan in DOCKER-USER was not cleaned on apply" >&2
  exit 1
fi
if run_ns iptables -C FORWARD -i ts-custom0 -o ts-custom0 -s 100.64.9.8 -d 100.64.9.8 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: SIGKILL orphan in FORWARD was not cleaned on apply" >&2
  exit 1
fi
rm -f "${TMPDIR}/surge-reflect.state"
run_script_mode remove MOCK_TS_OFFLINE=1 >/dev/null 2>&1
if run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -m comment --comment surge-reflect -j ACCEPT 2>/dev/null; then
  echo "FAIL: commented rule remained after offline remove without state file" >&2
  exit 1
fi
run_ns iptables -C DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT
run_ns iptables -D DOCKER-USER -i ts-custom0 -o ts-custom0 -s 100.64.1.2 -d 100.64.1.2 -j ACCEPT
if run_script IOS_IP="100.64.0.10" >/dev/null 2>&1; then
  echo "FAIL: accepted reflector host's own IP 100.64.0.10" >&2
  exit 1
fi
if run_script MOCK_TS_PREFS_FAIL=1 IOS_IP="100.64.1.2" >/dev/null 2>&1; then
  echo "FAIL: apply proceeded when tailscale debug prefs failed" >&2
  exit 1
fi
if run_ns nft list table ip surge_reflect >/dev/null 2>&1; then
  echo "FAIL: nft table was created despite debug prefs failure" >&2
  exit 1
fi
echo "PASS NETNS 7: SIGKILL orphans, IOS_IP-free remove, self-IP reject, and prefs fail-closed work"

echo "ALL NETNS INTEGRATION TESTS PASSED"
