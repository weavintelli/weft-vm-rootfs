#!/usr/bin/env bash
set -euo pipefail

# Runs inside the Linux BuildKit `packager` stage (native $BUILDPLATFORM) so
# Linux POSIX permissions, symlinks, and case-sensitivity are preserved even
# when built from a macOS or Windows host.

ROOTFS_DIR="${1:?rootfs directory required}"
OUT_DIR="${2:?output directory required}"
ARCH="${3:?target arch (amd64|arm64) required}"
FORMATS="${4:-erofs,erofs-vhd}"

mkdir -p "${OUT_DIR}"

# Strip build-time container runtime artifacts so they never leak into guest VMs.
rm -f "${ROOTFS_DIR}/.dockerenv" "${ROOTFS_DIR}/.containerenv"
: > "${ROOTFS_DIR}/etc/resolv.conf"

# Ensure standard Linux mountpoints exist with clean permissions.
mkdir -p \
  "${ROOTFS_DIR}/proc" \
  "${ROOTFS_DIR}/sys" \
  "${ROOTFS_DIR}/dev" \
  "${ROOTFS_DIR}/dev/pts" \
  "${ROOTFS_DIR}/dev/shm" \
  "${ROOTFS_DIR}/run" \
  "${ROOTFS_DIR}/tmp" \
  "${ROOTFS_DIR}/workspaces" \
  "${ROOTFS_DIR}/mnt/host"
chmod 1777 "${ROOTFS_DIR}/tmp" "${ROOTFS_DIR}/dev/shm"
chmod 0755 "${ROOTFS_DIR}/workspaces" "${ROOTFS_DIR}/mnt/host"

has_format() {
  [[ ",${FORMATS}," == *",$1,"* ]]
}

EROFS_PATH="${OUT_DIR}/rootfs-${ARCH}.erofs"
EROFS_VHD_PATH="${OUT_DIR}/rootfs-${ARCH}.erofs.vhd"
EXT4_VHD_PATH="${OUT_DIR}/rootfs-${ARCH}.ext4.vhd"

if has_format "erofs" || has_format "erofs-vhd"; then
  echo "==> Packing LZ4HC EROFS (${ARCH})..."
  # LZ4HC is required for Kata Containers prebuilt kernels (CONFIG_EROFS_FS_ZIP=y
  # + CONFIG_LZ4_DECOMPRESS=y; ZSTD/LZMA/SquashFS are disabled in Kata).
  mkfs.erofs \
    -zlz4hc,9 \
    -T 0 \
    --mount-point=/ \
    "${EROFS_PATH}" \
    "${ROOTFS_DIR}"

  if has_format "erofs-vhd"; then
    echo "==> Wrapping EROFS in fixed VHD1 (${ARCH})..."
    python3 /usr/local/bin/vhd1_footer.py "${EROFS_PATH}" "${EROFS_VHD_PATH}"
  fi

  if ! has_format "erofs"; then
    rm -f "${EROFS_PATH}"
  fi
fi

if has_format "ext4-vhd"; then
  echo "==> Packing read-only ext4 + fixed VHD1 (${ARCH})..."
  TMP_EXT4="/tmp/rootfs-${ARCH}.ext4"
  rm -f "${TMP_EXT4}"

  # Estimate initial ext4 image size generously (1.45x payload + 96 MiB inode/meta
  # headroom), populate rootlessly with mke2fs -d, then shrink tightly via resize2fs -M.
  USED_KB="$(du -sk "${ROOTFS_DIR}" | awk '{print $1}')"
  INIT_MB="$(( (USED_KB * 145 / 100 / 1024) + 96 ))"
  truncate -s "${INIT_MB}M" "${TMP_EXT4}"

  mke2fs \
    -q \
    -t ext4 \
    -b 4096 \
    -d "${ROOTFS_DIR}" \
    -O ^has_journal,extent,dir_index \
    -m 0 \
    -L "weft-rootfs" \
    "${TMP_EXT4}"

  e2fsck -fy "${TMP_EXT4}" >/dev/null 2>&1 || true
  resize2fs -M "${TMP_EXT4}" >/dev/null
  e2fsck -fy "${TMP_EXT4}" >/dev/null 2>&1 || true

  python3 /usr/local/bin/vhd1_footer.py "${TMP_EXT4}" "${EXT4_VHD_PATH}"
  rm -f "${TMP_EXT4}"
fi

echo "==> Writing manifest and SHA256SUMS (${ARCH})..."
python3 - "${ROOTFS_DIR}" "${OUT_DIR}" "${ARCH}" <<'PY'
import hashlib, json, pathlib, sys

rootfs_dir = pathlib.Path(sys.argv[1])
out_dir = pathlib.Path(sys.argv[2])
arch = sys.argv[3]

release_meta = {}
release_file = rootfs_dir / "etc" / "weft-rootfs-release"
if release_file.exists():
    for line in release_file.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            release_meta[k.strip()] = v.strip()

artifacts = []
sum_lines = []
for p in sorted(out_dir.iterdir()):
    if not p.is_file() or p.name.endswith((".json", "SHA256SUMS")) or p.name.startswith("SHA256SUMS"):
        continue
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    digest = h.hexdigest()
    artifacts.append({
        "name": p.name,
        "size_bytes": p.stat().st_size,
        "sha256": digest,
    })
    sum_lines.append(f"{digest}  {p.name}")

(out_dir / f"SHA256SUMS-{arch}").write_text("\n".join(sum_lines) + "\n", encoding="utf-8")
(out_dir / f"rootfs-{arch}.manifest.json").write_text(
    json.dumps(
        {
            "arch": arch,
            "release": release_meta,
            "artifacts": artifacts,
        },
        indent=2,
        ensure_ascii=False,
    )
    + "\n",
    encoding="utf-8",
)
PY

ls -lh "${OUT_DIR}"
