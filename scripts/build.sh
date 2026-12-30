#!/usr/bin/env bash
set -euo pipefail

# Build Weft's dual-arch (arm64 + amd64) Debian 13 Slim reference rootfs images
# (LZ4HC EROFS, EROFS+VHD1, and optional read-only ext4+VHD1) via `docker buildx`.
#
# Defaults are loaded from `rootfs.env` and can be overridden via CLI flags or
# environment variables. Uses deterministic source-tree SHA-256 fingerprinting
# locally (disable with `--no-cache-fp` in CI).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Preserve caller-provided environment overrides before sourcing `rootfs.env`.
_ENV_DEBIAN_IMAGE="${DEBIAN_IMAGE:-}"
_ENV_BUN_IMAGE="${BUN_IMAGE:-}"
_ENV_UV_IMAGE="${UV_IMAGE:-}"
_ENV_YQ_IMAGE="${YQ_IMAGE:-}"
_ENV_PYTHON_VERSION="${PYTHON_VERSION:-}"
_ENV_FORMATS="${FORMATS:-${ROOTFS_FORMATS:-}}"

if [[ -f "${REPO_DIR}/rootfs.env" ]]; then
  # shellcheck source=../rootfs.env
  source "${REPO_DIR}/rootfs.env"
fi

DEBIAN_IMAGE="${_ENV_DEBIAN_IMAGE:-${DEBIAN_IMAGE:-debian:13-slim}}"
BUN_IMAGE="${_ENV_BUN_IMAGE:-${BUN_IMAGE:-oven/bun:1-slim}}"
UV_IMAGE="${_ENV_UV_IMAGE:-${UV_IMAGE:-ghcr.io/astral-sh/uv:latest}}"
YQ_IMAGE="${_ENV_YQ_IMAGE:-${YQ_IMAGE:-mikefarah/yq:4}}"
PYTHON_VERSION="${_ENV_PYTHON_VERSION:-${PYTHON_VERSION:-3.14}}"
FORMATS="${_ENV_FORMATS:-${ROOTFS_FORMATS:-erofs,erofs-vhd}}"
UV_BUILD_INDEX_URL="${UV_BUILD_INDEX_URL:-}"
OUT_DIR="${OUT_DIR:-${REPO_DIR}/out}"
ARCHES="${ARCHES:-arm64 amd64}"
PROGRESS="${PROGRESS:-auto}"
RELEASE_TAG="${RELEASE_TAG:-}"
GIT_COMMIT="${GIT_COMMIT:-}"
USE_CACHE_FP=1
OCI_ONLY=0

usage() {
  cat <<'EOF'
Usage: ./scripts/build.sh [options]

Options:
  --arch <list>          Space- or comma-separated architectures (default: "arm64 amd64")
  --formats <list>       Comma-separated formats: erofs,erofs-vhd,ext4-vhd (default from rootfs.env: erofs,erofs-vhd)
  --out <dir>            Output directory (default: ./out)
  --python <version>     Pin Python version for uv (default from rootfs.env: 3.14)
  --release-tag <tag>    Record RELEASE_TAG into /etc/weft-rootfs-release and manifest
  --git-commit <sha>     Record GIT_COMMIT into /etc/weft-rootfs-release and manifest
  --no-cache-fp          Always run docker buildx without local source-fingerprint skipping
  --oci-only             Only build the `rootfs` OCI image stage (skip disk packing)
  -h, --help             Show this help

Environment overrides:
  DEBIAN_IMAGE, BUN_IMAGE, UV_IMAGE, YQ_IMAGE, PYTHON_VERSION,
  UV_BUILD_INDEX_URL (e.g. https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple),
  PROGRESS (auto | plain | tty)

Examples:
  ./scripts/build.sh
  ./scripts/build.sh --arch arm64 --formats erofs
  ./scripts/build.sh --arch amd64 --formats erofs,erofs-vhd
  ./scripts/build.sh --arch amd64 --formats ext4-vhd
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      ARCHES="${2//,/ }"
      shift 2
      ;;
    --formats)
      FORMATS="$2"
      shift 2
      ;;
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --python)
      PYTHON_VERSION="$2"
      shift 2
      ;;
    --release-tag)
      RELEASE_TAG="$2"
      shift 2
      ;;
    --git-commit)
      GIT_COMMIT="$2"
      shift 2
      ;;
    --no-cache-fp)
      USE_CACHE_FP=0
      shift
      ;;
    --oci-only)
      OCI_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

