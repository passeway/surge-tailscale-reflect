<div align="center">

# Surge Tailscale Reflect

**用 Tailscale + Linux `nftables` 外部反射替代 Surge 移除的 `[IP Rewrite] reflect` 与 LocalDevVPN**

让 Surge 始终保持 iOS 唯一 VPN，同时无感完成 SideStore / BariStore 等 `10.7.0.1` 回环刷新

[![CI](https://github.com/passeway/surge-tailscale-reflect/actions/workflows/ci.yml/badge.svg)](https://github.com/passeway/surge-tailscale-reflect/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/passeway/surge-tailscale-reflect?color=2ea44f)](https://github.com/passeway/surge-tailscale-reflect/releases)
[![Surge](https://img.shields.io/badge/Surge%20iOS-6.2.0%2B-3b82f6)](https://manual.nssurge.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-64748b)](LICENSE)

[快速开始](#快速开始) · [Surge 配置](#surge-配置) · [提速技巧](#提速技巧) · [实机效果](#实机效果) · [排障指南](#排障指南) · [卸载回滚](#卸载与回滚)

</div>

---

> [!TIP]
> **内置 AI 助理 Skill**：直接把本仓库交给你的个人 AI 助理并让它阅读 [`SKILL.md`](SKILL.md)，它会按流程完成主机体检、脚本部署指引、Surge 配置生成与计数排障（如已接入 Surge MCP，还可按段落直接读写配置并做规则命中验证）。

## 为什么需要这个项目？

自 **Surge iOS 6.2.0 / Mac 6.13.0** 起，官方移除了 `[IP Rewrite]` 的 `reflect` 动作，旧配置 `10.7.0.1 = reflect` 已不生效。由于 iOS 同时只能激活一个 VPN，切去已下架的 LocalDevVPN 会顶掉 Surge 代理。

本项目借助 Tailnet 中一台常开的 Linux 主机（NAS / 软路由 / VPS）完成外部反射：**Tailscale 路由引流 + `nftables` DNAT/SNAT 折返**，全程保持 Surge 为唯一 VPN。

- **实机验证**：Surge iOS `6.100.0` + Ubuntu `24.04.5 LTS`，**SideStore** 与 **BariStore** 均已稳定完成 IPA 安装/刷新（续期 7 天），刷新期间代理请求与回环并行不冲突。
- **工程特性**：支持单/多设备（iPhone + iPad）、Exit Node 共存零冲突、单事务原子 `nftables` 更新、半程失败安全回滚、`--comment surge-reflect` 内核级防误删清理、开机自动等待与失败重试、内置 `ethtool` UDP GRO 转发加速、脱敏 `status` 诊断。

<details>
<summary><strong>点击展开：工作原理（为什么必须有一台 Linux 反射主机？）</strong></summary>

1. **路由（Tailscale）**：反射主机通告 `10.7.0.1/32` 子网路由并在后台批准，iPhone 的 Surge Tailscale 节点便会将发往 `10.7.0.1` 的包送往该主机。Tailscale 子网路由仅决定下一跳、不改写地址，因此手机自身通告无法形成回环。
2. **反射（nftables）**：数据包抵达反射主机 Tailscale 接口后，独立表 `ip surge_reflect` 执行：
   - `prerouting`：**DNAT** 将目的 `10.7.0.1` 改写为发起设备的 Tailscale IP（`IOS_IP`）；
   - `postrouting`：**SNAT** 将源地址改写为反射主机 Tailscale IP，确保回程对称折返。

</details>

---

## 前提条件

- **iPhone / iPad**：Surge iOS **6.2.0+**（需 `allow-peer-access` 与 `peer-passthrough-ports`），已配置内置 `[Tailscale <section-name>]` 节点并在线，记下设备的 Tailscale IPv4（下文称 `IOS_IP`）。
- **反射主机**：常开 Linux + Tailscale 已入网 + `nftables` + `systemd` + `python3`（或 `jq`）（Debian/Ubuntu：`apt install nftables`；Arch：`pacman -S nftables`）。
- **应用侧（以 SideStore 为例）**：关闭 `Use Local VPN`，`Device IP` 设为 `10.7.0.1`，刷新时保持连接可上网的 Wi-Fi。

---

## 快速开始

<details>
<summary><strong>还没安装 Tailscale？点击展开：Linux 反射主机 & Surge 端接入教程</strong></summary>

#### A. 在 Linux 反射主机安装并登录 Tailscale

1. **安装 `nftables` 与 Tailscale**：
   ```bash
   # Debian / Ubuntu（Arch 请用 pacman -S nftables tailscale）
   sudo apt-get update && sudo apt-get install -y curl nftables

   # 使用 Tailscale 官方安装脚本
   curl -fsSL https://tailscale.com/install.sh | sh
   ```
2. **启动服务并登录同一 Tailnet**：
   ```bash
   sudo systemctl enable --now tailscaled

   # 启动并获取登录链接（若不希望 Tailscale 接管本机 DNS，可追加 --accept-dns=false）
   sudo tailscale up
   ```
   复制终端输出的 `https://login.tailscale.com/...` 链接在浏览器中打开并确认登录。
3. **验证入网并关闭密钥过期**：
   ```bash
   tailscale ip -4
   tailscale status
   ```
   建议在 Tailscale Admin Console → **Machines** → 反射主机右侧菜单中点击 **Disable key expiry**，避免 180 天后反射主机自动离线。

#### B. 在 iOS Surge 中新增内置 Tailscale 节点（如尚未配置）

1. 前往 Tailscale Admin Console → **Settings → Keys → Generate auth key** 生成一个 Auth Key。
2. 在 Surge → **策略** → 新增代理，类型选择 **Tailscale**，填入刚生成的 `auth-key` 并保存（或按下方主配置片段填写 `[Proxy]` 与 `[Tailscale <section-name>]`）。
3. 重载 Surge 待节点上线后，在 Tailscale Admin Console 或反射主机执行 `tailscale status`，记下 **Surge 这个节点分配到的 IPv4（`100.x.x.x`）**——这就是下一步传给 `install.sh` 的 `IOS_IP`。同样建议在后台为该节点开启 **Disable key expiry**。

</details>

### 1. 在反射主机安装服务

```bash
git clone https://github.com/passeway/surge-tailscale-reflect.git
cd surge-tailscale-reflect

# 单设备：100.x.x.x 填 Surge 内置 Tailscale 节点分配到的 IPv4
sudo ./install.sh 100.x.x.x

# 多设备（例如 iPhone + iPad 的 Surge 节点 IP，逗号分隔）
sudo ./install.sh 100.x.x.1,100.x.x.2
```

> [!NOTE]
> - 参数中的 `100.x.x.x` 必须是 **iOS 端 Surge 内置 Tailscale 策略分配到的 IPv4**（可在 Tailscale Admin Console 或反射主机执行 `tailscale status` 查看），**不要填成反射主机自身 IP 或官方 Tailscale App 的 IP**。
> - 脚本会自动开启并持久化 IPv4 转发、每次启动自动开启默认网卡 UDP GRO 转发加速（缺失 `ethtool` 时给出提示）、保留并去重主机现有子网路由（自动过滤 Exit Node 默认路由 `0.0.0.0/0` 与 `::/0`），并在存在 Docker 时优先将 hairpin 放行规则写入持久链 `DOCKER-USER`（否则回退 `FORWARD`）。后续更换或增删设备 IP 时直接重跑 `./install.sh <新IP列表>` 即可无残留更新。

### 2. 在 Tailscale 后台批准路由

前往 Tailscale Admin Console → **Machines** → 选择反射主机 → **Edit route settings** → 勾选批准 `10.7.0.1/32` 并保存。

在反射主机确认生效（输出已脱敏，不会暴露公网 IP）：

```bash
sudo /usr/local/sbin/surge-reflect.sh status
```

确认输出中 `Route Status : APPROVED`。

---

## Surge 配置

### 第 1 步：开启节点对端访问与直通端口（必改）

- **方式 1（App 图形界面，推荐）**：在 Surge 中编辑你的 Tailscale 节点 → 进入 **高级** → 开启 **允许对端访问**，并将 **直通端口** 设为 `49152-65535`。
- **方式 2（纯文本主配置）**：在原有的 `[Tailscale <section-name>]` 段落内追加两行（保留原有 `auth-key`、`hostname` 等字段）：

```ini
[Proxy]
MyTailscale = tailscale, section-name = my-ts

[Tailscale my-ts]
# 保留原有的 auth-key / hostname 等配置
allow-peer-access = true
peer-passthrough-ports = 49152-65535
```

<details>
<summary><strong>查看截图：Surge Tailscale 节点「高级」设置参考</strong></summary>
<br />
<p align="center">
  <img src="assets/surge-tailscale-advanced.jpg" alt="Surge Tailscale 节点高级设置：开启允许对端访问与直通端口 49152-65535" width="260" />
</p>
</details>

> [!IMPORTANT]
> - `allow-peer-access` 与 `peer-passthrough-ports` **必须写在 `[Tailscale <section-name>]` 段落内**，不要拼在 `[Proxy]` 同一行。
> - 自定义 `peer-passthrough-ports` 会**替换**默认的 Apple Screen Sharing 端口；如需保留屏幕共享，请写 `5900-5909, 49152-65535`。切勿将 Surge 本地服务端口（如 HTTP API `6171`）加入其中。

### 第 2 步：接入路由与规则（二选一）

#### 方式 A：URL 一键导入参数化模块（推荐）

在 Surge → **模块** → **安装新模块** → **从 URL 下载**，粘贴：

```text
https://raw.githubusercontent.com/passeway/surge-tailscale-reflect/main/surge-reflect.sgmodule
```

导入后点击模块 **参数**，将 `policy` 改为你主配置 `[Proxy]` 中的实际 Tailscale 策略名（一字不差）并启用即可。

<details>
<summary><strong>方式 B：直接写入主配置（不使用模块）</strong></summary>

```ini
[General]
ipv6-vif = off
# 若已有 tun-included-routes，请用逗号合并，切勿覆盖
tun-included-routes = 10.7.0.1/32

[Rule]
# 放在规则列表顶部，避免被 DIRECT 或其他代理规则抢先命中
IP-CIDR,10.7.0.1/32,MyTailscale,no-resolve
```

</details>

> [!WARNING]
> `ipv6-vif = off` 为全局关闭 Surge VIF 的 IPv6；若日常 IPv6 场景出现异常，请先排查该项或临时关闭模块。即使 `tun-excluded-routes` 含 `10.0.0.0/8`，`/32` 路由更精确，仍会优先生效。

---

## 提速技巧

刷新应用需将几十 MB 重签安装包经 `10.7.0.1` 往返反射主机。若反射主机在海外（如台湾/日本/欧美 VPS），国内晚高峰直连易出现丢包或在 IPv4/IPv6 间反复切换：

- **挂同区优质前置代理（最推荐，无需迁移主机）**：在 Surge 中为该 Tailscale 策略开启 **通过另一个代理连接（`underlying-proxy`）**，指向与反射主机同地区、支持 UDP 的低延迟节点（例如台湾反射机配台湾节点 `🇹🇼 TPE`）：
  ```ini
  [Proxy]
  MyTailscale = tailscale, section-name = my-ts, underlying-proxy = 你的同区优质节点
  ```
  既可彻底消除晚高峰直连丢包与 IPv4/IPv6 横跳，也能顺带解决国内直连 Tailscale 控制面超时。
- **就近部署 + 网卡 UDP GRO**：优先选用局域网 NAS / 软路由或国内低延迟 VPS；`surge-reflect.sh` 启动时已默认开启 `ethtool` UDP GRO 转发加速（可用 `ENABLE_UDP_GRO=0` 关闭）。

<details>
<summary><strong>查看截图：Surge 设置 Tailscale 前置代理（跳板代理）</strong></summary>
<br />
<p align="center">
  <img src="assets/surge-underlying-proxy.jpg" alt="Surge 设置 Tailscale 前置代理" width="260" />
</p>
</details>

---

## 实机效果

关闭 LocalDevVPN、**重载一次 Surge**，在 Wi-Fi 下点击 SideStore / BariStore 刷新，再在反射主机执行 `sudo nft list table ip surge_reflect` 查看计数（仅统计每条连接首包，去程与回程包数对称增长即成功）。

### SideStore & Surge 请求监控

<div align="center">
<table>
  <tr>
    <td align="center">
      <img src="assets/sidestore-connection-config.jpg" alt="SideStore Connection Config" width="220" /><br />
      <sub><b>1. Connection Config</b><br />关闭 Local VPN，Reachable: Yes</sub>
    </td>
    <td align="center">
      <img src="assets/surge-recent-requests.jpg" alt="Surge 最近请求" width="220" /><br />
      <sub><b>2. Surge 请求监控</b><br />10.7.0.1 回环与代理并行</sub>
    </td>
    <td align="center">
      <img src="assets/sidestore-refreshed.jpg" alt="SideStore 刷新完成" width="220" /><br />
      <sub><b>3. 刷新完成</b><br />全程保持 Surge，续期 7 天</sub>
    </td>
  </tr>
</table>
</div>

### BariStore 刷新全流程

<div align="center">
<table>
  <tr>
    <td align="center">
      <img src="assets/baristore-checking.jpg" alt="BariStore 正在检查证书与 App ID" width="220" /><br />
      <sub><b>1. 检查证书与 App ID</b><br />经 10.7.0.1 外部反射建连（0:03）</sub>
    </td>
    <td align="center">
      <img src="assets/baristore-installing.jpg" alt="BariStore 正在安装新描述文件" width="220" /><br />
      <sub><b>2. 安装新描述文件</b><br />重签写入进行中（0:07）</sub>
    </td>
    <td align="center">
      <img src="assets/baristore-refreshed.jpg" alt="BariStore 刷新完成" width="220" /><br />
      <sub><b>3. 刷新完成</b><br />全程保持 Surge，有效期 7 天</sub>
    </td>
  </tr>
</table>
</div>

<details>
<summary><strong>展开更多 SideStore 截图（Health Check 体检 & 刷新中）</strong></summary>
<br />
<div align="center">
<table>
  <tr>
    <td align="center">
      <img src="assets/sidestore-health-check.jpg" alt="SideStore Health Check" width="230" /><br />
      <sub>Health Check 核心连通性三项全绿</sub>
    </td>
    <td align="center">
      <img src="assets/sidestore-refreshing.jpg" alt="SideStore 正在刷新" width="230" /><br />
      <sub>保持 Surge 为唯一 VPN 直接刷新</sub>
    </td>
  </tr>
</table>
</div>
</details>

---

## 排障指南

<details>
<summary><strong>1. Surge 报错 <code>Tailscale session not ready within 30s</code></strong></summary>

- 核对 `allow-peer-access` 与 `peer-passthrough-ports` 是否误写进 `[Proxy]` 行（必须写在 `[Tailscale <section-name>]` 段落内）。
- 检查 `auth-key` 是否过期或未完成交互登录；若国内直连 `controlplane.tailscale.com` 超时，请为该策略配置 `underlying-proxy`。

</details>

<details>
<summary><strong>2. 刷新失败，且 <code>prerouting</code> 计数为 0（流量未到反射主机）</strong></summary>

- 确认 `tun-included-routes` 已包含 `10.7.0.1/32` 且规则靠前命中 Tailscale 策略。
- 确认 `status` 中 `Route Status` 显示 `APPROVED`、Surge 节点在线，且改完配置后已重载 Surge。

</details>

<details>
<summary><strong>3. <code>prerouting</code> 计数增长，但仍报 <code>Connection refused (POSIX:61)</code></strong></summary>

- 核对 `postrouting` 计数是否同步增长、`status` 是否提示原生 `nftables` 存在 `hook forward ... policy drop` 拦截。
- 核对 `[Tailscale ...]` 中 `allow-peer-access = true` 与 `peer-passthrough-ports = 49152-65535` 拼写无误（生效后 Surge 最近请求中不应出现反射主机 IP 的入站记录）。
- 若日志出现 `49152 → 49153 → ...` 连续逐端口 `Connection refused`，通常是 iOS 长时间未重启引发 `remotepairingd` 端口漂移，**重启一次 iPhone** 复位回 `49152` 即可；探测阶段少量候选端口秒回 `Connection refused` 属正常现象。
- 确认应用侧 `Use Local VPN` 已关闭、`Device IP = 10.7.0.1` 且手机连接 Wi-Fi。

</details>

<details>
<summary><strong>4. BariStore 说明与兜底建议</strong></summary>

- **BariStore 实测可用**：早期社区曾反馈 BariStore 端口探测在远程反射下易超时（`barismd/BariStore#91`）；经本仓库实机验证，配合低延迟反射主机或给 Tailscale 策略挂**同区优质前置代理（`underlying-proxy`）**后，**BariStore 与 SideStore 均可稳定刷新**。
- LocalDevVPN 已从 App Store 下架，已安装的设备请勿卸载或开启「卸载未使用的 App」，留作应急兜底。

</details>

---

## 卸载与回滚

反射主机一键卸载（`ExecStop` 会自动删 `nft` 表、清 Docker hairpin 规则并恢复原通告路由）：

```bash
sudo ./install.sh --uninstall
```

随后在 Surge 停用模块（或还原配置），并在 Tailscale 后台取消 `10.7.0.1/32` 批准即可。

> [!NOTE]
> 卸载会删除 `/etc/sysctl.d/99-surge-reflect.conf`，但**不会在运行时强制把 `net.ipv4.ip_forward` 置为 `0`**，以免误断宿主机上 Docker、Exit Node 或其他路由服务的转发；若确认无其他服务依赖，重启主机或手动执行 `sudo sysctl -w net.ipv4.ip_forward=0` 即可关闭。

<details>
<summary><strong>仓库文件一览 & 手动清理命令</strong></summary>

| 文件 | 说明 |
| --- | --- |
| `surge-reflect.sh` | 核心反射脚本（单/多设备、原子 nftables、半程回滚、`--comment` 归属清理、UDP GRO、脱敏 `status`） |
| `install.sh` | 一键安装 / 无残留更新 IP / `--uninstall` 卸载（含未运行状态孤儿清理与离线路由告警） |
| `surge-reflect.service` | `systemd` 持久化服务单元（含开机失败自动重试与 `PartOf=tailscaled.service` 联动） |
| `surge-reflect.sgmodule` | Surge 参数化模块（`#!arguments=policy:MyTailscale`） |
| `SKILL.md` | 面向个人 AI 助理的标准部署与排障 Skill |
| `tests/test_surge_reflect.sh` | 隔离单元测试套件（随 GitHub Actions CI 自动运行） |
| `tests/test_netns_integration.sh` | 隔离 Linux `ip netns` 真内核 `nftables`/`iptables` 集成测试（随 CI 自动运行） |

手动清理命令：

```bash
sudo systemctl disable --now surge-reflect.service
sudo rm -f /etc/systemd/system/surge-reflect.service \
  /usr/local/sbin/surge-reflect.sh \
  /etc/sysctl.d/99-surge-reflect.conf \
  /var/lib/surge-reflect/state
sudo rmdir /var/lib/surge-reflect 2>/dev/null || true
sudo systemctl daemon-reload
```

</details>

---

## 致谢与参考

- 方案灵感源自 [freejool/loon-tailscale-reflect](https://github.com/freejool/loon-tailscale-reflect) 与 [NodeSeek 社区部署记录](https://www.nodeseek.com/post-1161328-1)
- [Surge 官方手册](https://manual.nssurge.com/)

MIT License © 2026 [passeway](https://github.com/passeway)
