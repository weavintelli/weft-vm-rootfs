# syntax=docker/dockerfile:1.7

# Weft Linux MicroVM Reference Rootfs (Debian 13 Trixie Slim)
#
# Multi-stage BuildKit pipeline producing:
#   - target `rootfs`:    clean multi-arch OCI image (debian:13-slim + bun + uv/python + KB libs + CLI tools)
#   - target `artifacts`: Linux-packed rootfs-${TARGETARCH}.{erofs,erofs.vhd[,ext4.vhd]} + manifest + SHA256SUMS
#
# Build via ./scripts/build.sh (or native GitHub Actions via .github/workflows/release-rootfs.yml).

ARG DEBIAN_IMAGE=debian:13-slim
ARG BUN_IMAGE=oven/bun:1-slim
ARG UV_IMAGE=ghcr.io/astral-sh/uv:latest
ARG YQ_IMAGE=mikefarah/yq:4
# Pin Python 3.14 by default so modern `markitdown>=0.1.0` (which currently
# requires `<3.15` for `onnxruntime` wheel ABI compatibility) resolves cleanly
# on both linux/arm64 and linux/amd64 without backtracking to legacy 0.0.2.
ARG PYTHON_VERSION=3.14
ARG ROOTFS_FORMATS=erofs,erofs-vhd
# Optional PyPI index mirror used ONLY during image build (empty = official PyPI
# on GitHub Actions; pass e.g. https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple
# for fast local builds in China). The shipped image always includes `/etc/uv/uv.toml`
# configured with TUNA primary + PyPI fallback for in-sandbox installs.
ARG UV_BUILD_INDEX_URL=""
ARG RELEASE_TAG=""
ARG GIT_COMMIT=""

FROM ${BUN_IMAGE} AS bun_bin
FROM ${UV_IMAGE} AS uv_bin
FROM ${YQ_IMAGE} AS yq_bin

# ---------------------------------------------------------------------------
# Stage 1: Target-arch reference rootfs (linux/arm64 or linux/amd64)
# ---------------------------------------------------------------------------
FROM ${DEBIAN_IMAGE} AS rootfs

ARG TARGETARCH
ARG PYTHON_VERSION
ARG UV_BUILD_INDEX_URL
ARG RELEASE_TAG
ARG GIT_COMMIT

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    UV_PYTHON_INSTALL_DIR=/opt/uv/python \
    UV_PYTHON_BIN_DIR=/usr/local/bin \
    UV_PYTHON_PREFERENCE=managed \
    UV_LINK_MODE=copy