DOCKER_CHECKED=0
require_docker_buildx() {
  if [[ "${DOCKER_CHECKED}" -eq 1 ]]; then
    return 0
  fi
  if ! command -v docker >/dev/null 2>&1; then
    echo "error: 'docker' CLI not found in PATH" >&2
    exit 1
  fi
  if ! docker buildx version >/dev/null 2>&1; then
    echo "error: 'docker buildx' is required but not available" >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "error: Docker daemon is not running; start Docker and retry" >&2
    exit 1
  fi
  DOCKER_CHECKED=1
}

STAGE_DIRS=()
cleanup() {
  for d in "${STAGE_DIRS[@]:-}"; do
    if [[ -n "${d}" && -d "${d}" ]]; then
      rm -rf "${d}"
    fi
  done
}
trap cleanup EXIT

canonical_formats_slug() {
  python3 - "$1" <<'PY'
import sys
valid = {"erofs", "erofs-vhd", "ext4-vhd"}
parts = sorted({p.strip().lower() for p in sys.argv[1].split(",") if p.strip()})
if not parts:
    raise SystemExit("error: empty --formats")
bad = [p for p in parts if p not in valid]
if bad:
    raise SystemExit(f"error: unsupported rootfs format(s): {bad} (expected: erofs, erofs-vhd, ext4-vhd)")
print(",".join(parts))
PY
}

FORMATS="$(canonical_formats_slug "${FORMATS}")"
FORMAT_SLUG="${FORMATS//,/_}"

compute_rootfs_fingerprint() {
  local arch="$1"
  python3 - "${REPO_DIR}" "${arch}" "${FORMATS}" "${PYTHON_VERSION}" \
    "${DEBIAN_IMAGE}" "${BUN_IMAGE}" "${UV_IMAGE}" "${YQ_IMAGE}" \
    "${UV_BUILD_INDEX_URL}" "${RELEASE_TAG}" "${GIT_COMMIT}" <<'PY'
import hashlib, os, pathlib, sys

repo_dir = pathlib.Path(sys.argv[1]).resolve()
(
    arch, formats, py_ver, deb_img, bun_img, uv_img, yq_img,
    uv_idx, rel_tag, git_commit,
) = sys.argv[2:12]

exclude_dirs = {"out", ".git", ".github"}
exclude_files = {".DS_Store", "README.md", "LICENSE"}

lines = [
    f"arch={arch}",
    f"formats={formats}",
    f"PYTHON_VERSION={py_ver}",
    f"DEBIAN_IMAGE={deb_img}",
    f"BUN_IMAGE={bun_img}",
    f"UV_IMAGE={uv_img}",
    f"YQ_IMAGE={yq_img}",
    f"UV_BUILD_INDEX_URL={uv_idx}",
    f"RELEASE_TAG={rel_tag}",
    f"GIT_COMMIT={git_commit}",
]

paths = []
for dirpath, dirnames, filenames in os.walk(repo_dir):
    dirnames[:] = sorted(d for d in dirnames if d not in exclude_dirs and not d.startswith(".stage-"))
    for fname in sorted(filenames):
        if fname in exclude_files:
            continue
        paths.append(pathlib.Path(dirpath) / fname)

paths.sort(key=lambda p: p.relative_to(repo_dir).as_posix())
for p in paths:
    rel = p.relative_to(repo_dir).as_posix()
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    lines.append(f"{h.hexdigest()}  {rel}")

print(hashlib.sha256(("\n".join(lines) + "\n").encode("utf-8")).hexdigest())
PY
}

