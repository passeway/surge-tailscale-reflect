# Surge Tailscale 外部反射（替代 `[IP Rewrite] reflect` 回环 / LocalDevVPN）

> **这是一个给个人 AI 助理用的 Skill 与部署仓库。** 把仓库交给你的 AI 助理并让它阅读 `SKILL.md`，它会按流程完成反射主机侦察、脚本部署指引、Surge 配置/模块生成与排障；如已接入 Surge MCP，还可直接辅助检查状态、做规则命中验证与开关模块。你只需在反射主机执行 `sudo` 安装、在 Tailscale 后台批准路由并粘贴 Surge 配置。

自 **Surge iOS 6.2.0 / Surge Mac 6.13.0** 起，官方移除了 `[IP Rewrite]` 中的 `reflect` 动作，旧的 `10.7.0.1 = reflect` 本地回环配置即使保留也不会生效。依赖 `10.7.0.1` 回环的应用（最常见是 SideStore 刷新）若切去 LocalDevVPN，会顶掉 Surge 的唯一 iOS VPN 槽位（导致无法在 SideStore 中通过代理直接拉取 GitHub 更新），且 LocalDevVPN 已从 App Store 下架。

本项目将回环反射迁移到 Tailnet 中一台常开的 Linux 服务器上：**Tailscale + 一台 Linux 反射主机**，让 Surge 始终保持唯一 VPN，发往 `10.7.0.1` 的流量经服务器折返至 iPhone 本身。任何依赖 `10.7.0.1` 回环的场景均可复用，不限于 SideStore。

