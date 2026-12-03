# Built by Home Assistant on install (no ready image). The base is Debian, not Alpine:
# ONNX Runtime has no wheels for Alpine (musl).
FROM ghcr.io/home-assistant/base-debian:trixie-2026.11.1

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# blue-onnx: the BlueTTS engine. phonikud and kokoro-onnx: the two optional engines (their files are
# downloaded only when they are turned on). SERVER_REF: the git ref of start-life/Home-Assistant the
# server comes from (the same server.py and settings page as the Proxmox container).
ARG BLUE_ONNX_VERSION=3.1.0
ARG PHONIKUD_VERSION=0.4.1
ARG KOKORO_VERSION=0.6.1
ARG SERVER_REF=main

# phonikud and kokoro-onnx declare an older Python as their limit but run on newer ones (tested on 3.14).
# They are installed without their dependencies, which would pull in PyTorch (several GB) or a second
# copy of phonemizer; what they need is in the first line.
RUN \
    apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-venv \
    && python3 -m venv /opt/hebrew-tts/.venv \
    && /opt/hebrew-tts/.venv/bin/pip install --no-cache-dir \
        "blue-onnx==${BLUE_ONNX_VERSION}" wyoming huggingface_hub phonikud-onnx piper-onnx colorlog regex \
    && /opt/hebrew-tts/.venv/bin/pip install --no-cache-dir --no-deps --ignore-requires-python \
        "phonikud==${PHONIKUD_VERSION}" "kokoro-onnx==${KOKORO_VERSION}" \
    && /opt/hebrew-tts/.venv/bin/python -c \
        "import blue_onnx, wyoming, huggingface_hub, phonikud, phonikud_onnx, piper_onnx, kokoro_onnx" \
    && rm -rf /var/lib/apt/lists/*

# ADD of a URL is checked again on every build, so a new add-on version gets the current server
ADD https://raw.githubusercontent.com/start-life/Home-Assistant/${SERVER_REF}/hebrew-tts/server.py /opt/hebrew-tts/server.py
ADD https://raw.githubusercontent.com/start-life/Home-Assistant/${SERVER_REF}/hebrew-tts/index.html /opt/hebrew-tts/index.html
RUN chmod 644 /opt/hebrew-tts/server.py /opt/hebrew-tts/index.html

ENV ORT_DISABLE_TELEMETRY=1
COPY rootfs /

# A Wyoming Describe round trip, not just an open port. The first start downloads ~1.8 GB.
HEALTHCHECK --start-period=30m --interval=30s --timeout=20s --retries=3 \
    CMD /opt/hebrew-tts/.venv/bin/python /usr/local/bin/health_check.py || exit 1

LABEL \
    org.opencontainers.image.title="Home Assistant add-on: Hebrew TTS" \
    org.opencontainers.image.source="https://github.com/start-life/Home-Assistant" \
    org.opencontainers.image.licenses="MIT"