verify_requested_outputs() {
  local arch="$1"
  local check_sums="${2:-0}"

  if [[ "${check_sums}" -eq 1 ]]; then
    local sums="${OUT_DIR}/SHA256SUMS-${arch}"
    if [[ ! -f "${sums}" ]]; then
      echo "error: missing ${sums} after export" >&2
      return 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then
      (cd "${OUT_DIR}" && sha256sum -c "SHA256SUMS-${arch}")
    elif command -v shasum >/dev/null 2>&1; then
      (cd "${OUT_DIR}" && shasum -a 256 -c "SHA256SUMS-${arch}")
    fi
  fi

  python3 - "${OUT_DIR}" "${arch}" "${FORMATS}" <<'PY'
import json, pathlib, struct, sys

out_dir = pathlib.Path(sys.argv[1])
arch = sys.argv[2]
formats = {p.strip() for p in sys.argv[3].split(",") if p.strip()}

expected_names = set()

if "erofs" in formats:
    name = f"rootfs-{arch}.erofs"
    expected_names.add(name)
    erofs = out_dir / name
    if not erofs.is_file() or erofs.stat().st_size < 4096:
        raise SystemExit(f"{erofs.name}: missing or too small")
    with erofs.open("rb") as f:
        f.seek(1024)
        (magic,) = struct.unpack("<I", f.read(4))
    if magic != 0xE0F5E1E2:
        raise SystemExit(f"{erofs.name}: bad EROFS magic 0x{magic:08x}")

for fmt_key, name, expected_fs in (
    ("erofs-vhd", f"rootfs-{arch}.erofs.vhd", ("erofs", 1024, "<I", 0xE0F5E1E2)),
    ("ext4-vhd", f"rootfs-{arch}.ext4.vhd", ("ext4", 1080, "<H", 0xEF53)),
):
    if fmt_key not in formats:
        continue
    expected_names.add(name)
    p = out_dir / name
    if not p.is_file():
        raise SystemExit(f"{name}: missing")
    size = p.stat().st_size
    if size <= 512 or (size - 512) % (2 * 1024 * 1024) != 0:
        raise SystemExit(f"{name}: payload size {size - 512} is not 2 MiB aligned")
    with p.open("rb") as f:
        label, offset, fmt, want_magic = expected_fs
        f.seek(offset)
        (got_magic,) = struct.unpack(fmt, f.read(struct.calcsize(fmt)))
        if got_magic != want_magic:
            raise SystemExit(f"{name}: bad {label} magic 0x{got_magic:x}")
        f.seek(size - 512)
        footer = f.read(512)
    if footer[:8] != b"conectix":
        raise SystemExit(f"{name}: bad VHD1 cookie {footer[:8]!r}")
    stored_checksum = struct.unpack(">I", footer[64:68])[0]
    zeroed = footer[:64] + b"\x00\x00\x00\x00" + footer[68:]
    computed = (~sum(zeroed)) & 0xFFFFFFFF
    if stored_checksum != computed:
        raise SystemExit(f"{name}: VHD1 footer checksum mismatch")
    (curr_size,) = struct.unpack(">Q", footer[48:56])
    (disk_type,) = struct.unpack(">I", footer[60:64])
    if disk_type != 2:
        raise SystemExit(f"{name}: expected fixed VHD disk_type=2, got {disk_type}")
    if curr_size != size - 512:
        raise SystemExit(f"{name}: VHD current_size mismatch")

manifest_path = out_dir / f"rootfs-{arch}.manifest.json"
if not manifest_path.is_file():
    raise SystemExit(f"{manifest_path.name}: missing")
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
if manifest.get("arch") != arch:
    raise SystemExit(f"{manifest_path.name}: arch mismatch ({manifest.get('arch')!r} != {arch!r})")
recorded = {a["name"] for a in manifest.get("artifacts", [])}
missing_in_manifest = sorted(expected_names - recorded)
if missing_in_manifest:
    raise SystemExit(f"{manifest_path.name}: missing artifacts {missing_in_manifest}")

print(f"==> Verified rootfs filesystem magic, VHD1 footers & manifest ({arch}, formats={','.join(sorted(formats))})")
PY
}

mkdir -p "${OUT_DIR}"

echo "==> Build engine : docker buildx"
echo "==> Architectures: ${ARCHES}"
echo "==> Formats      : ${FORMATS}"
echo "==> Python       : ${PYTHON_VERSION}"
echo "==> Output dir   : ${OUT_DIR}"
[[ -n "${RELEASE_TAG}" ]] && echo "==> Release tag  : ${RELEASE_TAG}"

