#!/bin/sh
set -eu

if [ -z "${PHANTUN_REMOTE:-}" ]; then
    echo "[ERROR] 请设置环境变量 PHANTUN_REMOTE（格式: <VPS_IP>:<TCP_PORT>）" >&2
    exit 1
fi

if [ ! -c /dev/net/tun ]; then
    echo "[ERROR] 容器内未挂载 /dev/net/tun，请在 docker-compose.yml 中挂载 /dev/net/tun 并赋予 NET_ADMIN 权限" >&2
    exit 1
fi

WAN_IF="$(ip -4 route show default | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
if [ -z "$WAN_IF" ]; then
    echo "[ERROR] 未检测到容器默认出口网卡" >&2
    exit 1
fi

# Enable IP forwarding inside container
sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

# Setup NAT MASQUERADE and FORWARD rules for Phantun Client TUN
iptables -t nat -C POSTROUTING -s "${PHANTUN_TUN_PEER}" -o "${WAN_IF}" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s "${PHANTUN_TUN_PEER}" -o "${WAN_IF}" -j MASQUERADE
iptables -C FORWARD -i "${PHANTUN_TUN}" -o "${WAN_IF}" -s "${PHANTUN_TUN_PEER}" -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i "${PHANTUN_TUN}" -o "${WAN_IF}" -s "${PHANTUN_TUN_PEER}" -j ACCEPT
iptables -C FORWARD -i "${WAN_IF}" -o "${PHANTUN_TUN}" -d "${PHANTUN_TUN_PEER}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
    iptables -I FORWARD 1 -i "${WAN_IF}" -o "${PHANTUN_TUN}" -d "${PHANTUN_TUN_PEER}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

ARGS="--local ${PHANTUN_LOCAL} --remote ${PHANTUN_REMOTE} --tun ${PHANTUN_TUN} --tun-local ${PHANTUN_TUN_LOCAL} --tun-peer ${PHANTUN_TUN_PEER}"
if [ "${PHANTUN_IPV4_ONLY:-1}" = "1" ]; then
    ARGS="${ARGS} --ipv4-only"
else
    sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    WAN_IF6="$(ip -6 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
    if [ -n "$WAN_IF6" ]; then
        ip6tables -t nat -C POSTROUTING -s fcc8::2 -o "${WAN_IF6}" -j MASQUERADE 2>/dev/null || \
            ip6tables -t nat -A POSTROUTING -s fcc8::2 -o "${WAN_IF6}" -j MASQUERADE
    fi
fi

echo "[INFO] Starting phantun_client: ${PHANTUN_LOCAL} (UDP) -> ${PHANTUN_REMOTE} (Fake-TCP) via ${WAN_IF}"
# shellcheck disable=SC2086
exec /usr/local/bin/phantun_client ${ARGS}
