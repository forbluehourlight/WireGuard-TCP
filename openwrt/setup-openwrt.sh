#!/bin/sh
# ==============================================================================
# WireGuard-TCP: OpenWrt Phantun Client One-Click Setup Script
# Project: https://github.com/forbluehourlight/WireGuard-TCP
# ==============================================================================
set -eu

PHANTUN_FALLBACK_VERSION="v0.8.1"
REMOTE_ADDR=""
LOCAL_BIND="0.0.0.0:51820"
PHANTUN_TUN="phantun-c"
TUN_LOCAL="192.168.200.1"
TUN_PEER="192.168.200.2"
IPV4_ONLY="1"

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

usage() {
    cat <<EOF
OpenWrt Phantun Client 一键部署脚本

用法:
  sh setup-openwrt.sh --remote <VPS_IP:TCP_PORT> [--local 0.0.0.0:51820]
  sh setup-openwrt.sh --uninstall
EOF
}

uninstall_openwrt() {
    echo "[INFO] 正在卸载 OpenWrt Phantun Client..."
    /etc/init.d/phantun-client stop 2>/dev/null || true
    /etc/init.d/phantun-client disable 2>/dev/null || true
    rm -f /etc/init.d/phantun-client /usr/bin/phantun_client /etc/config/phantun-client.env
    nft delete table inet phantun_client 2>/dev/null || true
    echo "[OK] 卸载完成。"
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --remote|-r)  REMOTE_ADDR="$2"; shift 2 ;;
        --local|-l)   LOCAL_BIND="$2"; shift 2 ;;
        --dual-stack) IPV4_ONLY="0"; shift ;;
        --uninstall)  uninstall_openwrt ;;
        -h|--help)    usage; exit 0 ;;
        *)            die "未知参数: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "请以 root 运行"

if [ -z "$REMOTE_ADDR" ]; then
    printf "请输入海外 VPS 的 Phantun Server 地址与 TCP 端口 (格式 IP:PORT): "
    read -r REMOTE_ADDR
fi
[ -n "$REMOTE_ADDR" ] || die "远端地址不能为空"

echo "[INFO] 检查并安装依赖 (curl, unzip, kmod-tun)..."
opkg update >/dev/null 2>&1 || true
opkg install curl unzip kmod-tun ca-bundle >/dev/null 2>&1 || true

[ -c /dev/net/tun ] || die "缺少 /dev/net/tun，请先安装 kmod-tun"

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64)        ASSET="phantun_x86_64-unknown-linux-musl.zip" ;;
    aarch64|arm64) ASSET="phantun_aarch64-unknown-linux-musl.zip" ;;
    armv7l|armv7*) ASSET="phantun_armv7-unknown-linux-musleabihf.zip" ;;
    armv6l|arm)    ASSET="phantun_arm-unknown-linux-musleabihf.zip" ;;
    mips)          ASSET="phantun_mips-unknown-linux-musl_nightly.zip" ;;
    mipsel)        ASSET="phantun_mipsel-unknown-linux-musl_nightly.zip" ;;
    mips64)        ASSET="phantun_mips64-unknown-linux-muslabi64_nightly.zip" ;;
    *)             die "不支持的 OpenWrt 架构: ${ARCH}" ;;
esac

VERSION="$(curl -fsSL --max-time 8 https://api.github.com/repos/dndx/phantun/releases/latest 2>/dev/null \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
[ -n "$VERSION" ] || VERSION="$PHANTUN_FALLBACK_VERSION"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

URL="https://github.com/dndx/phantun/releases/download/${VERSION}/${ASSET}"
echo "[INFO] 正在下载 Phantun ${VERSION} (${ASSET})..."
curl -fsSL -o "${TMP_DIR}/phantun.zip" "$URL" || die "下载失败: $URL"
unzip -q -o "${TMP_DIR}/phantun.zip" -d "${TMP_DIR}/extract"
CLI_BIN="$(find "${TMP_DIR}/extract" -type f -name phantun_client | head -n 1 || true)"
[ -n "$CLI_BIN" ] || die "压缩包内未找到 phantun_client"
cp "$CLI_BIN" /usr/bin/phantun_client
chmod 0755 /usr/bin/phantun_client

