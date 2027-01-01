#!/usr/bin/env python3
"""Collect the shared-library closure of an AppDir into usr/lib.

Every ELF file already present in the AppDir is a seed.  For each seed we ask
ldd (with the AppDir's own library directories first on LD_LIBRARY_PATH) which
shared objects it needs, copy the ones the host does not have to provide into
AppDir/usr/lib, and repeat for the copies.  The result is checked once more so
that no non-excluded dependency still resolves outside the AppDir.

Libraries that must come from the host are skipped explicitly: glibc itself,
GPU/user-mode drivers, and the libraries that have to match a running audio or
display server.  A few libraries that CEF dlopen()s by name (the NSS crypto
modules) are copied explicitly because ldd cannot see them.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path


# Never bundle these: glibc, the dynamic loader, and the NSS resolver modules
# that have to match the host glibc.
GLIBC_HOST = {
    "ld-linux.so.2",
    "ld-linux-x86-64.so.2",
    "ld-linux-aarch64.so.1",
    "ld-linux-armhf.so.3",
    "ld-linux.so.3",
    "libanl.so.1",
    "libBrokenLocale.so.1",
    "libc.so.6",
    "libcidn.so.1",
    "libdl.so.2",
    "libm.so.6",
    "libmvec.so.1",
    "libnss_compat.so.2",
    "libnss_db.so.2",
    "libnss_dns.so.2",
    "libnss_files.so.2",
    "libnss_hesiod.so.2",
    "libnss_nis.so.2",
    "libnss_nisplus.so.2",
    "libpthread.so.0",
    "libresolv.so.2",
    "librt.so.1",
    "libthread_db.so.1",
    "libutil.so.1",
}

# Graphics/user-mode driver stack.  These must match the host kernel and the
# installed GPU driver, so an AppImage must not carry them.
DRIVER_HOST_GLOBS = (
    "libGL.so.*",
    "libEGL.so.*",
    "libGLESv1_CM.so.*",
    "libGLESv2.so.*",
    "libGLdispatch.so.*",
    "libGLX.so.*",
    "libGLX_*.so.*",
    "libOpenGL.so.*",
    "libOpenCL.so.*",
    "libdrm.so.*",
    "libdrm_*.so.*",
    "libglapi.so.*",
    "libgbm.so.*",
    "libvulkan.so.*",
    "libvulkan_*.so.*",
    "libcuda.so.*",
    "libcuda_*.so.*",
    "libnvidia-*.so.*",
    "libva.so.*",
    "libva-*.so.*",
    "libvdpau.so.*",
    "libLLVM*.so.*",
    # Audio/video servers: the client libraries must match the running server
    # or the kernel's plugin directory.
    "libasound.so.*",
    "libjack.so.*",
    "libpipewire-*.so.*",
    "libspa-*.so.*",
    # USB device access is tied to the host's udev rules and running session.
    "libusb-1.0.so.*",
)

# ldd cannot see these because CEF dlopen()s them by name from its own NSS
# build.  Missing ones are simply ignored (NSS versions differ between hosts).
DLOPEN_LIBS = (
    "libnssckbi.so",
    "libsoftokn3.so",
    "libfreebl3.so",
    "libfreeblpriv3.so",
    "libnsssysinit.so",
    "libssl3.so",
    "libplc4.so",
    "libplds4.so",
    "libnspr4.so",
)

HOST_LIB_DIRS = (
    "/usr/lib",
    "/usr/lib64",
    "/lib",
    "/lib64",
    "/usr/lib/x86_64-linux-gnu",
    "/lib/x86_64-linux-gnu",
    "/usr/lib/aarch64-linux-gnu",
    "/lib/aarch64-linux-gnu",
    # Some distributions keep the NSS modules (libnssckbi.so, libsoftokn3.so,
    # ...) in an nss/ subdirectory on the library path.
    "/usr/lib/x86_64-linux-gnu/nss",
    "/lib/x86_64-linux-gnu/nss",
    "/usr/lib64/nss",
    "/lib64/nss",
    "/usr/lib/nss",
    "/lib/nss",
    "/usr/lib/aarch64-linux-gnu/nss",
    "/lib/aarch64-linux-gnu/nss",
)


def is_host_provided(name: str) -> bool:
    if name in GLIBC_HOST:
        return True
    return any(fnmatch.fnmatchcase(name, pattern) for pattern in DRIVER_HOST_GLOBS)


def is_elf(path: Path) -> bool:
    try:
        with path.open("rb") as fh:
            return fh.read(4) == b"\x7fELF"
    except OSError:
        return False


def appdir_elfs(appdir: Path):
    """Yield real ELF files under appdir, without following symlinks."""
    for root, dirs, files in os.walk(appdir, followlinks=False):
        for name in files:
            path = Path(root) / name
            if path.is_symlink():
                continue
            if is_elf(path):
                yield path


def ldd_deps(path: Path, library_path: str):
    """Return (deps, missing) where deps is [(soname, resolved_path), ...]."""
    env = os.environ.copy()
    env.pop("LD_PRELOAD", None)
    env["LD_LIBRARY_PATH"] = library_path
    proc = subprocess.run(
        ["ldd", str(path)],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
    )
    deps = []
    missing = []
    for raw in proc.stdout.splitlines():
        line = raw.strip()
        match = re.match(r"^(\S+)\s+=>\s+not found$", line)
        if match:
            missing.append(match.group(1))
            continue
        match = re.match(r"^(\S+)\s+=>\s+(\S+)\s+\(0x[0-9a-fA-F]+\)$", line)
        if match:
            # ldd prints the loader itself as "/lib64/ld-linux-... => ...".
            deps.append((os.path.basename(match.group(1)), match.group(2)))
            continue
        match = re.match(r"^(/\S+)\s+\(0x[0-9a-fA-F]+\)$", line)
        if match:
            deps.append((os.path.basename(match.group(1)), match.group(1)))
    return deps, missing


def find_host_library(name: str):
    for directory in HOST_LIB_DIRS:
        candidate = Path(directory) / name
        if candidate.is_file():
            return candidate
    return None


def same_file(a: Path, b: Path) -> bool:
    if a.stat().st_size != b.stat().st_size:
        return False
    digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
    return digest(a) == digest(b)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--appdir", required=True, type=Path)
    parser.add_argument("--manifest", type=Path, help="write the resolved library list here")
    args = parser.parse_args()

    appdir = args.appdir.resolve()
    libdir = appdir / "usr" / "lib"
    approot = appdir / "usr" / "opt" / "netease" / "netease-cloud-music"
    if not approot.is_dir():
        print(f"error: application tree not found: {approot}", file=sys.stderr)
        return 1
    libdir.mkdir(parents=True, exist_ok=True)

    search_dirs = [
        libdir,
        approot / "lib",
        approot / "lib" / "qcef",
    ]
    library_path = ":".join(str(directory) for directory in search_dirs)

    copied = {}       # install name -> source path
    host_provided = set()
    conflicts = []
    unresolved = []   # (seed, dependency)
    queue = list(appdir_elfs(appdir))
    seen = set()

    def enqueue(path: Path):
        key = str(path)
        if key not in seen:
            seen.add(key)
            queue.append(path)

    # These are dlopen()ed by CEF, so seed them explicitly.
    for name in DLOPEN_LIBS:
        source = find_host_library(name)
        if source is None:
            continue
        target = libdir / name
        if target.exists():
            continue
        shutil.copyfile(source, target)
        os.chmod(target, 0o755)
        copied[name] = source
        enqueue(target)

    while queue:
        seed = queue.pop()
        deps, missing = ldd_deps(seed, library_path)
        for name in missing:
            if is_host_provided(name):
                host_provided.add(name)
            else:
                unresolved.append((seed, name))
        for name, resolved in deps:
            if is_host_provided(name):
                host_provided.add(name)
                continue
            resolved_path = Path(resolved)
            try:
                inside = resolved_path.resolve().is_relative_to(appdir)
            except OSError:
                inside = False
            if inside:
                continue
            if not resolved_path.is_file():
                unresolved.append((seed, name))
                continue
            target = libdir / name
            if target.exists():
                if not same_file(target, resolved_path):
                    conflicts.append((name, str(resolved_path), str(target)))
                continue
            shutil.copyfile(resolved_path, target)
            os.chmod(target, 0o755)
            copied[name] = resolved_path
            enqueue(target)

    # Verify that every non-host dependency now resolves inside the AppDir.
    leaks = []
    for seed in appdir_elfs(appdir):
        deps, missing = ldd_deps(seed, library_path)
        for name in missing:
            if not is_host_provided(name):
                unresolved.append((seed, name))
        for name, resolved in deps:
            if is_host_provided(name):
                continue
            try:
                inside = Path(resolved).resolve().is_relative_to(appdir)
            except OSError:
                inside = False
            if not inside:
                leaks.append((seed, name, resolved))

    if args.manifest:
        with args.manifest.open("w", encoding="utf-8") as fh:
            fh.write("# libraries copied into AppDir/usr/lib\n")
            for name in sorted(copied):
                fh.write(f"{name} <- {copied[name]}\n")
            fh.write("\n# left to the host (glibc / GPU driver / audio server ABI)\n")
            for name in sorted(host_provided):
                fh.write(f"{name}\n")
            if unresolved:
                fh.write("\n# unresolved\n")
                for seed, name in unresolved:
                    fh.write(f"{name} needed by {seed}\n")
            if leaks:
                fh.write("\n# non-host dependencies still resolving outside AppDir\n")
                for seed, name, resolved in leaks:
                    fh.write(f"{name} needed by {seed} resolves to {resolved}\n")

    copied_bytes = sum((libdir / name).stat().st_size for name in copied)
    print(
        f"runtime deps: copied {len(copied)} libraries ({copied_bytes / 1048576:.1f} MiB), "
        f"host-provided {len(host_provided)}"
    )
    for name, source, existing in conflicts:
        print(
            f"warning: {name}: {source} differs from already bundled {existing}",
            file=sys.stderr,
        )
    if unresolved:
        for seed, name in unresolved:
            print(f"error: unresolved dependency {name} (seed: {seed})", file=sys.stderr)
        return 1
    if leaks:
        for seed, name, resolved in leaks:
            print(
                f"error: {name} (seed: {seed}) still resolves outside the AppDir: {resolved}",
                file=sys.stderr,
            )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
