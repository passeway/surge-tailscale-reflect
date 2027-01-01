---
name: surge-tailscale-reflect
description: Deploy, verify, troubleshoot, or roll back a Tailscale external reflector that replaces Surge's removed [IP Rewrite] reflect loopback (Surge iOS 6.2.0+ / Mac 6.13.0+) and LocalDevVPN, so 10.7.0.1 traffic (e.g. SideStore refresh) works while Surge stays the only VPN. Use when the user asks to set this up for Surge, fix 10.7.0.1 loopback refresh, or remove it.
---

# Surge Tailscale External Reflector — Agent Skill

You are the user's personal AI assistant. This repository is a skill for you: read it and guide or execute the setup directly rather than only explaining concepts. Human-facing documentation is in `README.md`; this file is your operating procedure.

## Surge MCP capability

Surge iOS 6.0.0+ / Mac 6.11.0+ exposes a built-in MCP server (`POST /v1/mcp` when `http-api` and `http-api-mcp = true` are enabled). If the user's Surge MCP is connected:
- **Reading & editing profile sections**: Surge MCP supports incremental section-level profile editing (`get_profile_section` / `replace_profile_section` with revision checks, automatic validation, and hot reload), as well as status inspection, rule-match evaluation for `10.7.0.1`, and module toggling.
- **Safety rules when editing via MCP**: Always read the target section first (`[General]`, `[Tailscale <section-name>]`, `[Rule]`), show the exact minimal diff to the user and get approval before calling `replace_profile_section`, preserve existing fields verbatim, and **never echo back `auth-key`**. If MCP is not connected (or returns `403`), fall back to giving the user exact GUI steps / config snippets to paste.

## What this solves

Surge iOS 6.2.0+ / Mac 6.13.0+ removed the `reflect` action from `[IP Rewrite]`; legacy `10.7.0.1 = reflect` lines remain parsed without error but do nothing. Anything relying on the `10.7.0.1` loopback (commonly SideStore refresh) otherwise falls back to LocalDevVPN, which occupies iOS's single VPN slot (kicking Surge off) and is delisted from the App Store.

The fix: an always-on Linux host on the same Tailnet advertises `10.7.0.1/32` and reflects matching packets from the iPhone back to the iPhone via nftables DNAT + SNAT.

Key mechanism to keep straight: Tailscale subnet routing only picks the next-hop device; it never rewrites IP headers, and there is no NAT rewrite feature in the Tailscale admin console or ACL. Having the iPhone advertise `10.7.0.1/32` itself does not form a loopback. The address rewrite on the Linux host is essential.

## Before changing anything

1. **Verify prerequisites first**:
   - iPhone running Surge iOS **6.2.0+** (or 6.1.0+ if testing ahead of upgrade; requires native `[Tailscale <section-name>]`, `allow-peer-access`, and `peer-passthrough-ports`), with its embedded Tailscale policy online.
   - An always-on Linux host on the same Tailnet with `tailscale`, `nftables` (`nft`), `systemd`, and `python3` (or `jq`).
   - If either prerequisite is missing (for example, `tailscale` is not installed on the Linux host yet), stop and tell the user clearly instead of improvising unsupported workarounds.
2. **Show exact changes and get approval** before modifying the server or asking the user to alter Surge config, unless they already asked you to execute directly. Never ask the user to send a `sudo` password.
3. **Recon read-only first**:
   - Reflector host: `command -v tailscale nft iptables python3 jq`, `tailscale ip -4`, approved routes (`tailscale status --self --json` -> `Self.PrimaryRoutes`), `sysctl -n net.ipv4.ip_forward`, and whether Docker/ufw/firewalld sets `FORWARD DROP`.
   - iPhone / Surge: iPhone's Tailscale IPv4 (`IOS_IP`), the `[Proxy]` policy name (e.g., `MyTailscale`), its linked `[Tailscale <section-name>]` block, existing `[General]` (`tun-included-routes`, `tun-excluded-routes`, `ipv6-vif`), and top `[Rule]` entries. Warn the user to mask `auth-key` when pasting config snippets.
4. **Always merge, never clobber**:
   - Never overwrite existing approved Tailscale subnet routes with only `10.7.0.1/32`.
   - Never replace the user's `[Tailscale <section-name>]` block wholesale; preserve `auth-key`, `hostname`, and other fields verbatim, and never print `auth-key` back.
   - Never overwrite existing `tun-included-routes`; merge with commas in main profile or use `%INSERT% 10.7.0.1/32` in `surge-reflect.sgmodule`.