> 方案灵感与方法源自 [freejool/loon-tailscale-reflect](https://github.com/freejool/loon-tailscale-reflect) 及 NodeSeek 社区部署记录，针对 **Surge iOS 6.2.0+ 原生 Tailscale 策略** 重写了客户端配置、`.sgmodule` 模块与 `SKILL.md`，并对反射主机脚本做了 IPv4 校验、稳健 JSON 路由解析和 `status` 诊断加固。

## 原理

拆成两步理解：

1. **路由（Tailscale 负责）**：反射主机通告 `10.7.0.1/32` 子网路由并在 Tailscale Admin Console 中批准，iPhone 的 Surge Tailscale 节点便会将发往 `10.7.0.1` 的流量送往该反射主机。Tailscale 子网路由仅决定下一跳，不改写报文地址，Admin Console 与 ACL 也不提供 NAT 改写，因此 iPhone 自己通告路由无法形成回环。
2. **反射（nftables 负责）**：数据包到达反射主机 `tailscale0` 后，独立表 `ip surge_reflect` 执行：
   - `prerouting`：**DNAT** 将目的地址 `10.7.0.1` 改写为 iPhone 的 Tailscale IP（`IOS_IP`）；
   - `postrouting`：**SNAT** 将源地址改写为反射主机的 Tailscale IP，确保回程经由同一路径对称返回手机。

因此需要一台常开的 Tailnet Linux 主机充当反射器（家里的 NAS、软路由、小鸡 VPS 均可）。

## 前提条件

- **iPhone / Surge**：Surge iOS **6.2.0+**（需要 `allow-peer-access` 与 `peer-passthrough-ports`，分别自 6.0.0 / 6.1.0 起支持），已配置内置 `[Tailscale <section-name>]` 节点并在线，记下该 iPhone 在 Tailscale 中的 IPv4 地址（下文称 `IOS_IP`）。
- **反射主机**：Linux + Tailscale 已登录入网 + `nftables`（Debian/Ubuntu：`apt install nftables`；Arch：`pacman -S nftables`）+ `systemd`。
- **应用侧（以 SideStore 为例）**：设置中关闭 `Use Local VPN`，`Device IP` 保持 `10.7.0.1`。刷新时手机仍需连接可上网的 Wi-Fi（反射仅替代本地回环，不绕过 SideStore 的 Wi-Fi 检测）。

## 部署步骤

### 1. 反射主机部署

方式 A（推荐，直接传参，不改动仓库模板文件）：

```bash
sudo ./install.sh 100.x.x.x
```

方式 B（先编辑 `surge-reflect.service` 中的 `Environment=IOS_IP=100.x.x.x`，再安装）：

```bash
sudo ./install.sh
```

脚本会自动完成以下工作：
- 开启并持久化 `net.ipv4.ip_forward = 1`（写入 `/etc/sysctl.d/99-surge-reflect.conf`）；
- 读取主机已批准的 `PrimaryRoutes`，在其基础上拼接并通告 `10.7.0.1/32`（**注意**：若主机此前有「已通告但未批准」的路由，请先到后台批准后再运行，否则会被清理）；
- 创建独立 nftables 表 `ip surge_reflect`，仅匹配指定 `IOS_IP` 发往 `10.7.0.1` 的流量；
- 若检测到 Docker 将 `iptables` 的 `FORWARD` 策略设为 `DROP`，自动插入一条 `tailscale0` hairpin 放行规则。

### 2. Tailscale 后台批准子网路由

进入 Tailscale Admin Console → **Machines** → 反射主机 → **Edit route settings**，勾选批准 `10.7.0.1/32` 并保存。

在反射主机确认生效：

```bash
sudo /usr/local/sbin/surge-reflect.sh status
```

确认输出中的 `PrimaryRoutes` 已包含 `"10.7.0.1/32"`。

### 3. Surge 配置

下面提供两种方式：**方式 A（直接编辑主配置）** 或 **方式 B（主配置补节点参数 + 启用 `.sgmodule` 模块一键开关）**。

#### 必须修改主配置的 `[Tailscale <section-name>]` 段落

保持你原有的 `[Proxy]` 节点名、`auth-key`、`hostname` 等不变，在对应的 `[Tailscale <section-name>]` 中补充两行：

```ini
[Proxy]
# 示例：保留你原有的策略名与 section-name
MyTailscale = tailscale, section-name = my-ts

[Tailscale my-ts]
# 保留你原有的 auth-key / hostname 等配置
allow-peer-access = true
peer-passthrough-ports = 49152-65535
```

> **关于 `peer-passthrough-ports` 的官方说明**：
> - 该参数仅在 `allow-peer-access = true` 时生效（macOS 还需开启 Enhanced Mode）。
> - 自定义该参数会**替换**默认的 Apple Screen Sharing 端口（TCP `5900` / UDP `5900-5909`）。如果你同时需要 Apple 屏幕共享，请写成：`peer-passthrough-ports = 5900-5909, 49152-65535`。
> - SideStore 的 `lockdownd`（`62078`）及动态 RSD 端口位于 `49152-65535` 临时端口段，缺少直通配置时握手易被 `RST` 断开；需知该端口段内与 Tailnet 对端的流量将绕过 Surge 规则引擎，且切勿把 Surge 本地服务端口（如 HTTP API `6171`）加入其中。

#### 方式 A：直接修改主配置 `[General]` 与 `[Rule]`

```ini
[General]
ipv6-vif = off
# 若已有 tun-included-routes，请用逗号合并，不要直接覆盖
tun-included-routes = 10.7.0.1/32

[Rule]
# 放在规则列表靠前位置，避免被 DIRECT 或其他代理规则抢先命中
IP-CIDR,10.7.0.1/32,MyTailscale,no-resolve
```

#### 方式 B：使用附带的 Surge 模块（推荐，方便一键开关）

直接导入仓库中的 `surge-reflect.sgmodule`，将其中的 `MyTailscale` 改为你主配置中实际的 Tailscale 策略名并启用即可。模块会自动：
- 设置 `ipv6-vif = off`；
- 通过 `tun-included-routes = %INSERT% 10.7.0.1/32` 合并插入路由而不覆盖你原有的 `tun-included-routes`；
- 在 `[Rule]` 最前方插入 `IP-CIDR,10.7.0.1/32,MyTailscale,no-resolve`。

> **注意**：`ipv6-vif = off` 是全局关闭 Surge VIF 的 IPv6，若日常有 IPv6 场景出现异常，请先怀疑该项或临时停用模块。此外，即使 `tun-excluded-routes` 中包含 `10.0.0.0/8`，`tun-included-routes` 的 `/32` 路由更精确，会优先生效。

### 4. 验证

1. 确认 LocalDevVPN / WireGuard 已关闭，**重启或重新加载一次 Surge** 使新配置与 Tailscale 路由生效。
2. 触发一次回环连接（例如打开 SideStore 点击 **Refresh All**）。
3. 在反射主机查看计数：

```bash
sudo /usr/local/sbin/surge-reflect.sh status
```

或单独查看 nft 计数：

```bash
sudo nft list table ip surge_reflect
```

`prerouting` 与 `postrouting` 链仅统计每条连接的第一个数据包（后续包由 conntrack 自动处理），因此刷新成功后看到类似 `packets 2 bytes 104` 即属完全正常。

## 排障（按计数器分界）

- **刷新失败，且 `prerouting` 计数为 0**：流量没有到达反射主机。
  - 检查 Surge 的 `tun-included-routes` 是否包含 `10.7.0.1/32`；
  - 检查 `IP-CIDR,10.7.0.1/32,<策略名>,no-resolve` 是否靠前、是否真的命中 Tailscale 策略（可用 Surge 规则测试 / MCP 验证）；
  - 检查 Tailscale 后台是否真的批准了 `10.7.0.1/32`（`PrimaryRoutes` 里必须可见）；
  - 检查 Surge 的 Tailscale 节点是否在线、修改配置后是否重载/重连过 Surge。
- **`prerouting` 计数增长，但刷新仍失败**：回程或端口直通问题。
  - 检查 `postrouting` 计数是否同步增长；
  - 检查反射主机 `FORWARD` 链是否被 Docker、ufw、firewalld 或其他 nft 规则 `DROP`；
  - 检查 `[Tailscale <section-name>]` 中 `allow-peer-access = true` 与 `peer-passthrough-ports = 49152-65535` 是否齐全且拼写正确；
  - 检查应用侧设置（如 SideStore 的 `Use Local VPN` 是否关闭、`Device IP` 是否为 `10.7.0.1`）以及手机是否连在 Wi-Fi 上。
- **回环成功，但下载/更新慢或失败**：那是 Surge 代理规则或上游节点本身的问题，与外部反射无关。

> **已知限制**：BariStore 的探测据报无法通过远程反射（`barismd/BariStore#91`），本方案主要面向 SideStore 等常规 `10.7.0.1` 回环场景。已安装 LocalDevVPN 的设备请勿卸载，也不要开启「卸载未使用的 App」，留作应急兜底。

## 回滚

反射主机一键清理：

```bash
sudo systemctl disable --now surge-reflect.service
sudo rm -f /etc/systemd/system/surge-reflect.service \
  /usr/local/sbin/surge-reflect.sh \
  /etc/sysctl.d/99-surge-reflect.conf
sudo systemctl daemon-reload
```

服务的 `ExecStop` 会自动删除 `ip surge_reflect` 表、清理插入的 `iptables` hairpin 规则并恢复原先已批准的通告路由。随后在 Surge 中停用 `surge-reflect.sgmodule`（或还原三处主配置），并在 Tailscale 后台取消 `10.7.0.1/32` 的路由批准即可。

## 相关链接

- Surge 官方手册（Tailscale / VIF / IP Rewrite / MCP）：https://manual.nssurge.com/
- 原版 Loon 方案参考：https://github.com/freejool/loon-tailscale-reflect
- 社区部署记录：https://www.nodeseek.com/post-1161328-1

## License

MIT
