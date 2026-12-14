#!/usr/bin/env python3
"""Package the static AVR toolchain (dist/) for the Android app.

Produces, under toolchain/avr/dist/android/:

  jniLibs/arm64-v8a/libtc_<tool>.so   executables (Android only executes files from the
                                      native library directory, and only lib*.so names)
  assets/toolchain/<id>.zip           data tree: pruned sysroot + ArduinoCore-avr
  assets/toolchain/manifest.json      versions, SHA-256 of the zip and of every executable

The sysroot is pruned to what the four supported MCUs need (ATmega328P, ATmega32U4,
ATmega2560, ATmega4809): their device specs, crt and device libraries, avr-libc for
their multilibs (avr5, avr6, avrxmega3, default ABI only) and their I/O headers.

The zip is deterministic (sorted entries, fixed timestamps), so the same inputs give
the same bytes and the same id.

Usage: python3 toolchain/avr/package_android.py [--core <ArduinoCore-avr tarball>]
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import re
import shutil
import sys
import tarfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / "toolchain/avr/dist"
DEFAULT_CORE = ROOT / "resources/03-arduino-official/AVR-toolchain/ArduinoCore-avr-1.8.8.tar.gz"

# Tool name on the device -> where GCC expects it inside the toolchain root.
EXECUTABLES = {
    "avr-gcc": ["bin/avr-gcc"],
    "avr-g++": ["bin/avr-g++"],
    "cc1": ["libexec/gcc/avr/{gcc}/cc1"],
    "cc1plus": ["libexec/gcc/avr/{gcc}/cc1plus"],
    "collect2": ["libexec/gcc/avr/{gcc}/collect2"],
    "avr-as": ["bin/avr-as", "avr/bin/as"],
    "avr-ld": ["bin/avr-ld", "avr/bin/ld"],
    "avr-ar": ["bin/avr-ar", "avr/bin/ar"],
    "avr-objcopy": ["bin/avr-objcopy", "avr/bin/objcopy"],
    "avr-objdump": ["bin/avr-objdump", "avr/bin/objdump"],
    "avr-nm": ["bin/avr-nm", "avr/bin/nm"],
    "avr-size": ["bin/avr-size"],
    "avr-addr2line": ["bin/avr-addr2line"],
    "hello-static": ["bin/hello-static"],
}

MCUS = {
    # mcu: (multilib, io.h macro)
    "atmega328p": ("avr5", "__AVR_ATmega328P__"),
    "atmega32u4": ("avr5", "__AVR_ATmega32U4__"),
    "atmega2560": ("avr6", "__AVR_ATmega2560__"),
    "atmega4809": ("avrxmega3", "__AVR_ATmega4809__"),
}
LIBC_ARCHIVES = ["libc.a", "libm.a", "libprintf_flt.a", "libprintf_min.a", "libscanf_flt.a", "libscanf_min.a"]
CORE_KEEP = ["boards.txt", "platform.txt", "programmers.txt", "cores", "variants", "libraries",
             "bootloaders/optiboot", "README.md"]
FIXED_TIME = (1980, 1, 1, 0, 0, 0)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def io_headers(include_avr: Path) -> set[str]:
    """io*.h headers reachable from avr/io.h for the supported MCUs."""
    io_h = (include_avr / "io.h").read_text()
    keep: set[str] = set()
    for _, (_, macro) in MCUS.items():
        m = re.search(r"defined\s*\(\s*" + re.escape(macro) + r"\s*\)[^\n]*\n#\s*include\s*<avr/([^>]+)>", io_h)
        if not m:
            sys.exit(f"io.h has no include for {macro}")
        keep.add(m.group(1))
    # Close over #include <avr/...> inside the kept headers.
    todo = list(keep)
    while todo:
        name = todo.pop()
        text = (include_avr / name).read_text(errors="replace")
        for inc in re.findall(r"#\s*include\s*<avr/([^>]+)>", text):
            if inc not in keep and (include_avr / inc).is_file():
                keep.add(inc)
                todo.append(inc)
    return keep


def sysroot_files(sysroot: Path, gcc: str) -> dict[str, Path]:
    """Map of zip path -> source file for the pruned sysroot."""
    files: dict[str, Path] = {}

    def add(rel: str):
        src = sysroot / rel
        if not src.is_file():
            sys.exit(f"missing in sysroot: {rel}")
        files[rel] = src

    def add_tree(rel: str, skip=lambda p: False):
        for p in sorted((sysroot / rel).rglob("*")):
            if p.is_file() and not skip(p):
                files[str(p.relative_to(sysroot))] = p

    gcc_lib = f"lib/gcc/avr/{gcc}"
    add_tree(f"{gcc_lib}/include")
    add_tree(f"{gcc_lib}/include-fixed")
    multilibs = sorted({ml for ml, _ in MCUS.values()})
    for ml in multilibs:
        add(f"{gcc_lib}/{ml}/libgcc.a")
        for a in LIBC_ARCHIVES:
            add(f"avr/lib/{ml}/{a}")
    # Core-architecture specs: the driver loads specs-avr2 when no -mmcu is given
    # (avr-gcc --version, -print-* queries).
    for arch in ["avr2"] + multilibs:
        add(f"{gcc_lib}/device-specs/specs-{arch}")
    for mcu, (ml, _) in MCUS.items():
        add(f"{gcc_lib}/device-specs/specs-{mcu}")
        add(f"avr/lib/{ml}/crt{mcu}.o")
        add(f"avr/lib/{ml}/lib{mcu}.a")
    # No ldscripts/: build.sh compiles every AVR emulation's scripts into ld.
    # avr-libc headers: everything except other devices' I/O headers.
    include_avr = sysroot / "avr/include/avr"
    keep_io = io_headers(include_avr)
    add_tree("avr/include", skip=lambda p: p.parent == include_avr and p.name.startswith("io")
             and p.name != "io.h" and p.name not in keep_io)
    return files


def core_files(tarball: Path) -> dict[str, bytes]:
    out: dict[str, bytes] = {}
    with tarfile.open(tarball) as tar:
        for member in tar.getmembers():
            if not member.isfile():
                continue
            parts = Path(member.name).parts
            if len(parts) < 2:
                continue
            rel = "/".join(parts[1:])
            if not any(rel == k or rel.startswith(k + "/") for k in CORE_KEEP):
                continue
            if ".." in parts or member.name.startswith("/"):
                sys.exit(f"unsafe path in core tarball: {member.name}")
            out["hardware/arduino/avr/" + rel] = tar.extractfile(member).read()
    return out


def write_zip(entries: dict[str, bytes], target: Path) -> None:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for name in sorted(entries):
            info = zipfile.ZipInfo(name, date_time=FIXED_TIME)
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, entries[name], compresslevel=9)
    target.write_bytes(buf.getvalue())


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--core", type=Path, default=DEFAULT_CORE, help="ArduinoCore-avr release tarball")
    ap.add_argument("--out", type=Path, default=DIST / "android")
    args = ap.parse_args()

    manifest_in = json.loads((DIST / "toolchain-manifest.json").read_text())
    gcc = manifest_in["gcc"]
    core_version = re.search(r"(\d+\.\d+\.\d+)", args.core.name).group(1)

    entries: dict[str, bytes] = {}
    for rel, src in sysroot_files(DIST / "sysroot", gcc).items():
        entries[rel] = src.read_bytes()
    sysroot_count = len(entries)
    entries.update(core_files(args.core))
    if not any(k.startswith("hardware/arduino/avr/cores/arduino/") for k in entries):
        sys.exit("ArduinoCore-avr tarball has no cores/arduino")

    out = args.out
    if out.exists():
        shutil.rmtree(out)
    jni = out / "jniLibs/arm64-v8a"
    assets = out / "assets/toolchain"
    jni.mkdir(parents=True)
    assets.mkdir(parents=True)

    executables = {}
    for tool, places in EXECUTABLES.items():
        src = DIST / "bin" / tool
        # Android only extracts lib*.so files; keep names to [A-Za-z0-9._-].
        lib_name = f"libtc_{tool.replace('+', 'x')}.so"
        shutil.copyfile(src, jni / lib_name)
        executables[tool] = {
            "library": lib_name,
            "sha256": sha256_file(src),
            "links": [p.format(gcc=gcc) for p in places],
        }

    content_hash = sha256(json.dumps({k: sha256(v) for k, v in sorted(entries.items())}, sort_keys=True).encode()
                          + json.dumps(executables, sort_keys=True).encode())
    toolchain_id = f"avr-gcc-{gcc}-core-{core_version}-{content_hash[:12]}"
    zip_path = assets / f"{toolchain_id}.zip"
    write_zip(entries, zip_path)

    manifest = {
        "schema": 1,
        "id": toolchain_id,
        "gcc": gcc,
        "binutils": manifest_in["binutils"],
        "avrLibc": manifest_in["avrLibc"],
        "arduinoCoreAvr": core_version,
        "lto": False,
        "abi": "arm64-v8a",
        "mcus": sorted(MCUS),
        "gccExecPrefix": "lib/gcc/",
        "hardwareRoot": "hardware",
        "data": {"file": zip_path.name, "sha256": sha256_file(zip_path), "bytes": zip_path.stat().st_size,
                 "entries": len(entries), "uncompressedBytes": sum(len(v) for v in entries.values())},
        "executables": executables,
    }
    (assets / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")

    exe_bytes = sum((jni / e["library"]).stat().st_size for e in executables.values())
    print(f"id            {toolchain_id}")
    print(f"sysroot files {sysroot_count} (+{len(entries) - sysroot_count} ArduinoCore-avr files)")
    print(f"data zip      {zip_path.stat().st_size / 1e6:.1f} MB ({manifest['data']['uncompressedBytes'] / 1e6:.1f} MB unpacked)")
    print(f"executables   {len(executables)} files, {exe_bytes / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