## Deploy

1. **Reflector host**:
   - Copy `surge-reflect.sh`, `surge-reflect.service`, and `install.sh` to the Linux reflector host.
   - Run `sudo ./install.sh <IOS_IP>` (supports comma-separated multi-device IPs like `100.64.1.2,100.64.1.3`, or edit `Environment=IOS_IP=...` in `surge-reflect.service` and run `sudo ./install.sh`). Re-running `install.sh` with updated IPs stops the previous service first so stale rules are cleaned cleanly.
   - The script persists `net.ipv4.ip_forward = 1`, waits up to 15s for `tailscaled` IPv4 on boot (with `systemd` `Restart=on-failure` backoff and `PartOf=tailscaled.service`), rejects using the reflector host's own Tailscale IP as `IOS_IP`, enables best-effort `ethtool` UDP GRO forwarding (logging an info note if `ethtool` is absent), verifies and deduplicates existing subnet routes from `tailscale debug prefs` (`AdvertiseRoutes`, filtering out Exit Node `0.0.0.0/0` / `::/0`; fails closed if prefs JSON is malformed), auto-detects and verifies the Tailscale interface (override with `TS_IFACE`), atomically loads an independent nft table `ip surge_reflect` + Docker `DOCKER-USER` (or `FORWARD DROP`) hairpin rules tagged with `-m comment --comment surge-reflect`, advertises `10.7.0.1/32` last, and automatically rolls back newly created firewall resources (restoring any prior `surge_reflect` table on update) if a step fails.
2. **Tailscale admin console**:
   - User approves `10.7.0.1/32` under Machines -> reflector host -> subnet routes.
   - Verify with `sudo /usr/local/sbin/surge-reflect.sh status` that `PrimaryRoutes` includes `10.7.0.1/32` before proceeding.
3. **Surge configuration** (show exact lines to the user first):
   - **`[Tailscale <section-name>]`** (main profile, required):
     ```ini
     allow-peer-access = true
     peer-passthrough-ports = 49152-65535
     ```
     - Note to user: setting `peer-passthrough-ports` replaces Surge's defaults (TCP 5900 / UDP 5900-5909 for Apple Screen Sharing). If they use Screen Sharing, include `5900-5909, 49152-65535`.
     - Never include Surge's own local service ports (such as HTTP API `6171`), and flag that `49152-65535` bypasses Surge's rule engine for tailnet peer traffic on those ephemeral ports (needed for SideStore lockdownd `62078` and dynamic RSD ports).
   - **`[General]` and `[Rule]`** (choose one):
     - **Module approach (recommended)**: use `surge-reflect.sgmodule` (`#!arguments=policy:MyTailscale` parameter table) and set `policy` to the user's actual `[Proxy]` Tailscale policy name (Surge modules can only reference policies already defined in the main profile). It sets `ipv6-vif = off` (flag that this is global), `tun-included-routes = %INSERT% 10.7.0.1/32`, and prepends `IP-CIDR,10.7.0.1/32,{{{policy}}},no-resolve`.
     - **Direct profile approach**: set `ipv6-vif = off`, merge `10.7.0.1/32` into `tun-included-routes`, and place `IP-CIDR,10.7.0.1/32,<policy-name>,no-resolve` near the top of `[Rule]`.
   - **Performance tip (`underlying-proxy`)**: if the reflector host is overseas/high-latency or direct connection suffers packet loss or IPv4/IPv6 flapping, suggest setting `underlying-proxy = <low-latency UDP-capable proxy in the same region>` on the Tailscale `[Proxy]` policy (or enabling `ethtool -K <nic> rx-udp-gro-forwarding on rx-gro-list off` on the Linux reflector).
   - If Surge MCP is connected, run a rule-match check for `10.7.0.1` to verify it resolves to the Tailscale policy.
4. **App side (SideStore example)**:
   - Turn off `Use Local VPN`, set `Device IP` to `10.7.0.1`. Keep iPhone connected to internet-capable Wi-Fi during refresh.

## Verify

