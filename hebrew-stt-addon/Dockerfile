# Built by Home Assistant on install (no ready image). The base is Debian, like the Hebrew TTS add-on.
FROM ghcr.io/home-assistant/base-debian:trixie-2026.11.1

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# BUILD_ARCH: given by Home Assistant (amd64 or aarch64). TINYASR_CLI_VERSION: the release of
# start-life/tinyasr-cli whose Linux build runs the recognizer (GPL-3.0-or-later; the source of that exact
# version is linked from SOURCE.txt next to it). The models are downloaded on first use, not here.
ARG BUILD_ARCH
ARG TINYASR_CLI_VERSION=1.3.1
ARG WYOMING_VERSION=1.12.0

RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-venv \
    && python3 -m venv /opt/stt/.venv \
    && /opt/stt/.venv/bin/pip install --no-cache-dir "wyoming==${WYOMING_VERSION}" \
    && rm -rf /var/lib/apt/lists/*

RUN \
    case "${BUILD_ARCH}" in \
        amd64) arch=x64 ;; \
        aarch64) arch=arm64 ;; \
        *) echo "No tinyasr-cli build for ${BUILD_ARCH}" >&2; exit 1 ;; \
    esac \
    && mkdir -p /opt/stt/tinyasr-cli.d \
    && curl -fsSL "https://github.com/start-life/tinyasr-cli/releases/download/v${TINYASR_CLI_VERSION}/tinyasr-cli-linux-${arch}.tar.gz" \
        | tar -xz -C /opt/stt/tinyasr-cli.d \
    && ln -s /opt/stt/tinyasr-cli.d/tinyasr-cli /opt/stt/tinyasr-cli \
    && echo '{"op":"hello"}' | /opt/stt/tinyasr-cli serve | grep -q '"ev":"hello"'

COPY rootfs /
RUN chmod 755 /etc/s6-overlay/s6-rc.d/*/run /etc/s6-overlay/s6-rc.d/hebrew-stt/finish

# A Wyoming Describe round trip, not just an open port. The first start downloads one model (~42 MB).
HEALTHCHECK --start-period=10m --interval=30s --timeout=20s --retries=3 \
    CMD /opt/stt/.venv/bin/python /usr/local/bin/health_check.py || exit 1

LABEL \
    org.opencontainers.image.title="Home Assistant add-on: Hebrew STT" \
    org.opencontainers.image.source="https://github.com/start-life/Home-Assistant" \
    org.opencontainers.image.licenses="MIT AND GPL-3.0-or-later"
