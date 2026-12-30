#!/usr/bin/env python3
"""Wrap a raw filesystem image (EROFS or ext4) in a fixed VHD1 container.

Windows HCS (`VirtualPMem` / `Scsi`) requires virtual disk headers rather than
raw filesystem files. A fixed VHD1 appends a deterministic 512-byte `conectix`
footer after sector/alignment-padded raw bytes with zero data re-encoding.
"""

from __future__ import annotations

import hashlib
import struct
import sys
from pathlib import Path

SECTOR_SIZE = 512
# 2 MiB alignment satisfies 512B VHD sector, 4 KiB block, and Hyper-V VPMem
# hugepage alignment requirements while adding negligible overhead.
DEFAULT_ALIGN_BYTES = 2 * 1024 * 1024
VHD_COOKIE = b"conectix"
VHD_FEATURES_RESERVED = 0x00000002
VHD_FORMAT_VERSION = 0x00010000
VHD_FIXED_DATA_OFFSET = 0xFFFFFFFFFFFFFFFF
VHD_CREATOR_APP = b"weft"
VHD_CREATOR_VERSION = 0x00010000
VHD_CREATOR_HOST_OS = b"Wi2k"
VHD_DISK_TYPE_FIXED = 2


def compute_chs(total_bytes: int) -> tuple[int, int, int]:
    """Compute VHD1 CHS geometry per Microsoft VHD Image Format Specification."""
    total_sectors = total_bytes // SECTOR_SIZE
    if total_sectors > 65535 * 16 * 255:
        total_sectors = 65535 * 16 * 255

    if total_sectors >= 65535 * 16 * 63:
        sectors_per_track = 255
        heads = 16
        cylinder_times_heads = total_sectors // sectors_per_track
    else:
        sectors_per_track = 17
        cylinder_times_heads = total_sectors // sectors_per_track
        heads = (cylinder_times_heads + 1023) // 1024
        if heads < 4:
            heads = 4
        if cylinder_times_heads >= heads * 1024 or heads > 16:
            sectors_per_track = 31
            heads = 16
            cylinder_times_heads = total_sectors // sectors_per_track
        if cylinder_times_heads >= heads * 1024:
            sectors_per_track = 63
            heads = 16
            cylinder_times_heads = total_sectors // sectors_per_track

    cylinders = cylinder_times_heads // heads
    return cylinders, heads, sectors_per_track


def build_vhd1_footer(data_size: int, unique_id: bytes) -> bytes:
    """Build a valid 512-byte big-endian fixed-disk VHD1 footer."""
    if data_size <= 0 or data_size % SECTOR_SIZE != 0:
        raise ValueError(f"VHD1 data_size must be a positive multiple of 512, got {data_size}")
    if len(unique_id) != 16:
        raise ValueError("unique_id must be exactly 16 bytes")

    cylinders, heads, spt = compute_chs(data_size)

    # Microsoft VHD1 Fixed Disk Footer layout (512 bytes, big-endian):
    #   0..8   cookie ("conectix")
    #   8..12  features (0x00000002)
    #  12..16  file format version (0x00010000)
    #  16..24  data offset (0xFFFFFFFFFFFFFFFF for fixed disk)
    #  24..28  timestamp (0 = deterministic 2000-01-01T00:00:00Z)
    #  28..32  creator application ("weft")
    #  32..36  creator version (0x00010000)
    #  36..40  creator host OS ("Wi2k")
    #  40..48  original size (u64)
    #  48..56  current size (u64)
    #  56..60  disk geometry: cylinders (u16), heads (u8), sectors/track (u8)
    #  60..64  disk type (2 = fixed hard disk)
    #  64..68  checksum (u32, one's complement sum)
    #  68..84  unique id (16 bytes)
    #  84..85  saved state (0)
    #  85..512 reserved (427 zero bytes)
    head = struct.pack(
        ">8sIIQI4sI4sQQHBBII16sB",
        VHD_COOKIE,
        VHD_FEATURES_RESERVED,
        VHD_FORMAT_VERSION,
        VHD_FIXED_DATA_OFFSET,
        0,
        VHD_CREATOR_APP,
        VHD_CREATOR_VERSION,
        VHD_CREATOR_HOST_OS,
        data_size,
        data_size,
        cylinders,
        heads,
        spt,
        VHD_DISK_TYPE_FIXED,
        0,
        unique_id,
        0,
    )
    assert len(head) == 85, f"expected 85-byte VHD header struct, got {len(head)}"
    footer_zero = head + bytes(SECTOR_SIZE - len(head))
    checksum = (~sum(footer_zero)) & 0xFFFFFFFF

    footer = (
        footer_zero[:64]
        + struct.pack(">I", checksum)
        + footer_zero[68:]
    )
    assert len(footer) == SECTOR_SIZE
    return footer


