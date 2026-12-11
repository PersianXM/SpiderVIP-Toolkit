#!/usr/bin/env python3
"""Build a static ARM memtester for the receiver (plan receiver-freeze 4.3).

Needs the Zig toolchain (tools/get_zig.py) and the memtester 4.7.1 source
(https://pyropus.ca./software/memtester/, GPL v2), unpacked under
build/memtester_src/. Writes build/memtester/memtester, which the Console
patch «آزمایش حافظهٔ رسیور» copies to /data/mem_test on the box.
"""

from __future__ import annotations

import hashlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "build" / "memtester_src" / "memtester-4.7.1"
OUT = ROOT / "build" / "memtester" / "memtester"
SRC_SHA256 = "e427de663f7bd22d1ebee8af12506a852c010bd4fcbca1e0e6b02972d298b5bb"  # memtester-4.7.1.tar.gz


def zig() -> str:
    hint = ROOT / "build" / "zig" / "zig_path.txt"
    if hint.exists():
        return hint.read_text(encoding="utf-8").strip()
    found = sorted((ROOT / "build" / "zig").glob("*/zig.exe"))
    if not found:
        sys.exit("Zig not found: run python tools/get_zig.py first")
    return str(found[-1])


def main() -> None:
    tarball = SRC.parent / "memtester-4.7.1.tar.gz"
    if tarball.exists() and hashlib.sha256(tarball.read_bytes()).hexdigest() != SRC_SHA256:
        sys.exit("memtester source archive does not match the expected sha256")
    if not (SRC / "memtester.c").exists():
        sys.exit(f"memtester source not found in {SRC}")
    OUT.parent.mkdir(parents=True, exist_ok=True)
    cmd = [zig(), "cc", "-target", "arm-linux-musleabihf", "-mcpu=cortex_a7", "-O2", "-static", "-s",
           "-DPOSIX", "-D_POSIX_C_SOURCE=200809L", "-D_FILE_OFFSET_BITS=64", "-DTEST_NARROW_WRITES",
           "-Wno-parentheses", "-o", str(OUT), str(SRC / "memtester.c"), str(SRC / "tests.c")]
    subprocess.run(cmd, check=True)
    data = OUT.read_bytes()
    # ELF, 32-bit, little endian, machine ARM (40).
    if not (data[:4] == b"\x7fELF" and data[4] == 1 and data[5] == 1 and int.from_bytes(data[18:20], "little") == 40):
        sys.exit("output is not a 32-bit ARM ELF")
    print(f"OK {OUT} {len(data)} bytes md5 {hashlib.md5(data).hexdigest()}")  # noqa: S324


if __name__ == "__main__":
    main()
