#!/usr/bin/env bash
# ==============================================================================
# WireGuard-TCP (WireGuard + Phantun) One-Click Deployment & Management Script
# Project: https://github.com/forbluehourlight/WireGuard-TCP
# Upstream: https://github.com/dndx/phantun
# ==============================================================================

set -euo pipefail

SCRIPT_VERSION="1.1.0"
REPO_SLUG="${WG_TCP_REPO:-forbluehourlight/WireGuard-TCP}"
PHANTUN_FALLBACK_VERSION="v0.8.1"

INSTALL_BIN="/usr/local/bin/wg-tcp"
LIB_DIR="/usr/local/lib/wg-tcp"
CONF_DIR="/etc/wg-tcp"
CLIENTS_DIR="${CONF_DIR}/clients"
SERVER_ENV="${CONF_DIR}/server.env"
CLIENT_ENV="${CONF_DIR}/client.env"
SYSCTL_FILE="/etc/sysctl.d/99-wg-tcp.conf"
WG_CONF_DIR="/etc/wireguard"

# Colors
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' NC=''
fi

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()       { log_err "$*"; exit 1; }

# ------------------------------------------------------------------------------
# Interactive input helpers (safe for both `bash <(curl ...)` and `curl | bash`)
# ------------------------------------------------------------------------------
ASSUME_YES=0

prompt_input() {
    local prompt_text="$1"
    local default_val="${2:-}"
    local result=""

    if [[ "$ASSUME_YES" -eq 1 && -n "$default_val" ]]; then
        echo "$default_val"
        return 0
    fi

    if [[ -n "$default_val" ]]; then
        printf "%b%s%b [%s]: " "$CYAN" "$prompt_text" "$NC" "$default_val" >/dev/tty 2>/dev/null || \
        printf "%b%s%b [%s]: " "$CYAN" "$prompt_text" "$NC" "$default_val" >&2
    else
        printf "%b%s%b: " "$CYAN" "$prompt_text" "$NC" >/dev/tty 2>/dev/null || \
        printf "%b%s%b: " "$CYAN" "$prompt_text" "$NC" >&2
    fi

    if [[ -r /dev/tty ]]; then
        IFS= read -r result </dev/tty || true
    else
        IFS= read -r result || true
    fi

    if [[ -z "$result" ]]; then
        echo "$default_val"
    else
        echo "$result"
    fi
}

prompt_yes_no() {
    local prompt_text="$1"
    local default_yn="${2:-y}"
    local hint="Y/n"
    [[ "$default_yn" == "n" ]] && hint="y/N"

    if [[ "$ASSUME_YES" -eq 1 ]]; then
        [[ "$default_yn" == "y" ]]
        return
    fi

    local ans=""
    printf "%b%s%b [%s]: " "$CYAN" "$prompt_text" "$NC" "$hint" >/dev/tty 2>/dev/null || \
    printf "%b%s%b [%s]: " "$CYAN" "$prompt_text" "$NC" "$hint" >&2

    if [[ -r /dev/tty ]]; then
        IFS= read -r ans </dev/tty || true
    else
        IFS= read -r ans || true
    fi

    ans="${ans:-$default_yn}"
    case "$ans" in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
        *)                 return 1 ;;
    esac
}

# ------------------------------------------------------------------------------
# System & Network Checks
# ------------------------------------------------------------------------------
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "请使用 root 权限运行本脚本（例如：sudo bash $0）"
    fi
}

require_linux_systemd() {
    if [[ "$(uname -s)" != "Linux" ]]; then
        die "本脚本仅支持 Linux 系统。macOS/NAS 请使用 docker/docker-compose.yml，OpenWrt 请使用 openwrt/setup-openwrt.sh。"
    fi
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
        die "未检测到 systemd。如果你在 OpenWrt 上，请使用 openwrt/setup-openwrt.sh；如果在容器内，请使用 Docker 方案。"
    fi
}

check_tun_device() {
    if [[ ! -c /dev/net/tun ]]; then
        log_warn "未检测到 /dev/net/tun，尝试加载 tun 内核模块..."
        modprobe tun 2>/dev/null || true
    fi
    if [[ ! -c /dev/net/tun ]]; then
        die "当前系统缺少 /dev/net/tun 设备，Phantun 无法运行。请在 VPS 面板开启 TUN/TAP 支持（常见于 OpenVZ/LXC）。"
    fi
}

detect_pkg_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        echo "apt"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    elif command -v yum >/dev/null 2>&1; then
        echo "yum"
    elif command -v pacman >/dev/null 2>&1; then
        echo "pacman"
    else
        echo "unknown"
    fi
}

install_dependencies() {
    local mode="$1" # wg | server | client
    local pm
    pm="$(detect_pkg_manager)"
    log_info "正在检查并安装系统依赖 (包管理器: ${pm})..."

    local need_wg=0 need_unzip=0
    case "$mode" in
        wg)     need_wg=1; need_unzip=0 ;;
        server) need_wg=1; need_unzip=1 ;;
        client) need_wg=0; need_unzip=1 ;;
    esac

    case "$pm" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            local pkgs=(iptables iproute2 curl ca-certificates)
            [[ "$need_wg" -eq 1 ]] && pkgs+=(wireguard-tools)
            [[ "$need_unzip" -eq 1 ]] && pkgs+=(unzip)
            apt-get install -y -qq "${pkgs[@]}"
            [[ "$need_wg" -eq 1 ]] && (apt-get install -y -qq qrencode >/dev/null 2>&1 || true)
            ;;
        dnf)
            local pkgs=(iptables iproute curl ca-certificates)
            [[ "$need_wg" -eq 1 ]] && pkgs+=(wireguard-tools)
            [[ "$need_unzip" -eq 1 ]] && pkgs+=(unzip)
            dnf install -y -q "${pkgs[@]}"
            [[ "$need_wg" -eq 1 ]] && (dnf install -y -q qrencode >/dev/null 2>&1 || true)
            ;;
        yum)
            [[ "$need_wg" -eq 1 ]] && (yum install -y -q epel-release >/dev/null 2>&1 || true)
            local pkgs=(iptables iproute curl ca-certificates)
            [[ "$need_wg" -eq 1 ]] && pkgs+=(wireguard-tools)
            [[ "$need_unzip" -eq 1 ]] && pkgs+=(unzip)
            yum install -y -q "${pkgs[@]}"
            [[ "$need_wg" -eq 1 ]] && (yum install -y -q qrencode >/dev/null 2>&1 || true)
            ;;
        pacman)
            local pkgs=(iptables iproute2 curl ca-certificates)
            [[ "$need_wg" -eq 1 ]] && pkgs+=(wireguard-tools qrencode)
            [[ "$need_unzip" -eq 1 ]] && pkgs+=(unzip)
            pacman -Sy --noconfirm --needed "${pkgs[@]}"
            ;;
        *)
            log_warn "未能识别的包管理器，跳过自动安装依赖，请确保已安装: curl iptables iproute2 $([[ "$need_unzip" -eq 1 ]] && echo unzip) $([[ "$need_wg" -eq 1 ]] && echo wireguard-tools)"
            ;;
    esac

    for bin in curl iptables ip; do
        command -v "$bin" >/dev/null 2>&1 || die "缺少必需命令: ${bin}"
    done
    if [[ "$need_unzip" -eq 1 ]]; then
        command -v unzip >/dev/null 2>&1 || die "缺少必需命令: unzip"
    fi
    if [[ "$need_wg" -eq 1 ]]; then
        command -v wg >/dev/null 2>&1 || die "缺少必需命令: wg (wireguard-tools)"
        command -v wg-quick >/dev/null 2>&1 || die "缺少必需命令: wg-quick (wireguard-tools)"
    fi
}

check_wireguard_kernel() {
    modprobe wireguard 2>/dev/null || true
    if ip link add dev __wg_probe type wireguard 2>/dev/null; then
        ip link del dev __wg_probe 2>/dev/null || true
        log_ok "内核 WireGuard 模块检测通过"
    else
        die "当前内核不支持 WireGuard（Linux 5.6+ 原生内置）。请升级内核或安装 wireguard-dkms 后重试。"
    fi
}

detect_wan_if_v4() {
    ip -4 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_wan_if_v6() {
    ip -6 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_public_ipv4() {
    local ip=""
    for url in "https://api4.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        ip="$(curl -4 -fsSL --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    ip -4 addr show scope global 2>/dev/null | awk '/inet / {print $2; exit}' | cut -d/ -f1
}

detect_public_ipv6() {
    local ip=""
    for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
        ip="$(curl -6 -fsSL --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ "$ip" == *:* ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
}

detect_lan_ip() {
    local wan_if
    wan_if="$(detect_wan_if_v4)"
    if [[ -n "$wan_if" ]]; then
        ip -4 addr show dev "$wan_if" scope global 2>/dev/null | awk '/inet / {print $2; exit}' | cut -d/ -f1
    fi
}

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}

validate_mtu() {
    local mtu="$1"
    [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 1280 && mtu <= 1428 ))
}

validate_mtu_direct() {
    local mtu="$1"
    [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 1280 && mtu <= 1440 ))
}

validate_keepalive() {
    local ka="$1"
    [[ "$ka" =~ ^[0-9]+$ ]] && (( ka >= 0 && ka <= 65535 ))
}

normalize_subnet_v4() {
    local raw="$1"
    # Allow formats like 10.66.66, 10.66.66.0, 10.66.66.0/24
    raw="${raw%/24}"
    raw="${raw%.0}"
    if [[ "$raw" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}"
        if (( a >= 1 && a <= 254 && b >= 0 && b <= 255 && c >= 0 && c <= 255 )); then
            echo "${a}.${b}.${c}"
            return 0
        fi
    fi
    return 1
}

format_host_port() {
    local host="$1" port="$2"
    if [[ "$host" == *:* && "$host" != \[*\] ]]; then
        echo "[${host}]:${port}"
    else
        echo "${host}:${port}"
    fi
}

pick_random_free_udp_port() {
    local tries=0 candidate
    while (( tries < 30 )); do
        candidate=$(( 20000 + (RANDOM % 40000) ))
        if ! check_port_in_use udp "$candidate"; then
            echo "$candidate"
            return 0
        fi
        tries=$((tries + 1))
    done
    echo "51820"
}

validate_peer_name() {
    local name="$1"
    [[ "$name" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]
}

check_port_in_use() {
    local proto="$1" # tcp | udp
    local port="$2"
    if command -v ss >/dev/null 2>&1; then
        if [[ "$proto" == "tcp" ]]; then
            ss -H -tln "sport = :${port}" 2>/dev/null | grep -q .
        else
            ss -H -uln "sport = :${port}" 2>/dev/null | grep -q .
        fi
    else
        return 1
    fi
}

# ------------------------------------------------------------------------------
# Phantun Binary Download & Self-Install
# ------------------------------------------------------------------------------
get_phantun_arch_asset() {
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   echo "phantun_x86_64-unknown-linux-musl.zip" ;;
        aarch64|arm64)  echo "phantun_aarch64-unknown-linux-musl.zip" ;;
        armv7l|armv7)   echo "phantun_armv7-unknown-linux-musleabihf.zip" ;;
        armv6l|arm)     echo "phantun_arm-unknown-linux-musleabihf.zip" ;;
        i686|i386)      echo "phantun_i686-unknown-linux-musl.zip" ;;
        mips)           echo "phantun_mips-unknown-linux-musl_nightly.zip" ;;
        mipsel)         echo "phantun_mipsel-unknown-linux-musl_nightly.zip" ;;
        mips64)         echo "phantun_mips64-unknown-linux-muslabi64_nightly.zip" ;;
        *)              die "不支持的 CPU 架构: ${arch}" ;;
    esac
}

