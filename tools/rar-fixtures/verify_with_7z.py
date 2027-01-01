#!/usr/bin/env python3
"""Verify generated RAR fixtures against 7z or UNRAR_BIN as reference oracle."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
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


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    h.update(path.read_bytes())
    return h.hexdigest()


def build_extract_cmd(tool: str, archive_path: Path, out_dir: Path, password: str | None = None) -> list[str]:
    if "unrar" in Path(tool).name.lower():
        pw_flag = f"-p{password}" if password else "-p-"
        return [tool, "x", "-y", "-idq", pw_flag, str(archive_path), f"{out_dir}/"]
    pw_flag = f"-p{password}" if password else "-p"
    return [tool, "x", "-y", pw_flag, f"-o{out_dir}", str(archive_path)]


def main() -> int:
    tool = os.environ.get("UNRAR_BIN") or shutil.which("unrar") or shutil.which("7z")
    if not tool:
        print("Error: no unrar or 7z found", file=sys.stderr)
        return 2
    print(f"Using oracle: {tool}")
    manifest = json.loads((FIXTURES_DIR / "manifest.json").read_text(encoding="utf-8"))
    failures = 0
    checked = 0
    for name, info in sorted(manifest["fixtures"].items()):
        expect_error = info.get("expectError")
        archive_path = FIXTURES_DIR / name
        if expect_error:
            if expect_error == "crc":
                with tempfile.TemporaryDirectory() as tmp:
                    res = subprocess.run(
                        build_extract_cmd(tool, archive_path, Path(tmp)),
                        capture_output=True, text=True,
                    )
                    if res.returncode == 0:
                        print(f"FAIL {name}: expected CRC error, got exit 0")
                        failures += 1
                    else:
                        print(f"OK   {name}: rejected as expected (exit {res.returncode})")
                        checked += 1
            elif expect_error == "encrypted":
                with tempfile.TemporaryDirectory() as tmp:
                    res = subprocess.run(
                        build_extract_cmd(tool, archive_path, Path(tmp), password="wrongpass"),
                        capture_output=True, text=True,
                    )
                    if res.returncode == 0:
                        print(f"FAIL {name}: expected encrypted failure with wrong password")
                        failures += 1
                    else:
                        print(f"OK   {name}: encrypted rejected as expected")
                        checked += 1
            continue

        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp)
            res = subprocess.run(
                build_extract_cmd(tool, archive_path, out_dir),
                capture_output=True, text=True,
            )
            if res.returncode != 0:
                print(f"FAIL {name}: {tool} exit {res.returncode}\n{res.stdout}\n{res.stderr}")
                failures += 1
                continue

            for e in info["entries"]:
                target = out_dir / e["name"]
                if e.get("isSymlink"):
                    if not target.is_symlink():
                        print(f"FAIL {name}: expected symlink {e['name']}")
                        failures += 1
                        break
                    continue
                if e["isDirectory"]:
                    if not target.is_dir():
                        print(f"FAIL {name}: missing dir {e['name']}")
                        failures += 1
                        break
                else:
                    if not target.is_file():
                        print(f"FAIL {name}: missing file {e['name']}")
                        failures += 1
                        break
                    actual_size = target.stat().st_size
                    if actual_size != e["size"]:
                        print(f"FAIL {name}:{e['name']} size {actual_size} != {e['size']}")
                        failures += 1
                        break
                    actual_sha = sha256_file(target)
                    if actual_sha != e["sha256"]:
                        print(f"FAIL {name}:{e['name']} sha256 {actual_sha} != {e['sha256']}")
                        failures += 1
                        break
            else:
                print(f"OK   {name}: {len(info['entries'])} entries match manifest")
                checked += 1

    print(f"\nVerified {checked} fixtures, {failures} failures.")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
