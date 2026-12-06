# syntax=docker/dockerfile:1

ARG GO_IMAGE=golang:1.27-bookworm
ARG DEBIAN_IMAGE=debian:bookworm-slim
ARG UBUNTU_IMAGE=ubuntu:24.04

FROM ${GO_IMAGE} AS amneziawg-go-build
ARG AWG_GO_VERSION=v3.1.20261116
WORKDIR /src
RUN git clone --depth 1 --branch "${AWG_GO_VERSION}" \
      https://github.com/amnezia-vpn/amneziawg-go.git . \
    && mkdir -p /out \
    && go build -trimpath -ldflags="-s -w" -o /out/amneziawg-go .

FROM ${DEBIAN_IMAGE} AS amneziawg-tools-build
ARG AWG_TOOLS_VERSION=v3.1.20260812
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gcc libc6-dev make \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN curl --retry 3 --retry-delay 2 -fsSL \
      "https://codeload.github.com/amnezia-vpn/amneziawg-tools/tar.gz/refs/tags/${AWG_TOOLS_VERSION}" \
      -o /tmp/amneziawg-tools.tar.gz \
    && tar -xzf /tmp/amneziawg-tools.tar.gz --strip-components=1 \
    && make -C src -j"$(nproc)" \
    && mkdir -p /out \
    && cp src/wg /out/awg

FROM ${GO_IMAGE} AS naive-caddy-build
ARG CADDY_VERSION=v2.11.7
ARG XCADDY_VERSION=v0.4.7
ARG NAIVE_FORWARDPROXY_VERSION=v2.11.7-naive2
WORKDIR /src
RUN git clone --depth 1 --branch "${NAIVE_FORWARDPROXY_VERSION}" \
      https://github.com/klzgrad/forwardproxy.git forwardproxy \
    && git clone --depth 1 --branch "${CADDY_VERSION}" \
      https://github.com/caddyserver/caddy.git caddy \
    && git -C caddy apply \
      /src/forwardproxy/caddy-sing-quic-bbrv1.patch \
      /src/forwardproxy/caddy-read-idle-timeout.patch \
    && go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}" \
    && mkdir -p /out \
    && xcaddy build "${CADDY_VERSION}" \
      --replace github.com/caddyserver/caddy/v2=/src/caddy \
      --with github.com/caddyserver/forwardproxy=/src/forwardproxy \
      --output /out/caddy

FROM ${DEBIAN_IMAGE} AS hysteria-download
ARG HYSTERIA_VERSION=v2.14.0
ARG TARGETARCH
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) asset='hysteria-linux-amd64'; expected='fc25edff9948708cb00a4ff01f3bccde677660aca050133bb1ad46c6860362d2' ;; \
      arm64) asset='hysteria-linux-arm64'; expected='e7c52241299fe85aba11e9d36e85d8d88ddbb5799ac0e33d272219d20e313bab' ;; \
      *) echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    mkdir -p /out; \
    curl --retry 3 --retry-delay 2 -fsSL \
      "https://github.com/HyNetworks/hysteria/releases/download/app/${HYSTERIA_VERSION}/${asset}" \
      -o /out/hysteria; \
    echo "${expected}  /out/hysteria" | sha256sum -c -; \
    chmod 0755 /out/hysteria

FROM ${UBUNTU_IMAGE}
LABEL org.opencontainers.image.title="my-vpn-config" \
      org.opencontainers.image.description="AmneziaWG, Hysteria 2 and NaiveProxy in one container" \
      org.opencontainers.image.source="https://github.com/dmitriy-dorofeev/my-vpn-config"

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
      bash ca-certificates curl iproute2 iptables openssl procps qrencode supervisor \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /data /clients /var/run/amneziawg /usr/share/my-vpn-config/html

COPY --from=amneziawg-go-build /out/amneziawg-go /usr/local/bin/amneziawg-go
COPY --from=amneziawg-tools-build /out/awg /usr/local/bin/awg
COPY --from=naive-caddy-build /out/caddy /usr/local/bin/caddy
COPY --from=hysteria-download /out/hysteria /usr/local/bin/hysteria
COPY container/ /usr/local/lib/my-vpn-config/
COPY container/templates/index.html /usr/share/my-vpn-config/html/index.html

RUN chmod 0755 /usr/local/bin/amneziawg-go /usr/local/bin/awg \
      /usr/local/bin/caddy /usr/local/bin/hysteria \
    && install -m 0755 /usr/local/lib/my-vpn-config/entrypoint.sh /usr/local/bin/entrypoint.sh \
    && install -m 0755 /usr/local/lib/my-vpn-config/generate-configs.sh /usr/local/bin/generate-configs.sh \
    && install -m 0755 /usr/local/lib/my-vpn-config/run-awg.sh /usr/local/bin/run-awg.sh \
    && install -m 0755 /usr/local/lib/my-vpn-config/healthcheck.sh /usr/local/bin/healthcheck.sh \
    && install -m 0644 /usr/local/lib/my-vpn-config/supervisord.conf /etc/supervisor/supervisord.conf

STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-n", "-c", "/etc/supervisor/supervisord.conf"]
HEALTHCHECK --interval=20s --timeout=8s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/healthcheck.sh"]
