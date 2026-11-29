# WireGuard-TCP（WireGuard + Phantun 一键部署与 Surge 接入方案）

基于 [`dndx/phantun`](https://github.com/dndx/phantun)（高性能 Rust UDP-to-FakeTCP 伪装层）与原生内核 **WireGuard** 的一键傻瓜式部署脚本，专为在 **UDP 遭 QoS 限速或封锁**的网络环境下快速搭建高速隧道并在 **Surge（macOS / iOS）** 中开箱即用而设计。

## 为什么需要 Phantun + WireGuard？

- 原生 WireGuard 基于纯 UDP 传输，在部分运营商或防火墙环境下容易遭遇 UDP 丢包、限速或阻断。
- **Phantun** 在用户态实现轻量级 Fake-TCP 状态机，将 WireGuard 的 UDP 包伪装成标准 TCP 流量（仅增加 **12 字节**包头开销），**不引入传统 TCP-over-TCP 的重传与拥塞雪崩问题**，保留 WireGuard 的低延迟与高吞吐。
- 本脚本自动处理所有繁琐细节：内核 IP 转发、WireGuard 密钥与 PSK 生成、`iptables` DNAT/SNAT/FORWARD/MSS 钳制（兼容 Docker/UFW）、`systemd` 守护进程、多客户端热更新、以及直接可粘贴的 **Surge 配置**。

## 网络拓扑说明（重要）

Phantun 需**成对工作**（服务端 `phantun_server` + 入口端 `phantun_client`），且官方仅提供 **Linux** 版本；而 **Surge 原生 WireGuard 发出的是标准 UDP**。因此推荐以下任意一种入口架构：

```mermaid
flowchart LR
    S["Surge (iOS / macOS)<br/>原生 WireGuard (UDP)"] -->|"本地/国内 UDP"| C["Phantun Client (Linux)<br/>国内中转机 / OpenWrt / Mac Docker"]
    C -->|"伪装 Fake-TCP (端口 4567/443)"| P["海外 VPS: Phantun Server<br/>PREROUTING DNAT -> TUN"]
    P -->|"本机回环 UDP 127.0.0.1:51820"| W["海外 VPS: WireGuard Server<br/>wg0 (10.66.66.1/24)"]
    W -->|"NAT 转发"| I(("Internet"))
```

| 入口端形态 | 适用场景 | Surge `endpoint` 填写 |
| :--- | :--- | :--- |
| **国内中转 Linux VPS** | **iOS 蜂窝网络 / 外出全场景可用**（最推荐） | `<国内中转机IP>:51820` |
| **家里 OpenWrt 软路由 / 局域网 Linux / NAS** | 家庭 Wi-Fi 下所有设备（Mac/iPhone/Apple TV）共享 | `<软路由或Linux局域网IP>:51820` |
| **Mac 本地 Docker（推荐 OrbStack）** | 仅本机 Mac 上 Surge 使用 | `127.0.0.1:51820` |

---

## 快速开始（三步完成）

### 第 1 步：在海外 VPS 部署服务端（WireGuard + Phantun Server）

SSH 登录你的海外 Linux VPS（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Arch，需 root 权限），执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh)
```

选择 **`1) 部署海外 VPS 服务端`**，一路按回车使用推荐默认值即可（默认对外伪装 **TCP 4567** 端口、WireGuard MTU **1280**）。

也可以使用非交互命令一键完成：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) server --tcp-port 4567 --mtu 1280 --yes
```

> **云防火墙放行提醒**：部署完成后，请在你的 VPS 控制台（AWS / GCP / Oracle / Vultr / 阿里云等）放行入站 **TCP `4567`**（或你自定义的 TCP 端口）。**无需对外开放 UDP 51820**。

---

### 第 2 步：部署入口端（Phantun Client，三选一）

#### 方式 A：国内中转 Linux VPS 或 局域网 Linux / 树莓派（推荐）

直接运行服务端部署结束时打印的命令：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) client \
  --remote <海外VPS_IP>:4567 \
  --local 0.0.0.0:51820
```

> 若使用国内公网中转 VPS，请在防火墙放行入站 **UDP `51820`**。

#### 方式 B：OpenWrt 软路由

SSH 登录 OpenWrt 路由器，执行：

```sh
curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/openwrt/setup-openwrt.sh | sh -s -- \
  --remote <海外VPS_IP>:4567 \
  --local 0.0.0.0:51820