# Install glibc-based Debian 13 core utilities and everyday Agent CLI tools
# (plus lightweight `antiword` for legacy `.doc` fallback; intentionally omits
# LibreOffice, OpenCV, Tesseract, and matplotlib to keep the rootfs lean).
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        antiword \
        bash \
        ca-certificates \
        coreutils \
        curl \
        diffutils \
        dnsutils \
        fd-find \
        file \
        findutils \
        gawk \
        git \
        grep \
        gzip \
        iproute2 \
        iputils-ping \
        jq \
        less \
        openssh-client \
        patch \
        procps \
        ripgrep \
        sed \
        sqlite3 \
        tar \
        tree \
        tzdata \
        unzip \
        xz-utils \
        zip \
        zstd \
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && rm -rf \
        /var/lib/apt/lists/* \
        /var/cache/apt/archives/* \
        /var/cache/debconf/*-old \
        /var/log/* \
        /usr/share/doc/* \
        /usr/share/man/* \
        /usr/share/info/* \
        /usr/share/lintian/* \
    && find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' -exec rm -rf {} +

# Install Bun (JS/TS runtime & package manager), uv/uvx, and mikefarah/yq v4.
COPY --from=bun_bin /usr/local/bin/bun /usr/local/bin/bun
RUN ln -sf /usr/local/bin/bun /usr/local/bin/bunx
COPY --from=uv_bin /uv /uvx /usr/local/bin/
COPY --from=yq_bin /usr/bin/yq /usr/local/bin/yq

# Preload Python into shared read-only /opt/uv/python and install lean Office/PDF
# document-conversion libraries into the shared system site-packages so all
# isolated non-root sandbox users (UID >= 10000) share both the interpreter and
# document libraries directly from the read-only EROFS/ext4 page cache.
# Note: `PyMuPDF<2` keeps lean classic `fitz` without v2's layout-model bloat,
# and base `markitdown>=0.1.0` avoids `[all]` extras (azure/whisper/openai).
RUN mkdir -p /opt/uv/python \
    && if [ -n "${PYTHON_VERSION}" ]; then \
         uv python install "${PYTHON_VERSION}" --default; \
       else \
         uv python install --default; \
       fi \
    && set -- \
         --system \
         --python /usr/local/bin/python3 \
         --no-cache \
         --break-system-packages \
         --compile-bytecode \
    && if [ -n "${UV_BUILD_INDEX_URL}" ]; then \
         set -- "$@" --default-index "${UV_BUILD_INDEX_URL}"; \
       fi \
    && uv pip install "$@" \
         'PyMuPDF<2' \
         pdfplumber \
         python-docx \
         mammoth \
         openpyxl \
         xlrd \
         python-pptx \
         'markitdown>=0.1.0' \
         beautifulsoup4 \
         markdownify \
         lxml \
         defusedxml \
         ebooklib \
         Pillow \
         pyyaml \
    && rm -rf /opt/uv/python/*/share/man /opt/uv/python/*/lib/python*/test /opt/uv/python/*/lib/python*/idlelib /opt/uv/python/*/lib/python*/turtledemo \
    && chmod -R a+rX /opt/uv \
    && rm -rf /root/.cache /tmp/* /var/tmp/*

# Configure system-wide uv PyPI mirror (Tsinghua TUNA primary, PyPI fallback)
# for in-sandbox installs AFTER build-time pip installs complete so overseas CI
# runners pull wheels fast from official PyPI while guests retain the mirror.
RUN mkdir -p /etc/uv \
    && cat <<'EOF' > /etc/uv/uv.toml
[[index]]
url = "https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple"
default = true

[[index]]
url = "https://pypi.org/simple"
EOF
RUN chmod -R a+rX /etc/uv

# Persist shared multi-user environment defaults for login and non-login shells.
RUN cat <<'EOF' > /etc/profile.d/weft-env.sh
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG="C.UTF-8"
export LC_ALL="C.UTF-8"
export UV_PYTHON_INSTALL_DIR="/opt/uv/python"
export UV_PYTHON_PREFERENCE="managed"
export UV_LINK_MODE="copy"
EOF
RUN cat <<'EOF' > /etc/environment
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
LANG="C.UTF-8"
LC_ALL="C.UTF-8"
UV_PYTHON_INSTALL_DIR="/opt/uv/python"
UV_PYTHON_PREFERENCE="managed"
UV_LINK_MODE="copy"
EOF

# Record verified tool versions and smoke-test execution as non-root `nobody`
# (proving read-only shared Python/Bun/uv/jq/yq access for sandboxed users).
RUN set -eux; \
    DEBIAN_VER="$(cat /etc/debian_version)"; \
    BUN_VER="$(bun --version)"; \
    UV_VER="$(uv --version)"; \
    PY_VER="$(python3 --version)"; \
    JQ_VER="$(jq --version)"; \
    YQ_VER="$(yq --version)"; \
    GIT_VER="$(git --version)"; \
    RG_VER="$(rg --version | head -n1)"; \
    { \
      if [ -n "${RELEASE_TAG}" ]; then printf 'RELEASE_TAG=%s\n' "${RELEASE_TAG}"; fi; \
      if [ -n "${GIT_COMMIT}" ]; then printf 'GIT_COMMIT=%s\n' "${GIT_COMMIT}"; fi; \
      printf 'ARCH=%s\nDEBIAN=%s\nBUN=%s\nUV=%s\nPYTHON=%s\nJQ=%s\nYQ=%s\nGIT=%s\nRG=%s\n' \
        "${TARGETARCH}" "${DEBIAN_VER}" "${BUN_VER}" "${UV_VER}" "${PY_VER}" "${JQ_VER}" "${YQ_VER}" "${GIT_VER}" "${RG_VER}"; \
    } > /etc/weft-rootfs-release; \
    su -s /bin/sh nobody -c ' \
      export HOME=/tmp/weft-smoke-home; \
      mkdir -p "$HOME" && \
      python3 -c "import json, sqlite3, ssl; print(ssl.OPENSSL_VERSION)" && \
      python3 -c "import fitz, pdfplumber, docx, mammoth, openpyxl, xlrd, pptx, markitdown, bs4, markdownify, lxml, defusedxml, ebooklib, PIL, yaml; print(\"kb-libs-ok\")" && \
      command -v antiword >/dev/null && \
      uv venv --offline --no-python-downloads "$HOME/venv" && \
      "$HOME/venv/bin/python" -c "import sys; print(sys.executable)" && \
      rm -rf "$HOME" && \
      bun --version && uv --version && jq --version && yq --version'

# ---------------------------------------------------------------------------
# Stage 2: Native-arch Linux packager (runs on $BUILDPLATFORM, zero QEMU cost
# for LZ4HC EROFS compression and optional rootless mke2fs ext4 creation)
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM ${DEBIAN_IMAGE} AS packager

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        e2fsprogs \
        erofs-utils \
        python3 \
    && rm -rf /var/lib/apt/lists/*

COPY scripts/vhd1_footer.py /usr/local/bin/vhd1_footer.py
COPY scripts/pack-rootfs.sh /usr/local/bin/pack-rootfs.sh
RUN chmod +x /usr/local/bin/vhd1_footer.py /usr/local/bin/pack-rootfs.sh \
    && python3 /usr/local/bin/vhd1_footer.py --self-test

# Declare target-specific ARGs AFTER tool installation so BuildKit reuses the
# packager layer cache across arm64 and amd64 builds.
ARG TARGETARCH
ARG ROOTFS_FORMATS

COPY --from=rootfs / /mnt/rootfs

RUN /usr/local/bin/pack-rootfs.sh /mnt/rootfs /out "${TARGETARCH}" "${ROOTFS_FORMATS}"

# ---------------------------------------------------------------------------
# Stage 3: Scratch export stage for `--output type=local,dest=...`
# ---------------------------------------------------------------------------
FROM scratch AS artifacts
COPY --from=packager /out/ /