WAN_IF="$(ip -4 route show default | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[ -n "$WAN_IF" ] || die "未检测到默认 WAN 出口网卡"

cat > /etc/config/phantun-client.env <<EOF
WAN_IF="${WAN_IF}"
REMOTE_ADDR="${REMOTE_ADDR}"
LOCAL_BIND="${LOCAL_BIND}"
PHANTUN_TUN="${PHANTUN_TUN}"
TUN_LOCAL="${TUN_LOCAL}"
TUN_PEER="${TUN_PEER}"
IPV4_ONLY="${IPV4_ONLY}"
EOF

cat > /etc/init.d/phantun-client <<'EOF'
#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

apply_fw() {
    . /etc/config/phantun-client.env
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet phantun_client 2>/dev/null || true
        nft -f - <<NFT
table inet phantun_client {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "${WAN_IF}" ip saddr ${TUN_PEER} masquerade
    }
    chain forward {
        type filter hook forward priority filter - 1; policy accept;
        iifname "${PHANTUN_TUN}" oifname "${WAN_IF}" ip saddr ${TUN_PEER} accept
        iifname "${WAN_IF}" oifname "${PHANTUN_TUN}" ip daddr ${TUN_PEER} ct state related,established accept
    }
}
NFT
    elif command -v iptables >/dev/null 2>&1; then
        iptables -t nat -C POSTROUTING -s "${TUN_PEER}" -o "${WAN_IF}" -j MASQUERADE 2>/dev/null || \
            iptables -t nat -A POSTROUTING -s "${TUN_PEER}" -o "${WAN_IF}" -j MASQUERADE
        iptables -C FORWARD -i "${PHANTUN_TUN}" -o "${WAN_IF}" -s "${TUN_PEER}" -j ACCEPT 2>/dev/null || \
            iptables -I FORWARD 1 -i "${PHANTUN_TUN}" -o "${WAN_IF}" -s "${TUN_PEER}" -j ACCEPT
        iptables -C FORWARD -i "${WAN_IF}" -o "${PHANTUN_TUN}" -d "${TUN_PEER}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
            iptables -I FORWARD 1 -i "${WAN_IF}" -o "${PHANTUN_TUN}" -d "${TUN_PEER}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    fi
}

clean_fw() {
    . /etc/config/phantun-client.env 2>/dev/null || return 0
    if command -v nft >/dev/null 2>&1; then
        nft delete table inet phantun_client 2>/dev/null || true
    elif command -v iptables >/dev/null 2>&1; then
        iptables -t nat -D POSTROUTING -s "${TUN_PEER}" -o "${WAN_IF}" -j MASQUERADE 2>/dev/null || true
        iptables -D FORWARD -i "${PHANTUN_TUN}" -o "${WAN_IF}" -s "${TUN_PEER}" -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i "${WAN_IF}" -o "${PHANTUN_TUN}" -d "${TUN_PEER}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    fi
}

start_service() {
    . /etc/config/phantun-client.env
    apply_fw
    procd_open_instance
    procd_set_param command /usr/bin/phantun_client \
        --local "${LOCAL_BIND}" \
        --remote "${REMOTE_ADDR}" \
        --tun "${PHANTUN_TUN}" \
        --tun-local "${TUN_LOCAL}" \
        --tun-peer "${TUN_PEER}"
    if [ "${IPV4_ONLY}" = "1" ]; then
        procd_append_param command --ipv4-only
    fi
    procd_set_param env RUST_LOG=info
    procd_set_param respawn
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}

stop_service() {
    clean_fw
}
EOF

chmod 0755 /etc/init.d/phantun-client
/etc/init.d/phantun-client enable
/etc/init.d/phantun-client restart

LAN_IP="$(uci get network.lan.ipaddr 2>/dev/null || echo "<OpenWrt局域网IP>")"
LOCAL_PORT="${LOCAL_BIND##*:}"
echo ""
echo "[OK] OpenWrt Phantun Client 已启动并设为开机自启！"
echo "     本地 UDP 入口: ${LOCAL_BIND}  ->  伪装 TCP 远端: ${REMOTE_ADDR}"
echo "     请将 Surge 中 WireGuard 的 endpoint 设为: ${LAN_IP}:${LOCAL_PORT}"
