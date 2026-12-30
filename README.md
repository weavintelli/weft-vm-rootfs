# weft-vm-rootfs

Reproducible Debian 13 (Trixie) Slim reference Linux rootfs builds (`amd64` & `arm64`) for **Weft**'s Docker-free MicroVM sandboxes on **macOS** (`Virtualization.framework`) and **Windows** (`HCS`), built natively via GitHub Actions and published with verified `SHA256SUMS` as GitHub Releases.

## Architecture

```text
Dockerfile (BuildKit, multi-stage)
 ├── Stage 1 (`rootfs`, native linux/amd64 on ubuntu-26.04 & native linux/arm64 on ubuntu-26.04-arm)
 │    ├── Base: debian:13-slim (glibc, C.UTF-8, stripped docs/man/locales/apt cache)
 │    ├── CLI tools: antiword, jq, git, ripgrep, fd, curl, sqlite3, tree, file, ssh, iproute2, dnsutils, tar/zstd/xz/zip/unzip
 │    ├── Runtimes: bun + bunx (oven/bun:1-slim), uv + uvx (ghcr.io/astral-sh/uv), yq v4 (mikefarah/yq:4)
 │    ├── Shared Python: `uv python install 3.14 --default` into world-readable `/opt/uv/python` + lean KB document-conversion libraries (`PyMuPDF<2`, `pdfplumber`, `python-docx`, `mammoth`, `openpyxl`, `xlrd`, `python-pptx`, `markitdown>=0.1.0`, `beautifulsoup4`, `markdownify`, `lxml`, `defusedxml`, `ebooklib`, `Pillow`, `pyyaml`)
 │    ├── Runtime uv config: `/etc/uv/uv.toml` (Tsinghua TUNA primary + PyPI fallback)
 │    └── Smoke test as non-root `nobody`: Python stdlib + KB document libs (`kb-libs-ok`) + `antiword` + offline `uv venv --no-python-downloads` + bun/uv/jq/yq
 ├── Stage 2 (`packager`, --platform=$BUILDPLATFORM — zero QEMU overhead)
 │    ├── Strips `.dockerenv`/`.containerenv`, clears `/etc/resolv.conf`, creates mountpoints (`/workspaces`, `/mnt/host`, ...)
 │    ├── Packs LZ4HC level 9 EROFS (`mkfs.erofs -zlz4hc,9 -T 0 --mount-point=/`)
 │    ├── Wraps EROFS in 2 MiB-aligned 512-byte fixed VHD1 (`scripts/vhd1_footer.py`, `conectix`)
 │    ├── Optional local-only `ext4-vhd` (`mke2fs -d` + `resize2fs -M` + fixed VHD1)
 │    └── Emits `rootfs-<arch>.manifest.json` + `SHA256SUMS-<arch>`
 └── Stage 3 (`artifacts`, FROM scratch)
      └── Exported via `--output type=local` and verified by `scripts/build.sh`
```

> **Why shared `/opt/uv/python` matters**: All isolated non-root sandbox users (`UID >= 10000`) read the same preloaded CPython interpreter and preinstalled document-conversion site-packages directly from the read-only EROFS page cache (`UV_PYTHON_INSTALL_DIR=/opt/uv/python`, `UV_PYTHON_PREFERENCE=managed`, `UV_LINK_MODE=copy`, `chmod -R a+rX /opt/uv /etc/uv`).

## Release Artifacts & Tag Convention

Releases use CalVer tags:

```text
vYYYY.MM.DD       # standard date release (e.g. v2026.12.30)
vYYYY.MM.DD.N     # optional same-day rebuild (e.g. v2026.12.30.2)
```

Each GitHub Release publishes the 4 production images plus manifests and unified checksums:

| Artifact | Format | Target Platform |
| --- | --- | --- |
| `rootfs-arm64.erofs` | LZ4HC level 9 EROFS (`mkfs.erofs -zlz4hc,9`) | macOS Apple Silicon (`Virtualization.framework` + Kata kernel) |
| `rootfs-amd64.erofs` | LZ4HC level 9 EROFS (`mkfs.erofs -zlz4hc,9`) | macOS Intel (`Virtualization.framework` + Kata kernel) |
| `rootfs-arm64.erofs.vhd` | LZ4HC EROFS + 2 MiB-aligned fixed VHD1 (`conectix`) | Windows ARM64 (`HCS` + `weft-wsl2-kernel`) |
| `rootfs-amd64.erofs.vhd` | LZ4HC EROFS + 2 MiB-aligned fixed VHD1 (`conectix`) | Windows x64 (`HCS` + `weft-wsl2-kernel`) |
| `rootfs-{amd64,arm64}.manifest.json` | JSON metadata | Exact tool versions, release tag, commit SHA, byte sizes, SHA-256 |
| `SHA256SUMS` | SHA-256 checksums | Unified integrity verification for `weft` asset pinning |

## Cutting a New Release

1. Update [`Dockerfile`](Dockerfile) or [`rootfs.env`](rootfs.env) if needed, commit, and push to `main`.
2. Create and push a CalVer tag:
   ```bash
   git tag -a v2026.12.30 -m "Release v2026.12.30"
   git push origin v2026.12.30
   ```
3. GitHub Actions validates the tag format, builds native `amd64` (`ubuntu-26.04`) and `arm64` (`ubuntu-26.04-arm`) images, runs non-root smoke checks plus EROFS/VHD1 binary validation, and publishes the GitHub Release with unified `SHA256SUMS` and a ready-to-copy `weft` pinning snippet.
4. Update `WEFT_ROOTFS_RELEASE_TAG` and the 4 SHA-256 digests in `weft/scripts/lib/assets.ts`.

## Local Reproduction & Custom Builds

```bash
# Build both arm64 and amd64 (erofs + erofs-vhd)
./scripts/build.sh

# Build macOS Apple Silicon EROFS only
./scripts/build.sh --arch arm64 --formats erofs

# Build Windows x64 VHD1-wrapped EROFS + legacy ext4 fallback locally
./scripts/build.sh --arch amd64 --formats erofs-vhd,ext4-vhd

# Fast local build in China (override PyPI mirror during build)
UV_BUILD_INDEX_URL=https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple ./scripts/build.sh --arch arm64 --formats erofs

# Raw Docker BuildKit one-liner
docker buildx build --platform linux/arm64 --target artifacts --output type=local,dest=out .
```

## License

The build pipeline scripts and Dockerfile in this repository are licensed under the MIT License (see [`LICENSE`](LICENSE)). Built rootfs images aggregate Debian 13 packages, CPython, Bun, uv, yq, and Python libraries distributed under their respective upstream open-source licenses.
