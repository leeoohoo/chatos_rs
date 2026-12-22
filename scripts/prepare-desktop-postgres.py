#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Prepare the pinned, relocatable PostgreSQL runtime for a desktop build."""
import argparse
import hashlib
import os
import sys
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
from urllib.request import urlopen
import zipfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "18.7.0"
SHA256 = {
    "darwin-arm64v8": "42b3812af4fd991ba3b06378590069b082a5912c77ee35b54b25800fcfc52af1",
    "windows-amd64": "789d0261833f6c1fc9ea9e0a882ba5ef5d49366144516a44ed6fd7461d08c3f8",
}
TOOLS = ["initdb", "pg_ctl", "postgres"]


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, stdout=subprocess.PIPE,
                          timeout=kwargs.pop("timeout", 120), **kwargs).stdout


def unpack(platform, cache, dest):
    cache.mkdir(exist_ok=True, parents=True)
    jar = cache / (platform + ".jar")
    if not jar.exists():
        name = "embedded-postgres-binaries-" + platform
        url = f"https://repo.maven.apache.org/maven2/io/zonky/test/postgres/{name}/{VERSION}/{name}-{VERSION}.jar"
        with urlopen(url, timeout=60) as response:
            blob = response.read()
        if hashlib.sha256(blob).hexdigest() != SHA256[platform]:
            raise ValueError("download checksum mismatch")
        jar.write_bytes(blob)
    if hashlib.sha256(jar.read_bytes()).hexdigest() != SHA256[platform]:
        raise ValueError(f"invalid cached payload {jar}")
    with zipfile.ZipFile(jar) as archive:
        [name] = [n for n in archive.namelist() if n.endswith(".txz")]
        with archive.open(name) as txz, tarfile.open(fileobj=txz, mode="r|xz") as files:
            for entry in files:
                if entry.isdir():
                    continue
                path = Path(entry.name)
                if not entry.isfile() or path.anchor or ":" in entry.name or ".." in path.parts:
                    raise ValueError(f"invalid payload entry {path}")
                target = dest / path
                target.parent.mkdir(parents=True, exist_ok=True)
                with files.extractfile(entry) as source, target.open("xb") as out:
                    shutil.copyfileobj(source, out)
                target.chmod(0o755 if entry.mode & 0o111 else 0o644)


def stage_mac(src, dest):
    # Resolve only libraries needed by the core server and default procedural language.
    pending = [Path("bin") / tool for tool in TOOLS]
    pending += [Path("lib/postgresql") / (name + ".dylib") for name in ("plpgsql", "dict_snowball")]
    pending += [f.relative_to(src) for f in (src / "lib/postgresql").glob("utf8_and_*.dylib")]
    seen = set()
    while pending:
        rel = pending.pop()
        if rel in seen:
            continue
        seen.add(rel)
        path = dest / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        run("lipo", src / rel, "-thin", "arm64", "-output", path)
        path.chmod(0o755)
        # The first entry of a shared library is its own install name.
        first = 2 if rel.parent == Path("lib") else 1
        for line in run("otool", "-L", path).splitlines()[first:]:
            dep = line.strip().split(" (compatibility")[0]
            if dep.startswith("@rpath/"):
                pending.append(Path("lib") / dep.split("/")[-1])
            elif not dep.startswith(("/usr/lib/", "/System/Library/")):
                raise ValueError(f"unexpected external dependency {dep}")
        subprocess.run(["codesign", "--force", "--sign", "-", path],
                       check=True, capture_output=True)
    shutil.copytree(src / "share", dest / "share")
    print("Bundled arm64 executables and libraries:", len(seen))


CRT = ("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")


def windows_crt():
    # Use the redistributable files supplied with the Windows build toolchain.
    if os.getenv("CHATOS_MSVC_REDIST"):
        candidates = [Path(os.environ["CHATOS_MSVC_REDIST"])]
    else:
        roots = []
        if os.getenv("VCToolsRedistDir"):
            roots.append(Path(os.environ["VCToolsRedistDir"]))
        for key in ("ProgramFiles", "ProgramFiles(x86)"):
            if os.getenv(key):
                vs = Path(os.environ[key]) / "Microsoft Visual Studio"
                roots.extend(vs.glob("*/*/VC/Redist/MSVC/*"))
        candidates = [p for r in sorted(roots, reverse=True)
                      for p in r.glob("x64/Microsoft.VC*.CRT")]
    for candidate in candidates:
        if all((candidate / name).is_file() for name in CRT):
            return candidate
    raise ValueError("Set CHATOS_MSVC_REDIST to Visual Studio's x64/Microsoft.VC143.CRT directory")


def stage_windows(src, dest):
    # Import closure of the three x64 executables and PostgreSQL core modules.
    bin_dir = dest / "bin"
    bin_dir.mkdir(parents=True)
    dlls = ("icudt77", "icuin77", "icuuc77", "libcrypto-3-x64", "libiconv-2",
            "libintl-9", "liblz4", "libpq", "libssl-3-x64", "libxml2", "libzstd", "zlib1")
    for name in [t + ".exe" for t in TOOLS] + [d + ".dll" for d in dlls]:
        shutil.copy2(src / "bin" / name, bin_dir / name)
    crt = windows_crt()
    for name in CRT:
        dll = crt / name
        with dll.open("rb") as f:
            f.seek(60)
            offset = int.from_bytes(f.read(4), "little")
            f.seek(offset)
            if f.read(6) != b"PE\x00\x00\x64\x86":
                raise ValueError(f"Expected x64 PE library: {dll}")
        shutil.copy2(dll, bin_dir / name)
    lib = src / "lib"
    (dest / "lib").mkdir()
    for module in [lib / "plpgsql.dll", lib / "dict_snowball.dll", *lib.glob("utf8_and_*.dll")]:
        shutil.copy2(module, dest / "lib" / module.name)
    shutil.copytree(src / "share", dest / "share")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", choices=SHA256,
                        default={"darwin": "darwin-arm64v8", "win32": "windows-amd64"}.get(sys.platform))
    parser.add_argument("--cache", type=Path, default=ROOT / ".build/postgres-downloads")
    parser.add_argument("--output", type=Path, default=ROOT / ".build/desktop-postgres/18")
    args = parser.parse_args()
    if not args.platform:
        parser.error("Use a supported desktop build machine or specify --platform")
    out = args.output.absolute()
    marker = "chatos-runtime.txt"
    if out.is_symlink() or (out.exists() and not (out / marker).is_file()):
        raise ValueError(f"Refusing to replace an unmanaged directory: {out}")
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as work:
        src = Path(work) / "source"
        dest = Path(work) / "runtime"
        unpack(args.platform, args.cache, src)
        if args.platform == "windows-amd64":
            stage_windows(src, dest)
            catalog = dest / "share/postgres.bki"
        else:
            stage_mac(src, dest)
            catalog = dest / "share/postgresql/postgres.bki"
        if not catalog.is_file():
            raise ValueError("Missing bootstrap catalog")
        shutil.copytree(ROOT / "crates/chatos_desktop_postgres/notices", dest / "notices")
        (dest / marker).write_text(f"{args.platform} {VERSION} {SHA256[args.platform]}\n")
        previous = Path(work) / "previous"
        if out.exists():
            out.rename(previous)
        try:
            dest.rename(out)
        except OSError:
            if previous.exists():
                previous.rename(out)
            raise
    print(f"Prepared PostgreSQL {VERSION} for {args.platform} in {out}")


if __name__ == "__main__":
    main()