1. Confirm LocalDevVPN / WireGuard is off, reload/reconnect Surge once so updated settings and Tailscale routes take effect, then trigger a loopback action (e.g. SideStore Refresh All).
2. On the reflector host, run `sudo /usr/local/sbin/surge-reflect.sh status` (or `sudo nft list table ip surge_reflect`).
3. Counters only increment on the first packet of each connection (conntrack handles subsequent packets), so e.g. `packets 2 bytes 104` on both `prerouting` and `postrouting` confirms a working loopback. Report actual counter values; never claim success from config edits alone.

## Troubleshoot by counter

- **Surge reports `Tailscale session not ready within 30s`**: Surge's embedded Tailscale policy did not finish connecting to the control plane.
  - Check that `allow-peer-access` and `peer-passthrough-ports` are placed inside `[Tailscale <section-name>]` rather than inline on the `[Proxy]` line; check `auth-key` / interactive login; if direct access to `controlplane.tailscale.com` times out, add `underlying-proxy` to the Tailscale policy.
- **Fails, `prerouting` counter is 0**: traffic never reached the reflector.
  - Check `tun-included-routes` includes `10.7.0.1/32`, rule order/match hits the Tailscale policy, `PrimaryRoutes` actually contains `10.7.0.1/32`, Surge's Tailscale node is online, and Surge was reloaded/reconnected after edits.
- **`prerouting` counts, but refresh still fails / `Connection refused (POSIX:61)`**: return path, passthrough, or iOS port drift issue.
  - Check `postrouting` counter, host `FORWARD` policy (Docker / ufw / firewalld / custom nft rules), `allow-peer-access = true` and `peer-passthrough-ports = 49152-65535` inside `[Tailscale <section-name>]` (when active, inbound packets from the reflector IP should not appear in Surge's Recent Requests), app settings (`Use Local VPN` off, `Device IP = 10.7.0.1`), and Wi-Fi connectivity.
  - If logs show sequential port scanning (`49152 -> 49153 -> ...`) returning `Connection refused`, iOS `remotepairingd` likely drifted to a high port after long uptime; ask the user to reboot the iPhone to reset it to `49152`.
- **Loopback succeeds, but refresh is very slow (1-2 min)**:
  - Usually caused by cross-border double-hop transfer of the signed `.ipa` or IPv4/IPv6 endpoint flapping. Recommend chaining the Tailscale policy via a same-region UDP-capable `underlying-proxy`, moving the reflector closer (LAN/domestic host), and enabling `ethtool -K <nic> rx-udp-gro-forwarding on rx-gro-list off`.
- **Loopback succeeds, but downloads fail or stall**: separate Surge proxy/upstream issue, unrelated to the reflector.
- **BariStore note & fallback**: Both SideStore and BariStore are verified working with this setup (Surge iOS 6.100.0 + Ubuntu 24.04.5 LTS). Because BariStore probes ports aggressively (`barismd/BariStore#91`), keep reflector latency low (LAN/domestic host or a same-region UDP-capable `underlying-proxy`) so probing does not time out. Advise the user not to uninstall LocalDevVPN if they still have it installed.

## Rollback

```bash
sudo ./install.sh --uninstall
```

(Or manually run `systemctl disable --now surge-reflect.service`, `sudo /usr/local/sbin/surge-reflect.sh remove`, remove `/etc/systemd/system/surge-reflect.service`, `/usr/local/sbin/surge-reflect.sh`, `/etc/sysctl.d/99-surge-reflect.conf`, `/var/lib/surge-reflect/state`, and run `systemctl daemon-reload`.)

`ExecStop` (and `surge-reflect.sh remove`, which needs no `IOS_IP`) removes the `ip surge_reflect` nft table, cleans only `iptables` rules tagged with `--comment surge-reflect` (surviving `SIGKILL` and never touching untagged user rules), and restores previous approved advertised routes (persisting a pending cleanup marker at `/var/lib/surge-reflect/state` across reboots and warning if `tailscaled` is offline). `install.sh --uninstall` also detects and cleans orphaned kernel rules or lingering routes even if the service was already inactive/failed, and exits non-zero if route cleanup could not complete. Then disable `surge-reflect.sgmodule` (or revert the main profile edits) and revoke the `10.7.0.1/32` approval in the Tailscale admin console.

## References

- Surge Official Manual: https://manual.nssurge.com/
- Original Loon version: https://github.com/freejool/loon-tailscale-reflect
- Original community write-up: https://www.nodeseek.com/post-1161328-1