get_latest_phantun_version() {
    local tag=""
    tag="$(curl -fsSL --max-time 8 "https://api.github.com/repos/dndx/phantun/releases/latest" 2>/dev/null \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
    if [[ -n "$tag" ]]; then
        echo "$tag"
    else
        echo "$PHANTUN_FALLBACK_VERSION"
    fi
}

install_phantun_binaries() {
    local force="${1:-0}"
    if [[ "$force" -eq 0 && -x /usr/local/bin/phantun_server && -x /usr/local/bin/phantun_client ]]; then
        log_ok "已检测到 Phantun 二进制文件，跳过下载（如需更新请运行 wg-tcp update）"
        return 0
    fi

    local version asset url tmp_dir
    version="$(get_latest_phantun_version)"
    asset="$(get_phantun_arch_asset)"
    url="https://github.com/dndx/phantun/releases/download/${version}/${asset}"

    log_info "正在下载 Phantun ${version} (${asset})..."
    tmp_dir="$(mktemp -d)"

    if ! curl -fsSL --retry 3 --connect-timeout 10 -o "${tmp_dir}/phantun.zip" "$url"; then
        rm -rf "$tmp_dir"
        die "下载 Phantun 失败: ${url}"
    fi

    unzip -q -o "${tmp_dir}/phantun.zip" -d "${tmp_dir}/extract"

    local srv_bin cli_bin
    srv_bin="$(find "${tmp_dir}/extract" -type f -name 'phantun_server' | head -n 1 || true)"
    cli_bin="$(find "${tmp_dir}/extract" -type f -name 'phantun_client' | head -n 1 || true)"

    if [[ -z "$srv_bin" || -z "$cli_bin" ]]; then
        rm -rf "$tmp_dir"
        die "压缩包中未找到 phantun_server / phantun_client"
    fi

    install -m 0755 "$srv_bin" /usr/local/bin/phantun_server
    install -m 0755 "$cli_bin" /usr/local/bin/phantun_client
    rm -rf "$tmp_dir"

    echo "$version" > "${CONF_DIR}/phantun.version"
    log_ok "Phantun ${version} 安装完成 (/usr/local/bin/phantun_server, /usr/local/bin/phantun_client)"
}

install_self_cli() {
    mkdir -p "$CONF_DIR" "$CLIENTS_DIR" "$LIB_DIR"
    if [[ -f "${BASH_SOURCE[0]:-}" && "${BASH_SOURCE[0]}" != "/dev/fd/"* && "${BASH_SOURCE[0]}" != "/proc/self/fd/"* ]]; then
        local src
        src="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
        if [[ "$src" != "$INSTALL_BIN" ]]; then
            install -m 0755 "$src" "$INSTALL_BIN"
            log_ok "管理工具已安装到 ${INSTALL_BIN}（随时输入 wg-tcp 打开管理菜单）"
        fi
    else
        # Executed via process substitution or pipe; fetch canonical script from GitHub
        if [[ -n "$REPO_SLUG" ]]; then
            local raw_url="https://raw.githubusercontent.com/${REPO_SLUG}/main/install.sh"
            if curl -fsSL --max-time 10 -o "${INSTALL_BIN}.tmp" "$raw_url" 2>/dev/null; then
                chmod 0755 "${INSTALL_BIN}.tmp"
                mv "${INSTALL_BIN}.tmp" "$INSTALL_BIN"
                log_ok "管理工具已安装到 ${INSTALL_BIN}（随时输入 wg-tcp 打开管理菜单）"
            else
                rm -f "${INSTALL_BIN}.tmp"
                log_warn "未能自动下载 ${INSTALL_BIN}，后续仍可通过 curl 一键命令运行。"
            fi
        fi
    fi
}

configure_sysctl() {
    local enable_ipv6="${1:-0}"
    log_info "配置内核 IP 转发与网络缓冲区 (${SYSCTL_FILE})..."
    cat > "$SYSCTL_FILE" <<EOF
# Managed by wg-tcp (WireGuard + Phantun)
net.ipv4.ip_forward = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
    if [[ "$enable_ipv6" -eq 1 ]]; then
        echo "net.ipv6.conf.all.forwarding = 1" >> "$SYSCTL_FILE"
    fi
    sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
    log_ok "内核 IP 转发已开启"
}

# ------------------------------------------------------------------------------
# Firewall Helper Scripts Generation
# ------------------------------------------------------------------------------
write_wg_firewall_script() {
    mkdir -p "$LIB_DIR"

    # WireGuard NAT & FORWARD & MSS Clamping (+ UDP INPUT for direct mode)
    cat > "${LIB_DIR}/firewall-wg.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /etc/wg-tcp/server.env

ACTION="${1:-up}"

ipt_add()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -A "$@"; }
ipt_ins()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -I "$@"; }
ipt_del()  { local t="$1"; shift; while iptables -t "$t" -C "$@" 2>/dev/null; do iptables -t "$t" -D "$@" 2>/dev/null || break; done; }
ipt6_add() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -A "$@"; }
ipt6_ins() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -I "$@"; }
ipt6_del() { local t="$1"; shift; while ip6tables -t "$t" -C "$@" 2>/dev/null; do ip6tables -t "$t" -D "$@" 2>/dev/null || break; done; }

case "$ACTION" in
    up)
        if [[ "${SERVER_MODE:-phantun}" == "direct" ]]; then
            ipt_ins filter INPUT -p udp --dport "$WG_PORT" -j ACCEPT
        fi
        ipt_ins filter FORWARD -i "$WG_IF" -j ACCEPT
        ipt_ins filter FORWARD -o "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        ipt_add nat POSTROUTING -s "${WG_SUBNET_V4}.0/24" -o "$WAN_IF" -j MASQUERADE
        ipt_add mangle FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        ipt_add mangle FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

        if [[ "${ENABLE_IPV6:-0}" -eq 1 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            if [[ "${SERVER_MODE:-phantun}" == "direct" ]]; then
                ipt6_ins filter INPUT -p udp --dport "$WG_PORT" -j ACCEPT
            fi
            ipt6_ins filter FORWARD -i "$WG_IF" -j ACCEPT
            ipt6_ins filter FORWARD -o "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
            ipt6_add nat POSTROUTING -s "${WG_SUBNET_V6}::/64" -o "$WAN_IF6" -j MASQUERADE
            ipt6_add mangle FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
            ipt6_add mangle FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        fi
        ;;
    down)
        if [[ "${SERVER_MODE:-phantun}" == "direct" ]]; then
            ipt_del filter INPUT -p udp --dport "$WG_PORT" -j ACCEPT
        fi
        ipt_del filter FORWARD -i "$WG_IF" -j ACCEPT
        ipt_del filter FORWARD -o "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        ipt_del nat POSTROUTING -s "${WG_SUBNET_V4}.0/24" -o "$WAN_IF" -j MASQUERADE
        ipt_del mangle FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        ipt_del mangle FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

        if [[ "${ENABLE_IPV6:-0}" -eq 1 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            if [[ "${SERVER_MODE:-phantun}" == "direct" ]]; then
                ipt6_del filter INPUT -p udp --dport "$WG_PORT" -j ACCEPT
            fi
            ipt6_del filter FORWARD -i "$WG_IF" -j ACCEPT
            ipt6_del filter FORWARD -o "$WG_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
            ipt6_del nat POSTROUTING -s "${WG_SUBNET_V6}::/64" -o "$WAN_IF6" -j MASQUERADE
            ipt6_del mangle FORWARD -i "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
            ipt6_del mangle FORWARD -o "$WG_IF" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        fi
        ;;
esac
EOF
    chmod 0755 "${LIB_DIR}/firewall-wg.sh"
}

write_server_firewall_scripts() {
    write_wg_firewall_script

    # Phantun Server DNAT & FORWARD
    cat > "${LIB_DIR}/firewall-server.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /etc/wg-tcp/server.env

ACTION="${1:-up}"

ipt_add()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -A "$@"; }
ipt_ins()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -I "$@"; }
ipt_del()  { local t="$1"; shift; while iptables -t "$t" -C "$@" 2>/dev/null; do iptables -t "$t" -D "$@" 2>/dev/null || break; done; }
ipt6_add() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -A "$@"; }
ipt6_ins() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -I "$@"; }
ipt6_del() { local t="$1"; shift; while ip6tables -t "$t" -C "$@" 2>/dev/null; do ip6tables -t "$t" -D "$@" 2>/dev/null || break; done; }