for arch in ${ARCHES}; do
  case "${arch}" in
    arm64|amd64) ;;
    *)
      echo "error: unsupported arch '${arch}' (expected arm64 or amd64)" >&2
      exit 2
      ;;
  esac

  PLATFORM="linux/${arch}"
  FP_FILE="${OUT_DIR}/.rootfs-${arch}.${FORMAT_SLUG}.input-sha256"
  INPUT_FP=""

  if [[ "${OCI_ONLY}" -eq 0 && "${USE_CACHE_FP}" -eq 1 ]]; then
    INPUT_FP="$(compute_rootfs_fingerprint "${arch}")"
    CACHED_FP=""
    if [[ -f "${FP_FILE}" ]]; then
      CACHED_FP="$(tr -d '[:space:]' < "${FP_FILE}")"
    fi
    if [[ "${CACHED_FP}" == "${INPUT_FP}" ]] && verify_requested_outputs "${arch}" 0 >/dev/null 2>&1; then
      echo ""
      echo "==> Reusing built rootfs (${arch}, formats=${FORMATS}, source fingerprint verified: ${INPUT_FP:0:12}...)"
      verify_requested_outputs "${arch}" 0
      continue
    fi
  fi

  require_docker_buildx
  echo ""
  echo "================================================================"
  echo "==> Building Weft reference rootfs for ${PLATFORM} (formats=${FORMATS})"
  echo "================================================================"

  COMMON_ARGS=(
    -f "${REPO_DIR}/Dockerfile"
    --platform "${PLATFORM}"
    --progress "${PROGRESS}"
    --build-arg "ROOTFS_FORMATS=${FORMATS}"
    --build-arg "DEBIAN_IMAGE=${DEBIAN_IMAGE}"
    --build-arg "BUN_IMAGE=${BUN_IMAGE}"
    --build-arg "UV_IMAGE=${UV_IMAGE}"
    --build-arg "YQ_IMAGE=${YQ_IMAGE}"
    --build-arg "PYTHON_VERSION=${PYTHON_VERSION}"
  )
  if [[ -n "${UV_BUILD_INDEX_URL}" ]]; then
    COMMON_ARGS+=(--build-arg "UV_BUILD_INDEX_URL=${UV_BUILD_INDEX_URL}")
  fi
  if [[ -n "${RELEASE_TAG}" ]]; then
    COMMON_ARGS+=(--build-arg "RELEASE_TAG=${RELEASE_TAG}")
  fi
  if [[ -n "${GIT_COMMIT}" ]]; then
    COMMON_ARGS+=(--build-arg "GIT_COMMIT=${GIT_COMMIT}")
  fi

  if [[ "${OCI_ONLY}" -eq 1 ]]; then
    TAG="weft-rootfs:${arch}"
    docker buildx build "${COMMON_ARGS[@]}" --target rootfs --tag "${TAG}" --load "${REPO_DIR}"
  else
    STAGE_DIR="$(mktemp -d "${OUT_DIR}/.stage-${arch}.XXXXXX")"
    STAGE_DIRS+=("${STAGE_DIR}")

    docker buildx build \
      "${COMMON_ARGS[@]}" \
      --target artifacts \
      --output "type=local,dest=${STAGE_DIR}" \
      "${REPO_DIR}"

    FOUND=0
    while IFS= read -r -d '' file; do
      mv -f "${file}" "${OUT_DIR}/$(basename "${file}")"
      FOUND=$((FOUND + 1))
    done < <(find "${STAGE_DIR}" -type f \( -name "rootfs-${arch}.*" -o -name "SHA256SUMS-${arch}" \) -print0)

    if [[ "${FOUND}" -eq 0 ]]; then
      echo "error: no artifacts found in staging directory ${STAGE_DIR}" >&2
      find "${STAGE_DIR}" -maxdepth 4 -ls >&2 || true
      exit 1
    fi

    rm -rf "${STAGE_DIR}"
    verify_requested_outputs "${arch}" 1
    if [[ "${USE_CACHE_FP}" -eq 1 && -n "${INPUT_FP}" ]]; then
      printf '%s\n' "${INPUT_FP}" > "${FP_FILE}"
    fi
  fi
done

if [[ "${OCI_ONLY}" -eq 0 ]]; then
  echo ""
  echo "==> Final artifacts in ${OUT_DIR}:"
  ls -lh "${OUT_DIR}"
fi