```

卸载 OpenWrt 入口端：

```sh
curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/openwrt/setup-openwrt.sh | sh -s -- --uninstall
```

#### 方式 C：Mac（OrbStack / Colima）或 NAS（Synology / Unraid / TrueNAS）Docker

```bash
git clone https://github.com/forbluehourlight/WireGuard-TCP.git
cd WireGuard-TCP/docker
cp .env.example .env
# 编辑 .env，将 PHANTUN_REMOTE 改为你的 <海外VPS_IP>:4567
docker compose up -d
```

> **macOS 容器网络说明**：推荐在 macOS 上使用 **OrbStack** 或 **Colima / Linux VM** 运行此容器；Docker Desktop 的用户态网络代理（vpnkit）可能会干预原始 TCP 状态机。

---

### 第 3 步：导入 Surge 配置

服务端安装完成后会自动输出可直接粘贴的 Surge 配置（后续随时运行 `wg-tcp show-surge` 查看或一键替换 endpoint）：

```ini
[Proxy]
WG-TCP-surge = wireguard, section-name = wg-tcp-surge

[WireGuard wg-tcp-surge]
private-key = <自动生成的客户端私钥>
self-ip = 10.66.66.2
dns-server = 1.1.1.1, 8.8.8.8
mtu = 1280
peer = (public-key = <服务端公钥>, allowed-ips = "0.0.0.0/0", endpoint = <入口端IP>:51820, keepalive = 25, preshared-key = <自动生成的PSK>)
```

在 Surge（macOS / iOS）中：
1. 将 `[Proxy]` 行粘贴到配置文件的 `[Proxy]` 段落，并把 `WG-TCP-surge` 加入你的 `[Proxy Group]` 策略组。
2. 将 `[WireGuard wg-tcp-surge]` 段落粘贴到配置文件中。
3. 确认 `endpoint` 已改为第 2 步入口端的地址（例如 `192.168.1.2:51820`、`127.0.0.1:51820` 或 `<国内中转机IP>:51820`）。

---

## 日常管理命令（`wg-tcp`）

首次运行脚本后，会自动安装全局管理命令 `/usr/local/bin/wg-tcp`：

```bash
wg-tcp                                      # 打开交互式管理菜单
wg-tcp add-peer iphone                      # 新增一个客户端并输出 Surge 配置（热重载不断线）
wg-tcp remove-peer iphone                   # 删除客户端
wg-tcp list-peers                           # 查看所有客户端与实时握手/流量
wg-tcp show-surge surge 192.168.1.2:51820   # 按指定 endpoint 重新生成 Surge 配置
wg-tcp status                               # 查看 WireGuard 与 Phantun 运行状态和最近日志
wg-tcp update                               # 更新 Phantun 到 GitHub 最新版本
wg-tcp uninstall                            # 彻底清理服务、iptables 规则与配置文件
```

---

## 常见问题排查（FAQ）

1. **握手成功但打不开网页 / 大包卡顿？**
   - Phantun 不进行 IP 分片，请确保服务端与客户端/Surge 的 **`MTU` 一致且不超过链路上限**。本脚本默认统一设为 `1280`（兼容 PPPoE、蜂窝网络和 Surge 默认值）；纯 IPv4 1500 MTU 链路最高可设为 `1420`（Phantun 官方理论上限 1428）。
2. **一直无法握手（`latest handshake` 为空）？**
   - 检查海外 VPS 云商安全组是否放行了 **TCP 4567**（不是 UDP）。
   - 检查入口端是否已启动：`systemctl status phantun-client` / `journalctl -u phantun-client -n 30`。
   - 检查服务端日志：`journalctl -u phantun-server -n 30`，若完全看不到入站连接，说明 TCP 端口被防火墙拦截。
3. **如何避免长时间空闲断连？**
   - Phantun 默认 UDP 会话超时时间为 180 秒，本脚本生成的 Surge / WireGuard 配置已默认开启 `keepalive = 25`，可保持 Fake-TCP 隧道常活。

## 致谢与许可

- 核心伪装层来自 [`dndx/phantun`](https://github.com/dndx/phantun)（Apache-2.0 / MIT）。
- 本仓库脚本以 [MIT License](LICENSE) 开源。