case "$ACTION" in
    up)
        ipt_add nat PREROUTING -i "$WAN_IF" -p tcp --dport "$PHANTUN_TCP_PORT" -j DNAT --to-destination "$PHANTUN_TUN_PEER"
        ipt_ins filter FORWARD -i "$WAN_IF" -o "$PHANTUN_TUN" -p tcp -d "$PHANTUN_TUN_PEER" --dport "$PHANTUN_TCP_PORT" -j ACCEPT
        ipt_ins filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF" -s "$PHANTUN_TUN_PEER" -j ACCEPT

        if [[ "${ENABLE_IPV6:-0}" -eq 1 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            ipt6_add nat PREROUTING -i "$WAN_IF6" -p tcp --dport "$PHANTUN_TCP_PORT" -j DNAT --to-destination "$PHANTUN_TUN_PEER6"
            ipt6_ins filter FORWARD -i "$WAN_IF6" -o "$PHANTUN_TUN" -p tcp -d "$PHANTUN_TUN_PEER6" --dport "$PHANTUN_TCP_PORT" -j ACCEPT
            ipt6_ins filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF6" -s "$PHANTUN_TUN_PEER6" -j ACCEPT
        fi
        ;;
    down)
        ipt_del nat PREROUTING -i "$WAN_IF" -p tcp --dport "$PHANTUN_TCP_PORT" -j DNAT --to-destination "$PHANTUN_TUN_PEER"
        ipt_del filter FORWARD -i "$WAN_IF" -o "$PHANTUN_TUN" -p tcp -d "$PHANTUN_TUN_PEER" --dport "$PHANTUN_TCP_PORT" -j ACCEPT
        ipt_del filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF" -s "$PHANTUN_TUN_PEER" -j ACCEPT

        if [[ "${ENABLE_IPV6:-0}" -eq 1 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            ipt6_del nat PREROUTING -i "$WAN_IF6" -p tcp --dport "$PHANTUN_TCP_PORT" -j DNAT --to-destination "$PHANTUN_TUN_PEER6"
            ipt6_del filter FORWARD -i "$WAN_IF6" -o "$PHANTUN_TUN" -p tcp -d "$PHANTUN_TUN_PEER6" --dport "$PHANTUN_TCP_PORT" -j ACCEPT
            ipt6_del filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF6" -s "$PHANTUN_TUN_PEER6" -j ACCEPT
        fi
        ;;
esac
EOF
    chmod 0755 "${LIB_DIR}/firewall-server.sh"
}

write_client_firewall_script() {
    mkdir -p "$LIB_DIR"
    cat > "${LIB_DIR}/firewall-client.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source /etc/wg-tcp/client.env

ACTION="${1:-up}"

ipt_add()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -A "$@"; }
ipt_ins()  { local t="$1"; shift; iptables -t "$t" -C "$@" 2>/dev/null || iptables -t "$t" -I "$@"; }
ipt_del()  { local t="$1"; shift; while iptables -t "$t" -C "$@" 2>/dev/null; do iptables -t "$t" -D "$@" 2>/dev/null || break; done; }
ipt6_add() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -A "$@"; }
ipt6_ins() { local t="$1"; shift; ip6tables -t "$t" -C "$@" 2>/dev/null || ip6tables -t "$t" -I "$@"; }
ipt6_del() { local t="$1"; shift; while ip6tables -t "$t" -C "$@" 2>/dev/null; do ip6tables -t "$t" -D "$@" 2>/dev/null || break; done; }

case "$ACTION" in
    up)
        ipt_add nat POSTROUTING -s "$PHANTUN_TUN_PEER" -o "$WAN_IF" -j MASQUERADE
        ipt_ins filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF" -s "$PHANTUN_TUN_PEER" -j ACCEPT
        ipt_ins filter FORWARD -i "$WAN_IF" -o "$PHANTUN_TUN" -d "$PHANTUN_TUN_PEER" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        if [[ "${LOCAL_BIND_IP}" != "127.0.0.1" && "${LOCAL_BIND_IP}" != "::1" ]]; then
            ipt_ins filter INPUT -p udp --dport "$LOCAL_UDP_PORT" -j ACCEPT
        fi

        if [[ "${CLIENT_IPV4_ONLY:-1}" -eq 0 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            ipt6_add nat POSTROUTING -s "$PHANTUN_TUN_PEER6" -o "$WAN_IF6" -j MASQUERADE
            ipt6_ins filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF6" -s "$PHANTUN_TUN_PEER6" -j ACCEPT
            ipt6_ins filter FORWARD -i "$WAN_IF6" -o "$PHANTUN_TUN" -d "$PHANTUN_TUN_PEER6" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        fi
        ;;
    down)
        ipt_del nat POSTROUTING -s "$PHANTUN_TUN_PEER" -o "$WAN_IF" -j MASQUERADE
        ipt_del filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF" -s "$PHANTUN_TUN_PEER" -j ACCEPT
        ipt_del filter FORWARD -i "$WAN_IF" -o "$PHANTUN_TUN" -d "$PHANTUN_TUN_PEER" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        if [[ "${LOCAL_BIND_IP}" != "127.0.0.1" && "${LOCAL_BIND_IP}" != "::1" ]]; then
            ipt_del filter INPUT -p udp --dport "$LOCAL_UDP_PORT" -j ACCEPT
        fi

        if [[ "${CLIENT_IPV4_ONLY:-1}" -eq 0 && -n "${WAN_IF6:-}" ]] && command -v ip6tables >/dev/null 2>&1; then
            ipt6_del nat POSTROUTING -s "$PHANTUN_TUN_PEER6" -o "$WAN_IF6" -j MASQUERADE
            ipt6_del filter FORWARD -i "$PHANTUN_TUN" -o "$WAN_IF6" -s "$PHANTUN_TUN_PEER6" -j ACCEPT
            ipt6_del filter FORWARD -i "$WAN_IF6" -o "$PHANTUN_TUN" -d "$PHANTUN_TUN_PEER6" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        fi
        ;;
esac
EOF
    chmod 0755 "${LIB_DIR}/firewall-client.sh"
}

# ------------------------------------------------------------------------------
# Peer Management & Surge / WireGuard Config Rendering
# ------------------------------------------------------------------------------
allocate_next_peer_octet() {
    # Find lowest unused octet in 2..254
    local used_octets=""
    if [[ -d "$CLIENTS_DIR" ]]; then
        used_octets="$(grep -h '^PEER_OCTET=' "${CLIENTS_DIR}"/*/peer.env 2>/dev/null | cut -d= -f2 | tr -d '"' || true)"
    fi
    local i
    for ((i = 2; i <= 254; i++)); do
        if ! grep -qx "$i" <<< "$used_octets"; then
            echo "$i"
            return 0
        fi
    done
    die "WireGuard 子网 IP 已用尽（最多支持 253 个客户端）"
}

render_peer_configs() {
    local peer_name="$1"
    local endpoint_override="${2:-}"

    # shellcheck disable=SC1090
    source "$SERVER_ENV"
    local peer_dir="${CLIENTS_DIR}/${peer_name}"
    [[ -f "${peer_dir}/peer.env" ]] || die "未找到客户端: ${peer_name}"
    # shellcheck disable=SC1090
    source "${peer_dir}/peer.env"

    local mode="${SERVER_MODE:-phantun}"
    local dns="${WG_DNS:-1.1.1.1, 8.8.8.8}"
    local keepalive="${WG_KEEPALIVE:-25}"
    local default_ep proxy_name section_name header_tip

    if [[ "$mode" == "direct" ]]; then
        default_ep="$(format_host_port "${PUBLIC_IP}" "${WG_PORT}")"
        proxy_name="WG-${peer_name}"
        section_name="wg-${peer_name}"
        header_tip="# 普通 WireGuard 直连节点：直接粘贴进 Surge 配置即可使用"
    else
        default_ep="${SURGE_ENDPOINT_HINT:-<PHANTUN_CLIENT_IP>:51820}"
        proxy_name="WG-TCP-${peer_name}"
        section_name="wg-tcp-${peer_name}"
        header_tip="# 请确保 endpoint 指向运行 phantun_client 的地址（软路由/中转机/Docker）"
    fi

    local endpoint="${endpoint_override:-${default_ep}}"
    local allowed_ips="0.0.0.0/0"
    local self_ip_v6_line=""
    local wg_addr_line="${PEER_IPV4}/32"

    if [[ "${ENABLE_IPV6:-0}" -eq 1 && -n "${PEER_IPV6:-}" ]]; then
        allowed_ips="0.0.0.0/0, ::/0"
        self_ip_v6_line="self-ip-v6 = ${PEER_IPV6}"
        wg_addr_line="${PEER_IPV4}/32, ${PEER_IPV6}/128"
    fi

    local surge_peer_opts="public-key = ${SERVER_PUBLIC_KEY}, allowed-ips = \"${allowed_ips}\", endpoint = ${endpoint}"
    if [[ "${keepalive}" -gt 0 ]]; then
        surge_peer_opts="${surge_peer_opts}, keepalive = ${keepalive}"
    fi
    if [[ -n "${PEER_PSK:-}" ]]; then
        surge_peer_opts="${surge_peer_opts}, preshared-key = ${PEER_PSK}"
    fi

    # 1. Surge configuration snippet
    {
        echo "# ============================================================"
        echo "# Surge 配置 (客户端: ${peer_name})"
        echo "${header_tip}"
        echo "# ============================================================"
        echo ""
        echo "[Proxy]"
        echo "${proxy_name} = wireguard, section-name = ${section_name}"
        echo ""
        echo "[WireGuard ${section_name}]"
        echo "private-key = ${PEER_PRIVATE_KEY}"
        echo "self-ip = ${PEER_IPV4}"
        [[ -n "$self_ip_v6_line" ]] && echo "$self_ip_v6_line"
        echo "dns-server = ${dns}"
        echo "mtu = ${WG_MTU}"
        echo "peer = (${surge_peer_opts})"
    } > "${peer_dir}/surge.conf"
    chmod 0600 "${peer_dir}/surge.conf"

    # 2. Standard WireGuard configuration
    {
        echo "[Interface]"
        echo "PrivateKey = ${PEER_PRIVATE_KEY}"
        echo "Address = ${wg_addr_line}"
        echo "DNS = ${dns}"
        echo "MTU = ${WG_MTU}"
        echo ""
        echo "[Peer]"
        echo "PublicKey = ${SERVER_PUBLIC_KEY}"
        [[ -n "${PEER_PSK:-}" ]] && echo "PresharedKey = ${PEER_PSK}"
        echo "AllowedIPs = ${allowed_ips}"
        echo "Endpoint = ${endpoint}"
        [[ "${keepalive}" -gt 0 ]] && echo "PersistentKeepalive = ${keepalive}"
    } > "${peer_dir}/wg.conf"
    chmod 0600 "${peer_dir}/wg.conf"
}

sync_wireguard_live() {
    # shellcheck disable=SC1090
    source "$SERVER_ENV"
    if ip link show "$WG_IF" >/dev/null 2>&1; then
        wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF")
    fi
}

