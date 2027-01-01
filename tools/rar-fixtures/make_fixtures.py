#!/usr/bin/env python3
"""Generate deterministic RAR4 and RAR5 test fixtures and manifest.json.

Requires RAR_BIN env var pointing to a RARLAB `rar` executable (6.x supports
both -ma4 and -ma5). The `rar` binary is NOT committed to the repository.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = (
    REPO_ROOT
    / "packages"
    / "host-android"
    / "android"
    / "app"
    / "src"
    / "test"
    / "resources"
    / "rar"
)
FIXED_MTIME = 1700000000


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def crc32_bytes(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def set_mtime_tree(root: Path) -> None:
    for dirpath, dirnames, filenames in os.walk(root):
        for fn in filenames:
            p = Path(dirpath) / fn
            if not p.is_symlink():
                os.utime(p, (FIXED_MTIME, FIXED_MTIME))
        for dn in dirnames:
            p = Path(dirpath) / dn
            if not p.is_symlink():
                os.utime(p, (FIXED_MTIME, FIXED_MTIME))
    os.utime(root, (FIXED_MTIME, FIXED_MTIME))


def make_pseudo_text(size: int, seed: int = 42) -> bytes:
    rng = random.Random(seed)
    words = [
        "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog",
        "archive", "stream", "block", "decode", "window", "symbol", "table",
        "entropy", "huffman", "context", "filter", "memory", "volume", "header",
        "checksum", "buffer", "offset", "length", "prefix", "suffix", "folder",
        "minifile", "android", "iphone", "format", "reader", "packet", "byte",
    ]
    out: list[str] = []
    total = 0
    sentence_len = 0
    while total < size:
        w = rng.choice(words)
        if sentence_len == 0:
            w = w.capitalize()
        out.append(w)
        total += len(w) + 1
        sentence_len += 1
        if sentence_len >= rng.randint(7, 14):
            out[-1] += ".\n" if rng.random() < 0.25 else ". "
            total += 1
            sentence_len = 0
        else:
            out[-1] += " "
    return "".join(out).encode("utf-8")[:size]


def make_x86_bin(size: int = 96 * 1024, seed: int = 7) -> bytes:
    rng = random.Random(seed)
    buf = bytearray(size)
    i = 0
    while i + 5 < size:
        r = rng.random()
        if r < 0.14:
            # E8 call rel32 or E9 jmp rel32 targeting nearby aligned offsets
            buf[i] = 0xE8 if rng.random() < 0.75 else 0xE9
            target = (rng.randint(0, max(1, (size // 16) - 1)) * 16)
            rel = (target - (i + 5)) & 0xFFFFFFFF
            struct.pack_into("<I", buf, i + 1, rel)
            i += 5
        else:
            buf[i] = rng.choice((0x55, 0x48, 0x89, 0xE5, 0x8B, 0x45, 0x00, 0x90, 0xC3, rng.randint(0, 255)))
            i += 1
    return bytes(buf)


def make_delta_bin(count: int = 32768) -> bytes:
    # Multi-channel 16-bit sawtooth table with smooth slopes
    buf = bytearray()
    for i in range(count):
        v = (i * 19) & 0xFFFF
        buf.extend(struct.pack("<H", v))
    return bytes(buf)


def make_bmp(width: int = 128, height: int = 128) -> bytes:
    row_bytes = (width * 3 + 3) & ~3
    pixel_size = row_bytes * height
    file_size = 54 + pixel_size
    header = struct.pack(
        "<2sIHHI", b"BM", file_size, 0, 0, 54
    ) + struct.pack(
        "<IiiHHIIiiII", 40, width, height, 1, 24, 0, pixel_size, 2835, 2835, 0, 0
    )
    pixels = bytearray()
    for y in range(height):
        row = bytearray(row_bytes)
        for x in range(width):
            b = (x * 2 + y) & 0xFF
            g = (x + y * 2) & 0xFF
            r = ((x ^ y) * 3) & 0xFF
            row[x * 3 + 0] = b
            row[x * 3 + 1] = g
            row[x * 3 + 2] = r
        pixels.extend(row)
    return header + bytes(pixels)


def make_wav(samples: int = 24000, rate: int = 16000) -> bytes:
    data = bytearray()
    for i in range(samples):
        val = int(20000.0 * math.sin(2.0 * math.pi * 440.0 * i / rate))
        data.extend(struct.pack("<h", val))
    subchunk2 = len(data)
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF", 36 + subchunk2, b"WAVE",
        b"fmt ", 16, 1, 1, rate, rate * 2, 2, 16,
        b"data", subchunk2,
    )
    return header + bytes(data)


def build_source_tree(src: Path) -> None:
    (src / "docs").mkdir(parents=True)
    (src / "emptydir").mkdir(parents=True)
    (src / "nested" / "a" / "b").mkdir(parents=True)
    (src / "text").mkdir(parents=True)
    (src / "bin").mkdir(parents=True)
    (src / "img").mkdir(parents=True)
    (src / "audio").mkdir(parents=True)

    (src / "docs" / "readme.txt").write_bytes(
        b"MiniFile RAR extraction test fixture.\nLine 2: ASCII & symbols !@#$%^&*()\n" * 6
    )
    (src / "docs" / "中文名称.txt").write_text(
        "你好，世界！这是 RAR 中文文件名解压测试。\n" * 4, encoding="utf-8"
    )
    (src / "empty.txt").write_bytes(b"")
    (src / "nested" / "a" / "b" / "c.txt").write_bytes(
        b"deeply nested content " * 40
    )
    # Use ~240 KB highly readable pseudo-text so PPMd + solid window wrap-around
    # (md64k / md128k) are both thoroughly exercised while keeping fixtures compact.
    (src / "text" / "big.txt").write_bytes(make_pseudo_text(240 * 1024, seed=42))
    (src / "text" / "second.txt").write_bytes(make_pseudo_text(160 * 1024, seed=99))
    (src / "bin" / "x86.bin").write_bytes(make_x86_bin(96 * 1024, seed=7))
    (src / "bin" / "delta.bin").write_bytes(make_delta_bin(32768))
    (src / "img" / "rgb.bmp").write_bytes(make_bmp(128, 128))
    (src / "audio" / "tone.wav").write_bytes(make_wav(24000))
    set_mtime_tree(src)


def collect_expected(src: Path, rel_paths: list[str], include_symlink: bool = False) -> list[dict]:
    entries: list[dict] = []
    seen_dirs: set[str] = set()

    def add_path(p: Path) -> None:
        rel = p.relative_to(src).as_posix()
        if p.is_symlink():
            if include_symlink:
                entries.append({
                    "name": rel,
                    "isDirectory": False,
                    "isSymlink": True,
                    "size": 0,
                })
            return
        if p.is_dir():
            if rel not in seen_dirs:
                seen_dirs.add(rel)
                entries.append({
                    "name": rel,
                    "isDirectory": True,
                    "isSymlink": False,
                    "size": 0,
                })
            for child in sorted(p.iterdir(), key=lambda c: c.name):
                add_path(child)
        else:
            data = p.read_bytes()
            entries.append({
                "name": rel,
                "isDirectory": False,
                "isSymlink": False,
                "size": len(data),
                "sha256": sha256_bytes(data),
                "crc32": crc32_bytes(data),
            })

    for rp in rel_paths:
        add_path(src / rp)
    return entries


def run_rar(rar_bin: str, args: list[str], cwd: Path) -> None:
    cmd = [rar_bin, "a", "-r", "-y", "-idq", *args]
    res = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"rar failed: {' '.join(cmd)}\nstdout: {res.stdout}\nstderr: {res.stderr}")


def find_corrupt_offset_rar5(data: bytes) -> int:
    # Walk RAR5 blocks to find the first FILE block with dataSize >= 200 and flip a byte mid-data.
    def read_vint(buf: bytes, pos: int) -> tuple[int, int]:
        val = 0
        shift = 0
        while pos < len(buf):
            b = buf[pos]
            pos += 1
            val |= (b & 0x7F) << shift
            if (b & 0x80) == 0:
                return val, pos
            shift += 7
        raise ValueError("Truncated vint")

    pos = 8  # signature
    while pos + 5 < len(data):
        pos += 4  # header CRC32
        hdr_size, pos = read_vint(data, pos)
        hdr_start = pos
        hdr_type, p = read_vint(data, pos)
        hdr_flags, p = read_vint(data, p)
        extra_size = 0
        data_size = 0
        if hdr_flags & 0x0001:
            extra_size, p = read_vint(data, p)
        if hdr_flags & 0x0002:
            data_size, p = read_vint(data, p)
        data_start = hdr_start + hdr_size
        if hdr_type == 2 and data_size >= 200:
            return data_start + data_size // 2
        pos = data_start + data_size
    raise RuntimeError("Could not find a suitable RAR5 file data block to corrupt")


def main() -> int:
    rar_bin = os.environ.get("RAR_BIN")
    if not rar_bin or not Path(rar_bin).is_file():
        print("Error: set RAR_BIN to the path of a RARLAB `rar` executable", file=sys.stderr)
        return 2

    if FIXTURES_DIR.exists():
        shutil.rmtree(FIXTURES_DIR)
    FIXTURES_DIR.mkdir(parents=True)

    manifest: dict[str, dict] = {"fixtures": {}}

    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "src"
        build_source_tree(src)

        basic_items = ["docs", "empty.txt", "emptydir", "nested"]
        text_items = ["docs", "text"]
        solid_items = ["docs", "empty.txt", "emptydir", "nested", "text/big.txt", "text/second.txt"]

        def add_fixture(name: str, extra_args: list[str], items: list[str], *,
                        expect_error: str | None = None,
                        volume_prefix: str | None = None,
                        include_symlink: bool = False,
                        cwd: Path = src) -> None:
            archive_path = FIXTURES_DIR / name
            run_rar(rar_bin, [*extra_args, str(archive_path), *items], cwd=cwd)
            if volume_prefix:
                vols = sorted(p.name for p in FIXTURES_DIR.iterdir() if p.name.startswith(volume_prefix))
                entry: dict = {"volumes": vols}
            else:
                entry = {"volumes": [name]}
            if expect_error:
                entry["expectError"] = expect_error
            else:
                entry["entries"] = collect_expected(cwd, items, include_symlink=include_symlink)
            manifest["fixtures"][name] = entry

        # RAR4 fixtures
        add_fixture("rar4_store.rar", ["-ma4", "-m0"], basic_items)
        add_fixture("rar4_normal.rar", ["-ma4", "-m3"], [*basic_items, "text/big.txt"])
        add_fixture("rar4_solid_best.rar", ["-ma4", "-m5", "-s", "-md64k"], solid_items)
        add_fixture("rar4_ppmd.rar", ["-ma4", "-m5", "-mct+", "-md1m"], text_items)
        add_fixture("rar4_filter_e8.rar", ["-ma4", "-m3", "-mcE+"], ["bin/x86.bin"])
        add_fixture("rar4_filter_delta.rar", ["-ma4", "-m3", "-mcD+"], ["bin/delta.bin"])
        add_fixture("rar4_filter_rgb.rar", ["-ma4", "-m3", "-mcC+"], ["img/rgb.bmp"])
        add_fixture("rar4_filter_audio.rar", ["-ma4", "-m3", "-mcA+"], ["audio/tone.wav"])

        # Multi-volume RAR4 (new & old naming) — use text/big.txt + bin/x86.bin so multiple volumes are produced
        vol_items = ["docs", "text/big.txt", "bin/x86.bin"]
        run_rar(rar_bin, ["-ma4", "-m3", "-v40k", str(FIXTURES_DIR / "rar4_vol_new.rar"), *vol_items], cwd=src)
        new_vols = sorted(p.name for p in FIXTURES_DIR.iterdir() if p.name.startswith("rar4_vol_new.part"))
        assert len(new_vols) >= 2, f"Expected multiple rar4_vol_new volumes, got {new_vols}"
        manifest["fixtures"][new_vols[0]] = {
            "volumes": new_vols,
            "entries": collect_expected(src, vol_items),
        }

        run_rar(rar_bin, ["-ma4", "-m3", "-v40k", "-vn", str(FIXTURES_DIR / "rar4_vol_old.rar"), *vol_items], cwd=src)
        old_vols = sorted(p.name for p in FIXTURES_DIR.iterdir() if p.name.startswith("rar4_vol_old."))
        assert len(old_vols) >= 2, f"Expected multiple rar4_vol_old volumes, got {old_vols}"
        manifest["fixtures"]["rar4_vol_old.rar"] = {
            "volumes": old_vols,
            "entries": collect_expected(src, vol_items),
        }

        # Encrypted RAR4
        add_fixture("rar4_enc_file.rar", ["-ma4", "-m3", "-ptest"], basic_items, expect_error="encrypted")
        add_fixture("rar4_enc_headers.rar", ["-ma4", "-m3", "-hptest"], basic_items, expect_error="encrypted")

        # RAR5 fixtures
        add_fixture("rar5_store.rar", ["-ma5", "-m0"], basic_items)
        add_fixture("rar5_normal.rar", ["-ma5", "-m3"], [*basic_items, "text/big.txt"])
        add_fixture("rar5_solid_best.rar", ["-ma5", "-m5", "-s", "-md128k"], solid_items)
        add_fixture("rar5_filters.rar", ["-ma5", "-m3", "-mcE+", "-mcD+"], ["bin/x86.bin", "bin/delta.bin"])
        add_fixture("rar5_blake2.rar", ["-ma5", "-m3", "-htb"], basic_items)

        # Symlink fixture (separate root so other fixtures don't include it)
        sym_root = Path(tmp) / "sym"
        sym_root.mkdir()
        (sym_root / "target.txt").write_bytes(b"real file target\n")
        os.symlink("target.txt", sym_root / "link.txt")
        os.utime(sym_root / "target.txt", (FIXED_MTIME, FIXED_MTIME))
        add_fixture("rar5_symlink.rar", ["-ma5", "-m3", "-ol"], ["target.txt", "link.txt"],
                    include_symlink=True, cwd=sym_root)

        # Multi-volume RAR5
        run_rar(rar_bin, ["-ma5", "-m3", "-v40k", str(FIXTURES_DIR / "rar5_vol.rar"), *vol_items], cwd=src)
        r5_vols = sorted(p.name for p in FIXTURES_DIR.iterdir() if p.name.startswith("rar5_vol.part"))
        assert len(r5_vols) >= 2, f"Expected multiple rar5_vol volumes, got {r5_vols}"
        manifest["fixtures"][r5_vols[0]] = {
            "volumes": r5_vols,
            "entries": collect_expected(src, vol_items),
        }

        # Encrypted RAR5
        add_fixture("rar5_enc_file.rar", ["-ma5", "-m3", "-ptest"], basic_items, expect_error="encrypted")
        add_fixture("rar5_enc_headers.rar", ["-ma5", "-m3", "-hptest"], basic_items, expect_error="encrypted")

        # Corrupt CRC RAR5 (single byte flipped in middle of packed data)
        raw_r5 = bytearray((FIXTURES_DIR / "rar5_normal.rar").read_bytes())
        off = find_corrupt_offset_rar5(bytes(raw_r5))
        raw_r5[off] ^= 0xFF
        (FIXTURES_DIR / "rar5_corrupt_crc.rar").write_bytes(bytes(raw_r5))
        manifest["fixtures"]["rar5_corrupt_crc.rar"] = {
            "volumes": ["rar5_corrupt_crc.rar"],
            "expectError": "crc",
        }

    manifest_path = FIXTURES_DIR / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    total_bytes = sum(p.stat().st_size for p in FIXTURES_DIR.iterdir() if p.is_file())
    print(f"Generated {len(manifest['fixtures'])} fixtures in {FIXTURES_DIR} ({total_bytes / 1024:.1f} KiB total)")
    for p in sorted(FIXTURES_DIR.iterdir()):
        print(f"  {p.name:30s} {p.stat().st_size:8d} B")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
