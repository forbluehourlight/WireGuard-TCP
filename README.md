# WireGuard-TCP（普通 WireGuard 直连 + Phantun 伪装 TCP 一键部署工具）

一体化 **WireGuard** 一键部署与管理脚本，同时支持 **两种部署模式**，并自动生成可直接粘贴进 **Surge（macOS / iOS）** 的完整配置与标准 WireGuard 配置文件/二维码：

1. **模式一：普通 WireGuard 直连节点（推荐常规/专线/UDP 通畅环境）**
   - 直接在单台 VPS 上搭建原生内核 WireGuard，**无需中转、无需客户端插件**，生成配置粘贴进 Surge 即可秒连。
   - 同时支持 **一键极速搭建**（全自动默认参数）与 **逐步自定义搭建**（自由配置端口/随机端口、内网网段、MTU、DNS、IPv6、PresharedKey、Keepalive、客户端名）。
2. **模式二：WireGuard + Phantun Fake-TCP（突破 UDP QoS 限速 / 封锁）**
   - 基于 [`dndx/phantun`](https://github.com/dndx/phantun) 高性能 Rust 伪装层，将 WireGuard UDP 流量伪装成 TCP（仅增加 **12 字节**包头开销），不引入传统 TCP-over-TCP 拥塞雪崩，配套 Linux 入口端 / OpenWrt 软路由 / Mac & NAS Docker 一键方案。

---

## 模式一：普通 WireGuard 直连节点（单台 VPS 直连 Surge）

如果你的 VPS 与本地之间 UDP 正常通畅，这是最简单、延迟最低的方式。

### 方式 1：一键极速搭建（零交互，全自动）

SSH 登录 Linux VPS（Debian / Ubuntu / CentOS / Rocky / Alma / Fedora / Arch，需 root 权限），执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) wg --yes
```

脚本会自动检测公网 IP 与出口网卡、开启内核转发、配置 NAT 与 MSS 钳制、自动放行本机防火墙 UDP 端口（`iptables` / `ufw` / `firewalld`），并在屏幕上直接打印**已填好 VPS 公网 IP 与端口的 Surge 配置**。

### 方式 2：逐步自定义搭建（交互式向导）

执行以下命令打开交互菜单并选择 **`2) 逐步自定义搭建：普通 WireGuard 节点`**（或直接带子命令 `wg`）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) wg
```

向导将逐步引导你确认以下 8 项配置（每步均有推荐默认值，直接回车即可）：
1. VPS 公网 IP 或域名
2. WireGuard 监听 UDP 端口（默认 `51820`，输入 `random` 可自动随机空闲高位端口）
3. 隧道内网网段（默认 `10.66.66.0/24`）
4. MTU（默认 `1420` 常规高速；如遇 PPPoE / 蜂窝网络卡顿可填 `1280`）
5. 客户端 DNS（内置 Cloudflare / Google / Quad9 快选及自定义）
6. 是否启用 IPv6 隧道（自动检测 VPS 是否具备公网 IPv6）
7. 是否启用 PresharedKey 预共享密钥（默认开启）及 Keepalive 保活秒数（默认 `25`）
8. 首个客户端名称（默认 `surge`）

也可通过命令行参数组合非交互部署：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) wg \
  --port 51820 --mtu 1280 --dns "1.1.1.1, 8.8.8.8" --peer iphone --yes
```

> **云防火墙放行提醒**：请在你的 VPS 控制台安全组放行入站 **UDP `51820`**（或你自定义的 UDP 端口）。

### 导入 Surge（直连模式）

复制脚本输出的 `[Proxy]` 和 `[WireGuard ...]` 段落，粘贴进 Surge 配置并将节点名加入策略组即可连接：

```ini
[Proxy]
WG-surge = wireguard, section-name = wg-surge

[WireGuard wg-surge]
private-key = <自动生成的客户端私钥>
self-ip = 10.66.66.2
dns-server = 1.1.1.1, 8.8.8.8
mtu = 1420
peer = (public-key = <服务端公钥>, allowed-ips = "0.0.0.0/0", endpoint = <你的VPS公网IP>:51820, keepalive = 25, preshared-key = <自动生成的PSK>)
```

---

## 模式二：WireGuard + Phantun Fake-TCP（突破 UDP 限速/封锁）

当跨国链路对 UDP 进行 QoS 限速或直接阻断时，使用 Phantun 将 WireGuard UDP 伪装成 Fake-TCP 传输。

> **网络拓扑说明**：Phantun 需**成对工作**（服务端 `phantun_server` + 入口端 `phantun_client`），且官方仅提供 **Linux** 版本；而 Surge 原生 WireGuard 发出标准 UDP。因此需要一个 Linux 入口运行 `phantun_client`：

```mermaid
flowchart LR
    S["Surge (iOS / macOS)<br/>原生 WireGuard (UDP)"] -->|"本地/局域网 UDP"| C["Phantun Client (Linux)<br/>OpenWrt / 局域网 Linux / Mac Docker / 中转机"]
    C -->|"伪装 Fake-TCP (端口 4567/443)"| P["海外 VPS: Phantun Server<br/>PREROUTING DNAT -> TUN"]
    P -->|"本机回环 UDP 127.0.0.1:51820"| W["海外 VPS: WireGuard Server<br/>wg0 (10.66.66.1/24)"]
    W -->|"NAT 转发"| I(("Internet"))