cmd_add_peer() {
    require_root
    [[ -f "$SERVER_ENV" ]] || die "本机尚未部署服务端，请先运行服务端部署。"
    # shellcheck disable=SC1090
    source "$SERVER_ENV"

    local peer_name="${1:-}"
    if [[ -z "$peer_name" ]]; then
        peer_name="$(prompt_input "请输入新客户端名称（仅限字母/数字/_/-）" "surge2")"
    fi
    validate_peer_name "$peer_name" || die "客户端名称不合法：仅支持字母、数字、下划线和短横线（1-32 字符）"

    local peer_dir="${CLIENTS_DIR}/${peer_name}"
    [[ ! -d "$peer_dir" ]] || die "客户端 '${peer_name}' 已存在！"

    local octet
    octet="$(allocate_next_peer_octet)"
    local peer_ipv4="${WG_SUBNET_V4}.${octet}"
    local peer_ipv6=""
    local allowed_peer="${peer_ipv4}/32"
    if [[ "${ENABLE_IPV6:-0}" -eq 1 ]]; then
        peer_ipv6="${WG_SUBNET_V6}::${octet}"
        allowed_peer="${peer_ipv4}/32, ${peer_ipv6}/128"
    fi

    umask 077
    local peer_priv peer_pub peer_psk=""
    peer_priv="$(wg genkey)"
    peer_pub="$(printf '%s' "$peer_priv" | wg pubkey)"
    if [[ "${USE_PSK:-1}" -eq 1 ]]; then
        peer_psk="$(wg genpsk)"
    fi

    mkdir -p "$peer_dir"
    cat > "${peer_dir}/peer.env" <<EOF
PEER_NAME="${peer_name}"
PEER_OCTET="${octet}"
PEER_IPV4="${peer_ipv4}"
PEER_IPV6="${peer_ipv6}"
PEER_PRIVATE_KEY="${peer_priv}"
PEER_PUBLIC_KEY="${peer_pub}"
PEER_PSK="${peer_psk}"
EOF
    chmod 0600 "${peer_dir}/peer.env"

    # Append peer block to wg0.conf
    {
        echo ""
        echo "# BEGIN_PEER ${peer_name}"
        echo "[Peer]"
        echo "PublicKey = ${peer_pub}"
        [[ -n "$peer_psk" ]] && echo "PresharedKey = ${peer_psk}"
        echo "AllowedIPs = ${allowed_peer}"
        echo "# END_PEER ${peer_name}"
    } >> "${WG_CONF_DIR}/${WG_IF}.conf"

    sync_wireguard_live
    render_peer_configs "$peer_name"

    log_ok "已添加客户端 '${peer_name}' (隧道 IP: ${peer_ipv4}${peer_ipv6:+, ${peer_ipv6}})"
    echo ""
    cmd_show_surge "$peer_name"
}

cmd_remove_peer() {
    require_root
    [[ -f "$SERVER_ENV" ]] || die "本机尚未部署服务端。"
    # shellcheck disable=SC1090
    source "$SERVER_ENV"

    local peer_name="${1:-}"
    if [[ -z "$peer_name" ]]; then
        cmd_list_peers
        peer_name="$(prompt_input "请输入要删除的客户端名称")"
    fi
    [[ -n "$peer_name" ]] || die "客户端名称不能为空"
    local peer_dir="${CLIENTS_DIR}/${peer_name}"
    [[ -d "$peer_dir" ]] || die "未找到客户端: ${peer_name}"

    local wg_conf="${WG_CONF_DIR}/${WG_IF}.conf"
    # Remove block between # BEGIN_PEER <name> and # END_PEER <name>
    local tmp_conf
    tmp_conf="$(mktemp)"
    awk -v target="$peer_name" '
        $0 == "# BEGIN_PEER " target { skip=1; next }
        $0 == "# END_PEER " target   { skip=0; next }
        !skip { print }
    ' "$wg_conf" > "$tmp_conf"
    chmod 0600 "$tmp_conf"
    mv "$tmp_conf" "$wg_conf"

    rm -rf "$peer_dir"
    sync_wireguard_live
    log_ok "已删除客户端 '${peer_name}' 并热重载 WireGuard 配置"
}

