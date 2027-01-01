#!/usr/bin/env python3
"""Verify ARM64 Linux kernel Image header, entry jump target, banner, and optional KPM payload."""

from __future__ import annotations

import argparse
import os
import re
import struct
import sys


def fail(msg: str) -> None:
    print(f"::error::verify_kernel_image: {msg}", file=sys.stderr)
    sys.exit(1)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Validate ARM64 kernel Image binary integrity before boot.img packaging."
    )
    parser.add_argument("image", help="Path to uncompressed ARM64 kernel Image")
    parser.add_argument(
        "--expect-kmi",
        default="",
        help="Required release prefix in 'Linux version <release>' (e.g. 6.6.89-android15-8-)",
    )
    parser.add_argument(
        "--expect-4k",
        action="store_true",
        help="Require the 'Linux version <release>' token to end with '-4k'",
    )
    parser.add_argument(
        "--kpm-patched",
        action="store_true",
        help="Validate appended KernelPatch (kpimg) payload integrity",
    )
    parser.add_argument(
        "--raw-size",
        type=int,
        default=0,
        help="Original unpatched Image size in bytes (used with --kpm-patched)",
    )
    args = parser.parse_args()

    if not os.path.isfile(args.image):
        fail(f"Image file not found: {args.image}")

    with open(args.image, "rb") as f:
        data = f.read()

    file_size = len(data)
    if file_size < 8 * 1024 * 1024:
        fail(f"Image too small ({file_size} bytes < 8 MiB)")

    code0, code1, _text_off, image_size, _flags, _r2, _r3, _r4, magic, _r5 = struct.unpack(
        "<IIQQQQQQ4sI", data[:64]
    )
    if magic != b"ARMd":
        fail(f"Invalid ARM64 Image magic at +0x38: {magic!r} (expected b'ARMd')")

    if image_size < file_size:
        fail(f"Header image_size (0x{image_size:x}) < file size (0x{file_size:x})")

    if (code0 & 0xFC000000) == 0x14000000:
        branch_pc = 0
        insn = code0
    elif (code1 & 0xFC000000) == 0x14000000:
        branch_pc = 4
        insn = code1
    else:
        fail(
            f"Neither code0 (0x{code0:08x}) nor code1 (0x{code1:08x}) is an ARM64 unconditional B instruction"
        )

    imm26 = insn & 0x03FFFFFF
    if imm26 & 0x02000000:
        imm26 -= 0x04000000
    target = branch_pc + imm26 * 4

    if target < 0x40 or target > file_size - 4:
        fail(
            f"ARM64 entry branch at +0x{branch_pc:x} (0x{insn:08x}) targets 0x{target:08x}, "
            f"outside Image bounds [0x40, 0x{file_size - 4:08x}] (EOF=0x{file_size:08x}, "
            f"delta={target - file_size:+d} bytes)"
        )

    t_insn = struct.unpack("<I", data[target : target + 4])[0]
    if t_insn in (0x00000000, 0xFFFFFFFF):
        fail(
            f"ARM64 entry target 0x{target:08x} contains invalid instruction 0x{t_insn:08x}"
        )

    matches = list(re.finditer(rb"Linux version ([^\s\x00]+)", data))
    if not matches:
        fail("Could not locate 'Linux version <release>' banner inside Image")

    release = matches[0].group(1).decode("ascii", "replace")
    if args.expect_kmi and not release.startswith(args.expect_kmi):
        fail(
            f"Release '{release}' does not start with expected KMI prefix '{args.expect_kmi}'"
        )
    if args.expect_4k and not release.endswith("-4k"):
        fail(f"Release '{release}' does not end with '-4k'")

    kpm_status = "skipped (not KPM-patched)"
    if args.kpm_patched:
        if args.raw_size > 0:
            delta = file_size - args.raw_size
            if delta < 65536:
                fail(
                    f"KPM payload delta too small ({delta} bytes < 65536); "
                    "likely dummy/empty kpimg"
                )
            aligned_raw = (args.raw_size + 4095) & ~4095
            if aligned_raw + 4 <= file_size and data[aligned_raw : aligned_raw + 4] == b"\xaa\x00\x00\x00":
                fail(
                    f"Detected dummy 0xAA placeholder at page-aligned raw offset 0x{aligned_raw:x}"
                )
            tail = data[args.raw_size :]
        else:
            tail = data[-1024 * 1024 :]

        kp_idx = tail.find(b"KP11")
        if kp_idx == -1:
            fail("Missing b'KP11' magic marker in KPM-patched tail")
        kpm_status = (
            f"OK (KP11 found at tail+0x{kp_idx:x}"
            + (f", +{file_size - args.raw_size} bytes)" if args.raw_size > 0 else ")")
        )

    print(
        "[+] verify_kernel_image PASSED:\n"
        f"    file_size  : {file_size} bytes (0x{file_size:x})\n"
        f"    image_size : {image_size} bytes (0x{image_size:x})\n"
        f"    entry      : +0x{branch_pc:x} (0x{insn:08x}) -> 0x{target:08x} (insn=0x{t_insn:08x})\n"
        f"    release    : {release}\n"
        f"    kpm        : {kpm_status}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