```

### 第 1 步：在海外 VPS 部署 Phantun 服务端

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh)
```

在菜单中选择 **`3) 部署海外 VPS 服务端 (WireGuard + Phantun Server)`**，或直接执行非交互命令：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) server --tcp-port 4567 --mtu 1280 --yes
```

> **云防火墙放行提醒**：放行入站 **TCP `4567`**（或你自定义的 TCP 端口），**无需对外开放 UDP 51820**。

### 第 2 步：部署入口端（Phantun Client，三选一）

- **方式 A：局域网 Linux / 树莓派 / 中转 Linux VPS**
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/install.sh) client \
    --remote <海外VPS_IP>:4567 \
    --local 0.0.0.0:51820
  ```
- **方式 B：OpenWrt 软路由**
  ```sh
  curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/openwrt/setup-openwrt.sh | sh -s -- \
    --remote <海外VPS_IP>:4567 \
    --local 0.0.0.0:51820
  ```
  卸载 OpenWrt 入口端：`curl -fsSL https://raw.githubusercontent.com/forbluehourlight/WireGuard-TCP/main/openwrt/setup-openwrt.sh | sh -s -- --uninstall`
- **方式 C：Mac（推荐 OrbStack）/ NAS Docker**
  ```bash
  git clone https://github.com/forbluehourlight/WireGuard-TCP.git
  cd WireGuard-TCP/docker
  cp .env.example .env
  # 编辑 .env，将 PHANTUN_REMOTE 改为 <海外VPS_IP>:4567
  docker compose up -d
  ```
  > macOS 推荐使用 **OrbStack** 或 **Colima / Linux VM** 运行此容器；Docker Desktop 的用户态网络代理（vpnkit）可能会干预原始 TCP 状态机。

### 第 3 步：导入 Surge（Phantun 模式）

将服务端输出的 Surge 配置粘贴进 Surge，并把 `endpoint` 改为第 2 步入口端地址（如 `192.168.1.2:51820`、`127.0.0.1:51820` 或 `<中转机IP>:51820`）。

---

## 日常管理命令（`wg-tcp`）

首次运行脚本后，会自动安装全局管理命令 `/usr/local/bin/wg-tcp`（直连模式与 Phantun 模式通用）：

```bash
wg-tcp                                      # 打开交互式管理菜单
wg-tcp wg --yes                             # 一键极速部署普通 WireGuard 直连节点
wg-tcp wg                                   # 逐步自定义部署普通 WireGuard 直连节点
wg-tcp add-peer iphone                      # 新增一个客户端并输出 Surge 配置（热重载不断线）
wg-tcp remove-peer iphone                   # 删除客户端
wg-tcp list-peers                           # 查看所有客户端与实时握手/流量
wg-tcp show-surge surge                     # 查看指定客户端的 Surge 配置与二维码
wg-tcp show-surge surge example.com:51820   # 替换 endpoint 并立即重生成 Surge 配置
wg-tcp status                               # 查看 WireGuard / Phantun 运行状态与最近日志
wg-tcp update                               # 更新 Phantun 到 GitHub 最新版本
wg-tcp uninstall                            # 彻底清理服务、iptables 规则与配置文件
```

---

## 常见问题排查（FAQ）

1. **握手成功但打不开网页 / 大包卡顿？**
   - 通常是 MTU 过大导致分片黑洞。直连模式可改用 `MTU = 1280`；Phantun 模式不支持 IP 分片，默认已统一设为 `1280`（确保两端一致）。
2. **一直无法握手（`latest handshake` 为空）？**
   - **普通 WireGuard 直连模式**：检查 VPS 云商安全组是否放行了对应的 **UDP 端口**（默认 51820）。
   - **Phantun 模式**：检查海外 VPS 安全组是否放行了 **TCP 端口**（默认 4567），并检查 `journalctl -u phantun-server -n 30` 与 `journalctl -u phantun-client -n 30`。
3. **如何避免长时间空闲断连？**
   - 脚本默认在生成的 Surge / WireGuard 配置中开启 `keepalive = 25`，可保持 NAT 映射与 Phantun 会话常活。

## 致谢与许可

- Fake-TCP 伪装层来自 [`dndx/phantun`](https://github.com/dndx/phantun)（Apache-2.0 / MIT）。
- 本仓库脚本以 [MIT License](LICENSE) 开源。