def verify_vhd1_footer(footer: bytes, expected_data_size: int) -> None:
    if len(footer) != SECTOR_SIZE:
        raise AssertionError(f"footer length {len(footer)} != 512")
    if footer[:8] != VHD_COOKIE:
        raise AssertionError("bad VHD1 cookie")
    stored_checksum = struct.unpack(">I", footer[64:68])[0]
    zeroed = footer[:64] + b"\x00\x00\x00\x00" + footer[68:]
    computed = (~sum(zeroed)) & 0xFFFFFFFF
    if stored_checksum != computed:
        raise AssertionError(f"checksum mismatch: stored={stored_checksum:#x} computed={computed:#x}")
    orig_size, cur_size = struct.unpack(">QQ", footer[40:56])
    disk_type = struct.unpack(">I", footer[60:64])[0]
    if orig_size != expected_data_size or cur_size != expected_data_size:
        raise AssertionError(f"size mismatch: {orig_size}/{cur_size} != {expected_data_size}")
    if disk_type != VHD_DISK_TYPE_FIXED:
        raise AssertionError(f"disk_type {disk_type} != fixed (2)")


def wrap_raw_to_vhd1(src: Path, dst: Path, align_bytes: int = DEFAULT_ALIGN_BYTES) -> int:
    if align_bytes % SECTOR_SIZE != 0 or align_bytes <= 0:
        raise ValueError("align_bytes must be a positive multiple of 512")
    raw_size = src.stat().st_size
    if raw_size == 0:
        raise ValueError(f"input image is empty: {src}")

    padded_size = ((raw_size + align_bytes - 1) // align_bytes) * align_bytes
    pad_len = padded_size - raw_size

    h = hashlib.sha256()
    with src.open("rb") as f_in, dst.open("wb") as f_out:
        while True:
            chunk = f_in.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
            f_out.write(chunk)
        remaining = pad_len
        zero_block = bytes(min(1024 * 1024, max(remaining, 1)))
        while remaining > 0:
            step = min(remaining, len(zero_block))
            f_out.write(zero_block[:step])
            remaining -= step
        footer = build_vhd1_footer(padded_size, h.digest()[:16])
        verify_vhd1_footer(footer, padded_size)
        f_out.write(footer)

    return padded_size + SECTOR_SIZE


def self_test() -> None:
    footer = build_vhd1_footer(64 * 1024 * 1024, hashlib.sha256(b"weft-test").digest()[:16])
    verify_vhd1_footer(footer, 64 * 1024 * 1024)
    cyl, heads, spt = struct.unpack(">HBB", footer[56:60])
    assert cyl > 0 and heads > 0 and spt > 0
    print(f"vhd1_footer self-test ok (64MiB CHS={cyl}/{heads}/{spt})")


def main() -> int:
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        self_test()
        return 0
    if len(sys.argv) != 3:
        print("usage: vhd1_footer.py <input-raw-image> <output.vhd>", file=sys.stderr)
        return 2
    src = Path(sys.argv[1])
    dst = Path(sys.argv[2])
    total = wrap_raw_to_vhd1(src, dst)
    print(f"wrapped {src.name} -> {dst.name} ({total} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