cmd_list_peers() {
    require_root
    [[ -f "$SERVER_ENV" ]] || die "本机尚未部署服务端。"
    # shellcheck disable=SC1090
    source "$SERVER_ENV"

    echo -e "${BOLD}=== 已配置的客户端列表 ===${NC}"
    local found=0
    for f in "${CLIENTS_DIR}"/*/peer.env; do
        [[ -f "$f" ]] || continue
        found=1
        # shellcheck disable=SC1090
        source "$f"
        printf "  - %-16s IPv4: %-14s %s\n" \
            "$PEER_NAME" "$PEER_IPV4" "${PEER_IPV6:+IPv6: $PEER_IPV6}"
    done
    if [[ "$found" -eq 0 ]]; then
        echo "  （暂无客户端）"
    fi
    echo ""
    if ip link show "$WG_IF" >/dev/null 2>&1; then
        echo -e "${BOLD}=== WireGuard 实时连接状态 ===${NC}"
        wg show "$WG_IF"
    fi
}

cmd_show_surge() {
    require_root
    [[ -f "$SERVER_ENV" ]] || die "本机尚未部署服务端。"
    # shellcheck disable=SC1090
    source "$SERVER_ENV"

    local peer_name="${1:-}"
    local endpoint_override="${2:-}"

    if [[ -z "$peer_name" ]]; then
        local first_dir
        first_dir="$(find "$CLIENTS_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | head -n 1 || true)"
        [[ -n "$first_dir" ]] || die "当前没有任何客户端，请先运行 wg-tcp add-peer"
        peer_name="$(basename "$first_dir")"
    fi

    if [[ -n "$endpoint_override" ]]; then
        render_peer_configs "$peer_name" "$endpoint_override"
    elif [[ ! -f "${CLIENTS_DIR}/${peer_name}/surge.conf" ]]; then
        render_peer_configs "$peer_name"
    fi

    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    cat "${CLIENTS_DIR}/${peer_name}/surge.conf"
    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${YELLOW}配置文件已保存:${NC}"
    echo "  Surge 配置:     ${CLIENTS_DIR}/${peer_name}/surge.conf"
    echo "  标准 WG 配置:   ${CLIENTS_DIR}/${peer_name}/wg.conf"
    if [[ "${SERVER_MODE:-phantun}" == "direct" ]]; then
        echo -e "${YELLOW}提示:${NC} 如需改用域名或其他 IP 重生成配置，请运行："
        echo "  wg-tcp show-surge ${peer_name} <你的域名或IP>:${WG_PORT}"
    else
        echo -e "${YELLOW}提示:${NC} 如需替换 endpoint 立即重生成，请运行："
        echo "  wg-tcp show-surge ${peer_name} <你的中转机或软路由IP>:51820"
    fi
    echo ""

    if command -v qrencode >/dev/null 2>&1 && [[ -t 1 ]]; then
        if prompt_yes_no "是否显示标准 WireGuard 二维码（供官方 WireGuard App 扫码）？" "n"; then
            qrencode -t ansiutf8 < "${CLIENTS_DIR}/${peer_name}/wg.conf"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Mode 0: Deploy Standard Direct WireGuard Server (One-Click or Step-by-Step)
# ------------------------------------------------------------------------------
cmd_deploy_wg() {
    require_root
    require_linux_systemd

    local wg_port="" mtu="" enable_ipv6="" peer_name="" public_ip="" subnet_input="" dns_input="" use_psk="" keepalive=""
    local prev_assume_yes="$ASSUME_YES"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --wg-port|--port|-p) wg_port="$2"; shift 2 ;;
            --mtu)               mtu="$2"; shift 2 ;;
            --subnet)            subnet_input="$2"; shift 2 ;;
            --dns)               dns_input="$2"; shift 2 ;;
            --ipv6)              enable_ipv6="1"; shift ;;
            --no-ipv6)           enable_ipv6="0"; shift ;;
            --psk)               use_psk="1"; shift ;;
            --no-psk)            use_psk="0"; shift ;;
            --keepalive)         keepalive="$2"; shift 2 ;;
            --peer)              peer_name="$2"; shift 2 ;;
            --public-ip)         public_ip="$2"; shift 2 ;;
            --yes|-y|--quick)    ASSUME_YES=1; shift ;;
            *)                   die "未知参数: $1" ;;
        esac
    done

    echo -e "${BOLD}${CYAN}============================================================${NC}"
    if [[ "$ASSUME_YES" -eq 1 ]]; then
        echo -e "${BOLD}${CYAN}  部署模式：普通 WireGuard 直连节点（一键极速模式）${NC}"
    else
        echo -e "${BOLD}${CYAN}  部署模式：普通 WireGuard 直连节点（逐步自定义配置）${NC}"
    fi
    echo -e "${BOLD}${CYAN}============================================================${NC}"

    if [[ -f "$SERVER_ENV" ]]; then
        if [[ "$ASSUME_YES" -eq 1 ]]; then
            log_warn "检测到本机已部署过服务端，非交互模式下将自动覆盖现有配置..."
        elif ! prompt_yes_no "检测到本机已部署过服务端，继续将覆盖现有配置并重建密钥，确认覆盖？" "n"; then
            ASSUME_YES="$prev_assume_yes"
            log_info "已取消。"
            return 0
        fi
        # Cleanly stop any previous services (including Phantun if switching from Phantun to direct WG)
        if systemctl is-active --quiet phantun-server 2>/dev/null || [[ -f /etc/systemd/system/phantun-server.service ]]; then
            systemctl disable --now phantun-server.service 2>/dev/null || true
            [[ -x "${LIB_DIR}/firewall-server.sh" ]] && "${LIB_DIR}/firewall-server.sh" down 2>/dev/null || true
        fi
        systemctl stop wg-quick@wg0 2>/dev/null || true
    fi

    install_dependencies "wg"
    check_wireguard_kernel

    local wan_if wan_if6 detected_v4 detected_v6
    wan_if="$(detect_wan_if_v4)"
    [[ -n "$wan_if" ]] || die "未能检测到默认 IPv4 出口网卡"
    wan_if6="$(detect_wan_if_v6 || true)"
    detected_v4="$(detect_public_ipv4 || true)"
    detected_v6="$(detect_public_ipv6 || true)"

    log_info "检测到出口网卡: ${wan_if}${wan_if6:+ (IPv6: ${wan_if6})}"
    log_info "检测到公网 IPv4: ${detected_v4:-未知}${detected_v6:+ | IPv6: ${detected_v6}}"

    # Step 1: Public IP / Domain
    if [[ -z "$public_ip" ]]; then
        public_ip="$(prompt_input "[1/8] VPS 公网 IP 或域名（将直接写入 Surge endpoint）" "${detected_v4}")"
    fi
    [[ -n "$public_ip" ]] || die "公网 IP/域名不能为空"

    # Step 2: WireGuard UDP Port
    if [[ -z "$wg_port" ]]; then
        local default_wg_port="51820"
        if check_port_in_use udp "$default_wg_port"; then
            default_wg_port="$(pick_random_free_udp_port)"
        fi
        wg_port="$(prompt_input "[2/8] WireGuard 监听 UDP 端口（输入 random 随机生成高位端口）" "${default_wg_port}")"
    fi
    if [[ "$wg_port" == "random" || "$wg_port" == "rand" ]]; then
        wg_port="$(pick_random_free_udp_port)"
        log_info "已自动选择空闲 UDP 端口: ${wg_port}"
    fi
    validate_port "$wg_port" || die "无效 UDP 端口: ${wg_port}"
    if check_port_in_use udp "$wg_port"; then
        if [[ "$ASSUME_YES" -eq 1 ]]; then
            wg_port="$(pick_random_free_udp_port)"
            log_warn "原 UDP 端口已被占用，已自动切换为空闲端口: ${wg_port}"
        else
            log_warn "端口 UDP ${wg_port} 当前已被占用！"
            prompt_yes_no "是否仍坚持使用 UDP ${wg_port}？" "n" || die "请重新选择未占用的 UDP 端口"
        fi
    fi

    # Step 3: Tunnel Subnet
    if [[ -z "$subnet_input" ]]; then
        subnet_input="$(prompt_input "[3/8] WireGuard 隧道内网网段（如 10.66.66 表示 10.66.66.0/24）" "10.66.66")"
    fi
    local wg_subnet_v4
    wg_subnet_v4="$(normalize_subnet_v4 "$subnet_input")" || die "无效 IPv4 网段: ${subnet_input}（示例: 10.66.66 或 10.66.66.0/24）"

    # Step 4: MTU
    if [[ -z "$mtu" ]]; then
        mtu="$(prompt_input "[4/8] WireGuard MTU（推荐 1420 标准高速；如遇 PPPoE/蜂窝卡顿可填 1280）" "1420")"
    fi
    validate_mtu_direct "$mtu" || die "MTU 必须在 1280 到 1440 之间"

    # Step 5: DNS
    if [[ -z "$dns_input" ]]; then
        if [[ "$ASSUME_YES" -eq 1 ]]; then
            dns_input="1.1.1.1, 8.8.8.8"
        else
            echo -e "${CYAN}[5/8] 请选择客户端隧道 DNS：${NC}"
            echo "  1) Cloudflare + Google (1.1.1.1, 8.8.8.8) [推荐]"
            echo "  2) Cloudflare (1.1.1.1, 1.0.0.1)"
            echo "  3) Google (8.8.8.8, 8.8.4.4)"
            echo "  4) Quad9 (9.9.9.9, 149.112.112.112)"
            echo "  5) 自定义 DNS"
            local dns_choice
            dns_choice="$(prompt_input "请选择 DNS 编号 [1-5]" "1")"
            case "$dns_choice" in
                1) dns_input="1.1.1.1, 8.8.8.8" ;;
                2) dns_input="1.1.1.1, 1.0.0.1" ;;
                3) dns_input="8.8.8.8, 8.8.4.4" ;;
                4) dns_input="9.9.9.9, 149.112.112.112" ;;
                5) dns_input="$(prompt_input "请输入自定义 DNS（多个用英文逗号分隔）" "1.1.1.1, 8.8.8.8")" ;;
                *) dns_input="1.1.1.1, 8.8.8.8" ;;
            esac
        fi
    fi
    [[ -n "$dns_input" ]] || dns_input="1.1.1.1, 8.8.8.8"

    # Step 6: IPv6
    if [[ -z "$enable_ipv6" ]]; then
        if [[ -n "$wan_if6" && -n "$detected_v6" ]]; then
            if prompt_yes_no "[6/8] 检测到本机拥有 IPv6 (${detected_v6})，是否启用 IPv6 隧道支持？" "n"; then
                enable_ipv6="1"
            else
                enable_ipv6="0"
            fi
        else
            enable_ipv6="0"
        fi
    fi

    # Step 7: PresharedKey & Keepalive
    if [[ -z "$use_psk" ]]; then
        if prompt_yes_no "[7/8] 是否启用 PresharedKey 预共享密钥（增强安全，Surge 原生支持）？" "y"; then
            use_psk="1"
        else
            use_psk="0"
        fi
    fi

    if [[ -z "$keepalive" ]]; then
        if [[ "$ASSUME_YES" -eq 1 ]]; then
            keepalive="25"
        else
            keepalive="$(prompt_input "[7/8] NAT 心跳保活间隔（秒，填 0 关闭，建议 25）" "25")"
        fi
    fi
    validate_keepalive "$keepalive" || die "Keepalive 必须为 0-65535 之间的整数"

    # Step 8: Initial Peer Name
    if [[ -z "$peer_name" ]]; then
        peer_name="$(prompt_input "[8/8] 首个客户端名称（仅限字母/数字/_/-）" "surge")"
    fi
    validate_peer_name "$peer_name" || die "客户端名称不合法: ${peer_name}"

    # Summary confirmation in step-by-step mode
    if [[ "$ASSUME_YES" -eq 0 ]]; then
        echo ""
        echo -e "${BOLD}${CYAN}──────────── 配置确认清单 ────────────${NC}"
        echo "  节点模式:     普通 WireGuard 直连 (直连 Surge)"
        echo "  对外地址:     $(format_host_port "${public_ip}" "${wg_port}") (UDP)"
        echo "  隧道网段:     ${wg_subnet_v4}.0/24$([[ "$enable_ipv6" -eq 1 ]] && echo " + fd42:42:42::/64")"
        echo "  MTU:          ${mtu}"
        echo "  客户端 DNS:   ${dns_input}"
        echo "  PresharedKey: $([[ "$use_psk" -eq 1 ]] && echo "启用" || echo "禁用")"
        echo "  Keepalive:    ${keepalive}s"
        echo "  首个客户端:   ${peer_name}"
        echo -e "${BOLD}${CYAN}──────────────────────────────────────${NC}"
        if ! prompt_yes_no "确认按以上参数开始安装？" "y"; then
            ASSUME_YES="$prev_assume_yes"
            log_info "已取消安装。"
            return 0
        fi
    fi

    mkdir -p "$CONF_DIR" "$CLIENTS_DIR" "$LIB_DIR" "$WG_CONF_DIR"
    chmod 0700 "$CONF_DIR" "$CLIENTS_DIR" "$WG_CONF_DIR"

    install_self_cli
    configure_sysctl "$enable_ipv6"

    umask 077
    local srv_priv srv_pub
    srv_priv="$(wg genkey)"
    srv_pub="$(printf '%s' "$srv_priv" | wg pubkey)"

    local wg_if="wg0"
    local wg_subnet_v6="fd42:42:42"
    local direct_ep
    direct_ep="$(format_host_port "${public_ip}" "${wg_port}")"

    cat > "$SERVER_ENV" <<EOF
ROLE="server"
SERVER_MODE="direct"
WAN_IF="${wan_if}"
WAN_IF6="${wan_if6}"
PUBLIC_IP="${public_ip}"
PUBLIC_IPV6="${detected_v6}"
WG_IF="${wg_if}"
WG_PORT="${wg_port}"
WG_MTU="${mtu}"
WG_DNS="${dns_input}"
WG_KEEPALIVE="${keepalive}"
USE_PSK="${use_psk}"
WG_SUBNET_V4="${wg_subnet_v4}"
WG_SUBNET_V6="${wg_subnet_v6}"
SERVER_PUBLIC_KEY="${srv_pub}"
ENABLE_IPV6="${enable_ipv6}"
SURGE_ENDPOINT_HINT="${direct_ep}"
EOF
    chmod 0600 "$SERVER_ENV"

    write_wg_firewall_script

    local wg_addr="${wg_subnet_v4}.1/24"
    [[ "$enable_ipv6" -eq 1 ]] && wg_addr="${wg_addr}, ${wg_subnet_v6}::1/64"

    cat > "${WG_CONF_DIR}/${wg_if}.conf" <<EOF
[Interface]
Address = ${wg_addr}
ListenPort = ${wg_port}
PrivateKey = ${srv_priv}
MTU = ${mtu}
PostUp = ${LIB_DIR}/firewall-wg.sh up
PostDown = ${LIB_DIR}/firewall-wg.sh down
EOF
    chmod 0600 "${WG_CONF_DIR}/${wg_if}.conf"

    # Open UDP port on UFW / firewalld if active
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        log_info "检测到 UFW 处于开启状态，放行 UDP ${wg_port}..."
        ufw allow "${wg_port}/udp" >/dev/null 2>&1 || true
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        log_info "检测到 firewalld 处于开启状态，放行 UDP ${wg_port}..."
        firewall-cmd --permanent --add-port="${wg_port}/udp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    systemctl daemon-reload
    systemctl enable --now "wg-quick@${wg_if}.service"
    sleep 1
    systemctl is-active --quiet "wg-quick@${wg_if}.service" || die "wg-quick@${wg_if} 启动失败，请检查: journalctl -u wg-quick@${wg_if} -e"

    # Clean old client records on fresh deploy & create initial peer
    rm -rf "${CLIENTS_DIR:?}"/* 2>/dev/null || true
    cmd_add_peer "$peer_name"

    ASSUME_YES="$prev_assume_yes"

    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "${BOLD}${GREEN}  普通 WireGuard 直连节点部署成功！${NC}"
    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "${YELLOW}【第 1 步】请在你的 VPS 云商安全组/防火墙放行：${NC}"
    echo -e "  入站协议: ${BOLD}UDP${NC}  端口: ${BOLD}${wg_port}${NC}"
    echo ""
    echo -e "${YELLOW}【第 2 步】将上方 Surge 配置直接粘贴进 Surge（macOS / iOS）即可直连使用！${NC}"
    echo -e "  节点地址已自动填好: ${BOLD}${direct_ep}${NC}"
    echo -e "${YELLOW}日常管理：${NC}随时输入 ${BOLD}wg-tcp${NC} 即可增删客户端、查看 Surge 配置/二维码或检查状态。"
}

# ------------------------------------------------------------------------------
# Mode 1: Deploy Server (Overseas VPS: WireGuard + Phantun Server)
# ------------------------------------------------------------------------------
cmd_deploy_server() {
    require_root
    require_linux_systemd
    check_tun_device

    local tcp_port="" wg_port="" mtu="" enable_ipv6="" peer_name="" endpoint_hint="" public_ip=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --tcp-port)   tcp_port="$2"; shift 2 ;;
            --wg-port)    wg_port="$2"; shift 2 ;;
            --mtu)        mtu="$2"; shift 2 ;;
            --ipv6)       enable_ipv6="1"; shift ;;
            --no-ipv6)    enable_ipv6="0"; shift ;;
            --peer)       peer_name="$2"; shift 2 ;;
            --endpoint)   endpoint_hint="$2"; shift 2 ;;
            --public-ip)  public_ip="$2"; shift 2 ;;
            --yes|-y)     ASSUME_YES=1; shift ;;
            *)            die "未知参数: $1" ;;
        esac
    done

    echo -e "${BOLD}${CYAN}============================================================${NC}"
    echo -e "${BOLD}${CYAN}  部署模式：海外 VPS 服务端 (WireGuard + Phantun Server)${NC}"
    echo -e "${BOLD}${CYAN}============================================================${NC}"

    if [[ -f "$SERVER_ENV" ]]; then
        if [[ "$ASSUME_YES" -eq 1 ]]; then
            log_warn "检测到本机已部署过服务端，非交互模式下将自动覆盖现有配置..."
        elif ! prompt_yes_no "检测到本机已部署过服务端，继续将覆盖现有配置，确认覆盖？" "n"; then
            log_info "已取消。"
            return 0
        fi
        systemctl stop phantun-server 2>/dev/null || true
        systemctl stop wg-quick@wg0 2>/dev/null || true
    fi

    install_dependencies "server"
    check_wireguard_kernel

    local wan_if wan_if6 detected_v4 detected_v6
    wan_if="$(detect_wan_if_v4)"
    [[ -n "$wan_if" ]] || die "未能检测到默认 IPv4 出口网卡"
    wan_if6="$(detect_wan_if_v6 || true)"
    detected_v4="$(detect_public_ipv4 || true)"
    detected_v6="$(detect_public_ipv6 || true)"

    log_info "检测到出口网卡: ${wan_if}${wan_if6:+ (IPv6: ${wan_if6})}"
    log_info "检测到公网 IPv4: ${detected_v4:-未知}${detected_v6:+ | IPv6: ${detected_v6}}"

    if [[ -z "$public_ip" ]]; then
        public_ip="$(prompt_input "请输入 VPS 公网 IP 或域名（用于生成客户端连接命令）" "${detected_v4}")"
    fi
    [[ -n "$public_ip" ]] || die "公网 IP/域名不能为空"

    if [[ -z "$tcp_port" ]]; then
        tcp_port="$(prompt_input "Phantun 对外伪装 TCP 端口（建议 4567 或 443，需在云防火墙放行 TCP）" "4567")"
    fi
    validate_port "$tcp_port" || die "无效 TCP 端口: ${tcp_port}"
    if check_port_in_use tcp "$tcp_port"; then
        log_warn "端口 TCP ${tcp_port} 当前已被占用！Phantun 使用 DNAT 劫持流量，继续可能导致冲突。"
        prompt_yes_no "是否仍坚持使用 TCP ${tcp_port}？" "n" || die "请重新选择未占用的 TCP 端口"
    fi

    if [[ -z "$wg_port" ]]; then
        wg_port="$(prompt_input "WireGuard 内部监听 UDP 端口" "51820")"
    fi
    validate_port "$wg_port" || die "无效 UDP 端口: ${wg_port}"

    if [[ -z "$mtu" ]]; then
        mtu="$(prompt_input "WireGuard MTU（推荐 1280 兼容所有网络与 Surge，纯 IPv4 光纤最高可设 1420）" "1280")"
    fi
    validate_mtu "$mtu" || die "MTU 必须在 1280 到 1428 之间（Phantun 不支持 IP 分片）"

    if [[ -z "$enable_ipv6" ]]; then
        if [[ -n "$wan_if6" && -n "$detected_v6" ]]; then
            if prompt_yes_no "检测到本机拥有 IPv6 (${detected_v6})，是否启用 IPv6 隧道支持？" "n"; then
                enable_ipv6="1"
            else
                enable_ipv6="0"
            fi
        else
            enable_ipv6="0"
        fi
    fi

    if [[ -z "$peer_name" ]]; then
        peer_name="$(prompt_input "首个客户端名称" "surge")"
    fi
    validate_peer_name "$peer_name" || die "客户端名称不合法: ${peer_name}"

    if [[ -z "$endpoint_hint" ]]; then
        endpoint_hint="$(prompt_input "Surge 配置中预填的 Phantun Client 入口地址（可先回车留占位符，稍后修改）" "<PHANTUN_CLIENT_IP>:51820")"
    fi

    mkdir -p "$CONF_DIR" "$CLIENTS_DIR" "$LIB_DIR" "$WG_CONF_DIR"
    chmod 0700 "$CONF_DIR" "$CLIENTS_DIR" "$WG_CONF_DIR"

    install_phantun_binaries 0
    install_self_cli
    configure_sysctl "$enable_ipv6"

    # Generate WireGuard server keys
    umask 077
    local srv_priv srv_pub
    srv_priv="$(wg genkey)"
    srv_pub="$(printf '%s' "$srv_priv" | wg pubkey)"

    local wg_if="wg0"
    local wg_subnet_v4="10.66.66"
    local wg_subnet_v6="fd42:42:42"
    local phantun_tun="phantun-s"
    local tun_local="192.168.201.1"
    local tun_peer="192.168.201.2"
    local tun_local6="fcc9::1"
    local tun_peer6="fcc9::2"

    # Persist server environment
    cat > "$SERVER_ENV" <<EOF
ROLE="server"
SERVER_MODE="phantun"
WAN_IF="${wan_if}"
WAN_IF6="${wan_if6}"
PUBLIC_IP="${public_ip}"
PUBLIC_IPV6="${detected_v6}"
WG_IF="${wg_if}"
WG_PORT="${wg_port}"
WG_MTU="${mtu}"
WG_DNS="1.1.1.1, 8.8.8.8"
WG_KEEPALIVE="25"
USE_PSK="1"
WG_SUBNET_V4="${wg_subnet_v4}"
WG_SUBNET_V6="${wg_subnet_v6}"
SERVER_PUBLIC_KEY="${srv_pub}"
PHANTUN_TCP_PORT="${tcp_port}"
PHANTUN_TUN="${phantun_tun}"
PHANTUN_TUN_LOCAL="${tun_local}"
PHANTUN_TUN_PEER="${tun_peer}"
PHANTUN_TUN_LOCAL6="${tun_local6}"
PHANTUN_TUN_PEER6="${tun_peer6}"
ENABLE_IPV6="${enable_ipv6}"
SURGE_ENDPOINT_HINT="${endpoint_hint}"
EOF
    chmod 0600 "$SERVER_ENV"

    write_server_firewall_scripts

    # Write /etc/wireguard/wg0.conf
    local wg_addr="${wg_subnet_v4}.1/24"
    [[ "$enable_ipv6" -eq 1 ]] && wg_addr="${wg_addr}, ${wg_subnet_v6}::1/64"

    cat > "${WG_CONF_DIR}/${wg_if}.conf" <<EOF
[Interface]
Address = ${wg_addr}
ListenPort = ${wg_port}
PrivateKey = ${srv_priv}
MTU = ${mtu}
PostUp = ${LIB_DIR}/firewall-wg.sh up
PostDown = ${LIB_DIR}/firewall-wg.sh down
EOF
    chmod 0600 "${WG_CONF_DIR}/${wg_if}.conf"

    # Build Phantun Server ExecStart args
    local phantun_args="--local ${tcp_port} --remote 127.0.0.1:${wg_port} --tun ${phantun_tun} --tun-local ${tun_local} --tun-peer ${tun_peer}"
    if [[ "$enable_ipv6" -eq 1 ]]; then
        phantun_args="${phantun_args} --tun-local6 ${tun_local6} --tun-peer6 ${tun_peer6}"
    else
        phantun_args="${phantun_args} --ipv4-only"
    fi

    # Write systemd unit for Phantun Server
    cat > /etc/systemd/system/phantun-server.service <<EOF
[Unit]
Description=Phantun Server (WireGuard UDP-to-TCP Obfuscator)
After=network-online.target wg-quick@${wg_if}.service
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=RUST_LOG=info
ExecStartPre=${LIB_DIR}/firewall-server.sh up
ExecStart=/usr/local/bin/phantun_server ${phantun_args}
ExecStopPost=-${LIB_DIR}/firewall-server.sh down
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

    # Handle UFW route rule if UFW is active
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        log_info "检测到 UFW 处于开启状态，添加路由转发放行规则..."
        ufw route allow proto tcp to "${tun_peer}" port "${tcp_port}" >/dev/null 2>&1 || true
    fi

    # Start & enable services
    systemctl daemon-reload
    systemctl enable --now "wg-quick@${wg_if}.service"
    systemctl enable --now phantun-server.service

    # Verify both services are active
    sleep 1
    systemctl is-active --quiet "wg-quick@${wg_if}.service" || die "wg-quick@${wg_if} 启动失败，请检查: journalctl -u wg-quick@${wg_if} -e"
    systemctl is-active --quiet phantun-server.service || die "phantun-server 启动失败，请检查: journalctl -u phantun-server -e"

    # Clean old client records on fresh deploy & create initial peer
    rm -rf "${CLIENTS_DIR:?}"/* 2>/dev/null || true
    cmd_add_peer "$peer_name"

    local raw_base="https://raw.githubusercontent.com/${REPO_SLUG}/main"
    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "${BOLD}${GREEN}  服务端部署成功！${NC}"
    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "${YELLOW}【第 1 步】请在你的 VPS 云商安全组/防火墙放行：${NC}"
    echo -e "  入站协议: ${BOLD}TCP${NC}  端口: ${BOLD}${tcp_port}${NC}  （无需对外开放 UDP ${wg_port}）"
    echo ""
    echo -e "${YELLOW}【第 2 步】在入口侧（国内中转机 / 软路由 / Mac Docker）部署 Phantun Client：${NC}"
    echo -e "  ${CYAN}方式 A（国内中转 Linux VPS / 局域网 Linux）：${NC}"
    echo "    bash <(curl -fsSL ${raw_base}/install.sh) client --remote ${public_ip}:${tcp_port} --local 0.0.0.0:51820"
    echo ""
    echo -e "  ${CYAN}方式 B（OpenWrt 软路由）：${NC}"
    echo "    curl -fsSL ${raw_base}/openwrt/setup-openwrt.sh | sh -s -- --remote ${public_ip}:${tcp_port} --local 0.0.0.0:51820"
    echo ""
    echo -e "  ${CYAN}方式 C（Mac OrbStack / NAS Docker）：${NC}"
    echo "    设置 .env 中 PHANTUN_REMOTE=${public_ip}:${tcp_port} 后执行 docker compose up -d"
    echo ""
    echo -e "${YELLOW}【第 3 步】在 Surge 中粘贴上方配置，并将 endpoint 改为入口侧地址（如 192.168.1.2:51820 或 中转机IP:51820）。${NC}"
    echo -e "${YELLOW}日常管理：${NC}随时输入 ${BOLD}wg-tcp${NC} 即可增删客户端、查看 Surge 配置或检查状态。"
}

# ------------------------------------------------------------------------------
# Mode 2: Deploy Client / Relay (Domestic Relay VPS / Home Linux)
# ------------------------------------------------------------------------------
cmd_deploy_client() {
    require_root
    require_linux_systemd
    check_tun_device

    local remote_addr="" local_bind="" ipv4_only=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remote|-r)  remote_addr="$2"; shift 2 ;;
            --local|-l)   local_bind="$2"; shift 2 ;;
            --ipv4-only|-4) ipv4_only="1"; shift ;;
            --dual-stack) ipv4_only="0"; shift ;;
            --yes|-y)     ASSUME_YES=1; shift ;;
            *)            die "未知参数: $1" ;;
        esac
    done

    echo -e "${BOLD}${CYAN}============================================================${NC}"
    echo -e "${BOLD}${CYAN}  部署模式：入口端 / 中转机 (Phantun Client)${NC}"
    echo -e "${BOLD}${CYAN}============================================================${NC}"

    if [[ -f "$CLIENT_ENV" ]]; then
        if ! prompt_yes_no "检测到本机已部署过 Phantun Client，是否覆盖配置？" "y"; then
            log_info "已取消。"
            return 0
        fi
        systemctl stop phantun-client 2>/dev/null || true
    fi

    install_dependencies "client"

    local wan_if wan_if6
    wan_if="$(detect_wan_if_v4)"
    [[ -n "$wan_if" ]] || die "未能检测到默认 IPv4 出口网卡"
    wan_if6="$(detect_wan_if_v6 || true)"

    if [[ -z "$remote_addr" ]]; then
        remote_addr="$(prompt_input "请输入海外 VPS 的 Phantun Server 地址与 TCP 端口（格式 IP:PORT 或 域名:PORT）")"
    fi
    [[ -n "$remote_addr" && "$remote_addr" == *:* ]] || die "远端地址格式不正确，应为 IP:PORT 或 域名:PORT（IPv6 用 [IPv6]:PORT）"

    if [[ -z "$local_bind" ]]; then
        local_bind="$(prompt_input "本地监听的 UDP 地址与端口（0.0.0.0:51820 供 Surge/局域网/公网连接；127.0.0.1:51820 仅本机）" "0.0.0.0:51820")"
    fi
    [[ "$local_bind" == *:* ]] || die "本地监听地址格式不正确，应为 IP:PORT"

    local local_port="${local_bind##*:}"
    local local_ip="${local_bind%:*}"
    validate_port "$local_port" || die "无效本地 UDP 端口: ${local_port}"

    if [[ -z "$ipv4_only" ]]; then
        if [[ "$remote_addr" == \[*\]* ]]; then
            ipv4_only="0"
        else
            ipv4_only="1"
        fi
    fi

    mkdir -p "$CONF_DIR" "$LIB_DIR"
    chmod 0700 "$CONF_DIR"

    install_phantun_binaries 0
    install_self_cli
    configure_sysctl "$(( ipv4_only == 0 ? 1 : 0 ))"

    local phantun_tun="phantun-c"
    local tun_local="192.168.200.1"
    local tun_peer="192.168.200.2"
    local tun_local6="fcc8::1"
    local tun_peer6="fcc8::2"

    cat > "$CLIENT_ENV" <<EOF
ROLE="client"
WAN_IF="${wan_if}"
WAN_IF6="${wan_if6}"
REMOTE_ADDR="${remote_addr}"
LOCAL_BIND="${local_bind}"
LOCAL_BIND_IP="${local_ip}"
LOCAL_UDP_PORT="${local_port}"
PHANTUN_TUN="${phantun_tun}"
PHANTUN_TUN_LOCAL="${tun_local}"
PHANTUN_TUN_PEER="${tun_peer}"
PHANTUN_TUN_LOCAL6="${tun_local6}"
PHANTUN_TUN_PEER6="${tun_peer6}"
CLIENT_IPV4_ONLY="${ipv4_only}"
EOF
    chmod 0600 "$CLIENT_ENV"

    write_client_firewall_script

    local phantun_args="--local ${local_bind} --remote ${remote_addr} --tun ${phantun_tun} --tun-local ${tun_local} --tun-peer ${tun_peer}"
    if [[ "$ipv4_only" -eq 1 ]]; then
        phantun_args="${phantun_args} --ipv4-only"
    else
        phantun_args="${phantun_args} --tun-local6 ${tun_local6} --tun-peer6 ${tun_peer6}"
    fi

    cat > /etc/systemd/system/phantun-client.service <<EOF
[Unit]
Description=Phantun Client (WireGuard UDP-to-TCP Obfuscator)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=RUST_LOG=info
ExecStartPre=${LIB_DIR}/firewall-client.sh up
ExecStart=/usr/local/bin/phantun_client ${phantun_args}
ExecStopPost=-${LIB_DIR}/firewall-client.sh down
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        if [[ "$local_ip" != "127.0.0.1" && "$local_ip" != "::1" ]]; then
            ufw allow "${local_port}/udp" >/dev/null 2>&1 || true
        fi
    fi

    systemctl daemon-reload
    systemctl enable --now phantun-client.service
    sleep 1
    systemctl is-active --quiet phantun-client.service || die "phantun-client 启动失败，请检查: journalctl -u phantun-client -e"

    local pub_ip lan_ip display_ip
    pub_ip="$(detect_public_ipv4 || true)"
    lan_ip="$(detect_lan_ip || true)"
    display_ip="${lan_ip:-${pub_ip:-<本机IP>}}"

    echo ""
    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "${BOLD}${GREEN}  Phantun Client 入口端部署成功！${NC}"
    echo -e "${BOLD}${GREEN}============================================================${NC}"
    echo -e "  本地 UDP 入口:  ${BOLD}${local_bind}${NC}"
    echo -e "  伪装 TCP 转发:  ${BOLD}${remote_addr}${NC}"
    echo ""
    echo -e "${YELLOW}请在 Surge 的 [WireGuard] 配置中将 endpoint 设置为：${NC}"
    if [[ -n "$pub_ip" && "$pub_ip" != "$lan_ip" ]]; then
        echo -e "  若本机是国内公网中转机:  ${BOLD}endpoint = ${pub_ip}:${local_port}${NC}（记得在云防火墙放行 UDP ${local_port}）"
    fi
    echo -e "  若本机是局域网 Linux:    ${BOLD}endpoint = ${display_ip}:${local_port}${NC}"
    echo ""
}

# ------------------------------------------------------------------------------
# Status, Update, Uninstall
# ------------------------------------------------------------------------------
cmd_status() {
    require_root
    echo -e "${BOLD}${CYAN}=== WireGuard-TCP 运行状态 ===${NC}"
    if [[ -f "${CONF_DIR}/phantun.version" ]]; then
        echo -e "Phantun 版本: $(cat "${CONF_DIR}/phantun.version")"
    fi

    if [[ -f "$SERVER_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$SERVER_ENV"
        local mode="${SERVER_MODE:-phantun}"
        echo ""
        if [[ "$mode" == "direct" ]]; then
            echo -e "${BOLD}[普通 WireGuard 直连模式]${NC} 对外 UDP: $(format_host_port "${PUBLIC_IP}" "${WG_PORT}") | MTU: ${WG_MTU} | DNS: ${WG_DNS:-1.1.1.1, 8.8.8.8}"
            printf "  wg-quick@%s:    %s\n" "$WG_IF" "$(systemctl is-active "wg-quick@${WG_IF}" 2>/dev/null || echo inactive)"
            echo ""
            echo -e "${BOLD}--- WireGuard 状态 ---${NC}"
            wg show "$WG_IF" 2>/dev/null || echo "  (未运行)"
        else
            echo -e "${BOLD}[WireGuard + Phantun 服务端模式]${NC} TCP 伪装端口: ${PHANTUN_TCP_PORT} -> WireGuard UDP: ${WG_PORT} (MTU: ${WG_MTU})"
            printf "  wg-quick@%s:    %s\n" "$WG_IF" "$(systemctl is-active "wg-quick@${WG_IF}" 2>/dev/null || echo inactive)"
            printf "  phantun-server: %s\n" "$(systemctl is-active phantun-server 2>/dev/null || echo inactive)"
            echo ""
            echo -e "${BOLD}--- WireGuard 状态 ---${NC}"
            wg show "$WG_IF" 2>/dev/null || echo "  (未运行)"
            echo ""
            echo -e "${BOLD}--- Phantun Server 最近日志 ---${NC}"
            journalctl -u phantun-server -n 10 --no-pager 2>/dev/null || true
        fi
    fi

    if [[ -f "$CLIENT_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$CLIENT_ENV"
        echo ""
        echo -e "${BOLD}[Phantun 入口端模式]${NC} 本地 UDP: ${LOCAL_BIND} -> 远端 TCP: ${REMOTE_ADDR}"
        printf "  phantun-client: %s\n" "$(systemctl is-active phantun-client 2>/dev/null || echo inactive)"
        echo ""
        echo -e "${BOLD}--- Phantun Client 最近日志 ---${NC}"
        journalctl -u phantun-client -n 10 --no-pager 2>/dev/null || true
    fi

    if [[ ! -f "$SERVER_ENV" && ! -f "$CLIENT_ENV" ]]; then
        log_warn "本机尚未部署服务端或入口端。"
    fi
}

cmd_update() {
    require_root
    if [[ ! -x /usr/local/bin/phantun_server && ! -x /usr/local/bin/phantun_client ]]; then
        log_warn "本机当前仅运行普通 WireGuard 或尚未安装 Phantun，无需更新 Phantun。"
        return 0
    fi
    local srv_was_active=0 cli_was_active=0
    systemctl is-active --quiet phantun-server 2>/dev/null && srv_was_active=1
    systemctl is-active --quiet phantun-client 2>/dev/null && cli_was_active=1

    [[ "$srv_was_active" -eq 1 ]] && systemctl stop phantun-server
    [[ "$cli_was_active" -eq 1 ]] && systemctl stop phantun-client

    mkdir -p "$CONF_DIR"
    install_phantun_binaries 1

    [[ "$srv_was_active" -eq 1 ]] && systemctl start phantun-server
    [[ "$cli_was_active" -eq 1 ]] && systemctl start phantun-client
    log_ok "Phantun 已更新并恢复运行"
}

cmd_uninstall() {
    require_root
    if ! prompt_yes_no "确认彻底卸载 WireGuard-TCP 及相关服务、防火墙规则和配置？" "n"; then
        log_info "已取消卸载。"
        return 0
    fi

    log_info "停止并禁用服务..."
    if [[ -f "$SERVER_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$SERVER_ENV"
        systemctl disable --now phantun-server.service 2>/dev/null || true
        [[ -x "${LIB_DIR}/firewall-server.sh" ]] && "${LIB_DIR}/firewall-server.sh" down 2>/dev/null || true
        systemctl disable --now "wg-quick@${WG_IF:-wg0}.service" 2>/dev/null || true
        [[ -x "${LIB_DIR}/firewall-wg.sh" ]] && "${LIB_DIR}/firewall-wg.sh" down 2>/dev/null || true
        rm -f "${WG_CONF_DIR}/${WG_IF:-wg0}.conf"
    fi

    if [[ -f "$CLIENT_ENV" ]]; then
        systemctl disable --now phantun-client.service 2>/dev/null || true
        [[ -x "${LIB_DIR}/firewall-client.sh" ]] && "${LIB_DIR}/firewall-client.sh" down 2>/dev/null || true
    fi

    rm -f /etc/systemd/system/phantun-server.service /etc/systemd/system/phantun-client.service
    systemctl daemon-reload 2>/dev/null || true

    rm -rf "$CONF_DIR" "$LIB_DIR"
    rm -f /usr/local/bin/phantun_server /usr/local/bin/phantun_client "$SYSCTL_FILE" "$INSTALL_BIN"

    log_ok "卸载完成！所有服务、规则与配置文件已清理。"
}

# ------------------------------------------------------------------------------
# Interactive Menu & CLI Dispatcher
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
WireGuard-TCP (普通 WireGuard 直连 + Phantun 伪装 TCP) 一键部署与管理工具 v${SCRIPT_VERSION}

用法:
  wg-tcp                              打开交互式菜单
  wg-tcp wg [选项]                    部署普通 WireGuard 直连节点 (支持一键 -y 或逐步交互)
  wg-tcp server [选项]                部署海外 VPS 服务端 (WireGuard + Phantun Server)
  wg-tcp client [选项]                部署入口端/中转机 (Phantun Client)
  wg-tcp add-peer [名称]              新增客户端并输出 Surge/WireGuard 配置
  wg-tcp remove-peer [名称]           删除客户端
  wg-tcp list-peers                   查看所有客户端与在线状态
  wg-tcp show-surge [名称] [endpoint] 查看/重生成 Surge 配置
  wg-tcp status                       查看服务状态与最近日志
  wg-tcp update                       更新 Phantun 到最新版
  wg-tcp uninstall                    彻底卸载

wg / wireguard 选项 (普通 WireGuard 直连 Surge):
  -p, --port <PORT>      WireGuard 监听 UDP 端口 (默认 51820，填 random 随机端口)
  --subnet <A.B.C>       内网隧道网段 (默认 10.66.66 表示 10.66.66.0/24)
  --mtu <MTU>            WireGuard MTU, 1280-1440 (默认 1420)
  --dns <DNS>            客户端 DNS (默认 "1.1.1.1, 8.8.8.8")
  --ipv6 / --no-ipv6     启用或禁用 IPv6 隧道
  --psk / --no-psk       启用或禁用 PresharedKey (默认启用)
  --keepalive <SEC>      心跳保活秒数 (默认 25，填 0 关闭)
  --peer <NAME>          初始客户端名称 (默认 surge)
  --public-ip <IP/HOST>  VPS 公网 IP 或域名
  -y, --yes, --quick     一键极速模式（全部自动使用默认推荐配置）

server 选项 (WireGuard + Phantun Fake-TCP 服务端):
  --tcp-port <PORT>      Phantun 对外 TCP 端口 (默认 4567)
  --wg-port <PORT>       WireGuard 内部 UDP 端口 (默认 51820)
  --mtu <MTU>            WireGuard MTU, 1280-1428 (默认 1280)
  --ipv6 / --no-ipv6     启用或禁用 IPv6 隧道
  --peer <NAME>          初始客户端名称 (默认 surge)
  --endpoint <HOST:PORT> Surge 配置中预填的 Phantun Client 入口地址
  --public-ip <IP/HOST>  VPS 公网 IP 或域名
  -y, --yes              非交互模式（全部使用默认值）

client 选项 (Phantun Fake-TCP 入口端):
  -r, --remote <HOST:PORT>  海外 VPS Phantun Server 地址与 TCP 端口 (必填)
  -l, --local <IP:PORT>     本地监听 UDP 地址与端口 (默认 0.0.0.0:51820)
  -4, --ipv4-only           仅使用 IPv4 连接服务端 (默认)
  --dual-stack              启用 IPv6 远端支持
  -y, --yes                 非交互模式
EOF
}

interactive_menu() {
    require_root
    while true; do
        echo ""
        echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════════════════╗${NC}"
        echo -e "${BOLD}${CYAN}║   WireGuard-TCP (直连 WG / Phantun TCP) 管理工具 v${SCRIPT_VERSION}  ║${NC}"
        echo -e "${BOLD}${CYAN}╚══════════════════════════════════════════════════════════╝${NC}"

        local srv_status="${YELLOW}未部署${NC}"
        local cli_status="${YELLOW}未部署${NC}"
        if [[ -f "$SERVER_ENV" ]]; then
            local cur_mode="" cur_if="wg0"
            cur_mode="$(grep -E '^SERVER_MODE=' "$SERVER_ENV" 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "phantun")"
            cur_if="$(grep -E '^WG_IF=' "$SERVER_ENV" 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "wg0")"
            if [[ "$cur_mode" == "direct" ]]; then
                if systemctl is-active --quiet "wg-quick@${cur_if}" 2>/dev/null; then
                    srv_status="${GREEN}直连 WireGuard 运行中${NC}"
                else
                    srv_status="${RED}直连 WireGuard 已停止${NC}"
                fi
            else
                if systemctl is-active --quiet phantun-server 2>/dev/null && systemctl is-active --quiet "wg-quick@${cur_if}" 2>/dev/null; then
                    srv_status="${GREEN}WG+Phantun 运行中${NC}"
                else
                    srv_status="${RED}WG+Phantun 已停止${NC}"
                fi
            fi
        fi
        if [[ -f "$CLIENT_ENV" ]]; then
            if systemctl is-active --quiet phantun-client 2>/dev/null; then
                cli_status="${GREEN}运行中${NC}"
            else
                cli_status="${RED}已停止${NC}"
            fi
        fi
        echo -e "  服务端: ${srv_status}   |   Phantun 入口端: ${cli_status}"
        echo ""
        echo -e "  ${BOLD}── 普通 WireGuard 直连（VPS 直接连 Surge）──${NC}"
        echo "  1) 一键极速搭建：普通 WireGuard 节点（全程自动默认）"
        echo "  2) 逐步自定义搭建：普通 WireGuard 节点（自选端口/DNS/MTU/IPv6 等）"
        echo ""
        echo -e "  ${BOLD}── WireGuard + Phantun（UDP 伪装 TCP，突破 UDP 限速/封锁）──${NC}"
        echo "  3) 部署海外 VPS 服务端 (WireGuard + Phantun Server)"
        echo "  4) 部署入口端 / 中转机 (Phantun Client)"
        echo ""
        echo -e "  ${BOLD}── 客户端与日常管理 ──${NC}"
        echo "  5) 查看 Surge 配置 (及 WireGuard 配置 / 二维码)"
        echo "  6) 新增客户端 (Peer)"
        echo "  7) 删除客户端 (Peer)"
        echo "  8) 查看客户端列表与实时连接"
        echo "  9) 查看运行状态与日志"
        echo "  10) 更新 Phantun 到最新版"
        echo "  11) 彻底卸载"
        echo "  0) 退出"
        echo ""

        local choice
        choice="$(prompt_input "请选择操作 [0-11]" "1")"
        echo ""
        case "$choice" in
            1)
                if [[ -f "$SERVER_ENV" ]]; then
                    if ! prompt_yes_no "检测到本机已部署过服务端，继续将覆盖现有配置，确认覆盖？" "n"; then
                        log_info "已取消。"
                        continue
                    fi
                fi
                cmd_deploy_wg --yes
                ;;
            2) cmd_deploy_wg ;;
            3) cmd_deploy_server ;;
            4) cmd_deploy_client ;;
            5)
                local p_name ep
                p_name="$(prompt_input "请输入客户端名称（回车默认第一个）" "")"
                ep="$(prompt_input "如需临时替换 endpoint 请填写（回车保持原样）" "")"
                cmd_show_surge "$p_name" "$ep"
                ;;
            6) cmd_add_peer ;;
            7) cmd_remove_peer ;;
            8) cmd_list_peers ;;
            9) cmd_status ;;
            10) cmd_update ;;
            11) cmd_uninstall; exit 0 ;;
            0) exit 0 ;;
            *) log_warn "无效选项: ${choice}" ;;
        esac
    done
}

main() {
    local cmd="${1:-}"
    if [[ -z "$cmd" ]]; then
        interactive_menu
        return
    fi
    shift

    case "$cmd" in
        wg|wireguard|direct) cmd_deploy_wg "$@" ;;
        server)              cmd_deploy_server "$@" ;;
        client)              cmd_deploy_client "$@" ;;
        add-peer)            cmd_add_peer "$@" ;;
        remove-peer)         cmd_remove_peer "$@" ;;
        list-peers)          cmd_list_peers "$@" ;;
        show-surge)          cmd_show_surge "$@" ;;
        status)              cmd_status "$@" ;;
        update)              cmd_update "$@" ;;
        uninstall)           cmd_uninstall "$@" ;;
        -h|--help|help)      show_help ;;
        *)                   die "未知命令: ${cmd}（运行 wg-tcp --help 查看帮助）" ;;
    esac
}

main "$@"
