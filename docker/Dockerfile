FROM alpine:3.20

ARG PHANTUN_VERSION=v0.8.1
ARG TARGETARCH

RUN apk add --no-cache ca-certificates curl unzip iptables ip6tables iproute2 \
    && case "${TARGETARCH}" in \
        amd64)  ASSET="phantun_x86_64-unknown-linux-musl.zip" ;; \
        arm64)  ASSET="phantun_aarch64-unknown-linux-musl.zip" ;; \
        arm)    ASSET="phantun_armv7-unknown-linux-musleabihf.zip" ;; \
        386)    ASSET="phantun_i686-unknown-linux-musl.zip" ;; \
        *)      echo "Unsupported TARGETARCH: ${TARGETARCH}" && exit 1 ;; \
       esac \
    && curl -fsSL "https://github.com/dndx/phantun/releases/download/${PHANTUN_VERSION}/${ASSET}" -o /tmp/phantun.zip \
    && unzip -q /tmp/phantun.zip -d /tmp/phantun \
    && install -m 0755 "$(find /tmp/phantun -type f -name phantun_client | head -n 1)" /usr/local/bin/phantun_client \
    && rm -rf /tmp/phantun /tmp/phantun.zip

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENV PHANTUN_LOCAL="0.0.0.0:51820" \
    PHANTUN_REMOTE="" \
    PHANTUN_TUN="phantun-c" \
    PHANTUN_TUN_LOCAL="192.168.200.1" \
    PHANTUN_TUN_PEER="192.168.200.2" \
    PHANTUN_IPV4_ONLY="1" \
    RUST_LOG="info"

EXPOSE 51820/udp

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
