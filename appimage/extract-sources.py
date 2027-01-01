#!/usr/bin/env python3
"""Extract the source archives used by build-appimage.sh.

Only the Python standard library is used.  This deliberately avoids depending
on ar/bsdtar/unzip being installed.  All destinations are inside the build
script's temporary directory.
"""

from __future__ import annotations

import argparse
import io
import shutil
import tarfile
import tempfile
import zipfile
from pathlib import Path


def safe_extract_tar(tf: tarfile.TarFile, dest: Path) -> None:
    # The filter argument exists since Python 3.11.4.  Use it when available.
    try:
        tf.extractall(dest, filter="data")
    except TypeError:
        tf.extractall(dest)


def _move_contents(src: Path, dest: Path) -> None:
    """Move the contents of src into dest, dropping a single top directory."""
    entries = list(src.iterdir())
    if len(entries) == 1 and entries[0].is_dir():
        # A normal release tarball/zip has one top-level directory.
        entries = list(entries[0].iterdir())

    dest.mkdir(parents=True, exist_ok=True)
    for entry in entries:
        target = dest / entry.name
        if target.is_dir() and not target.is_symlink():
            shutil.rmtree(target)
        elif target.exists() or target.is_symlink():
            target.unlink()
        shutil.move(str(entry), str(target))


def extract_tar_flat(archive: Path, dest: Path, work: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="tar-", dir=work) as tmp:
        tmp_path = Path(tmp)
        with tarfile.open(archive, "r:*") as tf:
            safe_extract_tar(tf, tmp_path)
        _move_contents(tmp_path, dest)


def extract_zip_flat(archive: Path, dest: Path, work: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="zip-", dir=work) as tmp:
        tmp_path = Path(tmp)
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(tmp_path)
        _move_contents(tmp_path, dest)


def extract_deb(deb: Path, dest: Path, work: Path) -> None:
    """Extract the data.tar.* member of a Debian ar archive."""
    dest.mkdir(parents=True, exist_ok=True)
    with deb.open("rb") as fh:
        if fh.read(8) != b"!<arch>\n":
            raise ValueError(f"not a Debian ar archive: {deb}")
        found = False
        while True:
            header = fh.read(60)
            if not header:
                break
            if len(header) < 60:
                raise ValueError(f"truncated ar header in {deb}")
            name = header[:16].decode("ascii", "replace").strip().rstrip("/")
            try:
                size = int(header[48:58].decode("ascii").strip())
            except ValueError as exc:
                raise ValueError(f"bad ar member size in {deb}") from exc
            data = fh.read(size)
            if size % 2:
                fh.read(1)
            if name.startswith("data.tar"):
                member = io.BytesIO(data)
                with tarfile.open(fileobj=member, mode="r:*") as tf:
                    safe_extract_tar(tf, dest)
                found = True
                break
        if not found:
            raise ValueError(f"no data.tar.* member in {deb}")


def remove_path(path: Path) -> None:
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    elif path.exists() or path.is_symlink():
        path.unlink()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", required=True, type=Path)
    parser.add_argument("--deb", required=True, type=Path)
    parser.add_argument("--deb-dest", required=True, type=Path)
    parser.add_argument("--qcef", required=True, type=Path)
    parser.add_argument("--qcef-dest", required=True, type=Path)
    parser.add_argument("--cef", required=True, type=Path)
    parser.add_argument("--taglib", required=True, type=Path)
    parser.add_argument("--taglib-dest", required=True, type=Path)
    args = parser.parse_args()

    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=True)

    for path in (args.deb, args.qcef, args.cef, args.taglib):
        if not path.is_file():
            raise SystemExit(f"error: source archive not found: {path}")

    for dest in (args.deb_dest, args.qcef_dest, args.taglib_dest):
        remove_path(dest)

    print(f"extracting {args.deb.name} -> {args.deb_dest}")
    extract_deb(args.deb, args.deb_dest, work)

    print(f"extracting {args.qcef.name} -> {args.qcef_dest}")
    extract_tar_flat(args.qcef, args.qcef_dest, work)

    cef_dest = args.qcef_dest / "cef"
    remove_path(cef_dest)
    print(f"extracting {args.cef.name} -> {cef_dest}")
    extract_zip_flat(args.cef, cef_dest, work)

    print(f"extracting {args.taglib.name} -> {args.taglib_dest}")
    extract_tar_flat(args.taglib, args.taglib_dest, work)

    required = (
        args.deb_dest / "usr" / "bin" / "netease-cloud-music",
        args.qcef_dest / "src" / "CMakeLists.txt",
        args.qcef_dest / "cef" / "cmake" / "cef_variables.cmake",
        args.taglib_dest / "CMakeLists.txt",
    )
    for path in required:
        if not path.is_file():
            raise SystemExit(f"error: archive layout is not as expected; missing {path}")

    print("source archives extracted")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
