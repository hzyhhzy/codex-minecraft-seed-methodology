#!/usr/bin/env python3
"""Run one repository CLI against the pinned official-JAR classpath.

This launches the named research main class in a JVM. It does not start the
Minecraft client or server main program.
"""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import re


REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CACHE = REPO_ROOT / ".cache" / "minecraft-26.2"
EXPECTED_INNER_SHA256 = (
    "183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8"
)


def sha256(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def java_major(candidate: Path) -> int | None:
    result = subprocess.run(
        [str(candidate), "-version"], text=True, capture_output=True
    )
    if result.returncode:
        return None
    match = re.search(r'version "(?:1\.)?(\d+)', result.stdout + result.stderr)
    return int(match.group(1)) if match else None


def resolve_java(explicit: str | None) -> str:
    suffix = ".exe" if os.name == "nt" else ""
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit))
    if os.environ.get("JAVA_HOME"):
        candidates.append(Path(os.environ["JAVA_HOME"]) / "bin" / f"java{suffix}")
    found = shutil.which("java")
    if found:
        candidates.append(Path(found))
    appdata = os.environ.get("APPDATA")
    if appdata:
        candidates.extend(
            [
                Path(appdata)
                / ".minecraft"
                / "runtime"
                / "java-runtime-epsilon"
                / "bin"
                / f"java{suffix}",
                Path(appdata)
                / ".minecraft"
                / "runtime"
                / "java-runtime-epsilon"
                / "windows-x64"
                / "java-runtime-epsilon"
                / "bin"
                / f"java{suffix}",
            ]
        )
    home_runtime = Path.home() / ".minecraft" / "runtime" / "java-runtime-epsilon"
    if home_runtime.is_dir():
        candidates.extend(home_runtime.glob(f"**/bin/java{suffix}"))
    seen: set[Path] = set()
    for candidate in candidates:
        if not candidate.is_file():
            continue
        resolved = candidate.resolve()
        if resolved in seen:
            continue
        seen.add(resolved)
        major = java_major(resolved)
        if major is not None and major >= 25:
            return str(resolved)
    raise RuntimeError("Java 25+ was not found; set JAVA_HOME or pass --java")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=DEFAULT_CACHE)
    parser.add_argument("--java", help="explicit java executable")
    parser.add_argument("--xms", default="512m", help="JVM initial heap, e.g. 1g")
    parser.add_argument("--xmx", default="6g", help="JVM maximum heap, e.g. 6g")
    parser.add_argument("class_name", help="repository main class, e.g. mcseed.LavaSeedFilter")
    parser.add_argument("class_args", nargs=argparse.REMAINDER)
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    cache = args.cache.expanduser().resolve()
    classes = REPO_ROOT / "build" / "official"
    inner = cache / "server-26.2.jar"
    libraries = sorted((cache / "libs").glob("*.jar"))
    if not classes.is_dir():
        raise RuntimeError("build/official is missing; run build_examples.py --official")
    if not inner.is_file() or sha256(inner) != EXPECTED_INNER_SHA256:
        raise RuntimeError("the pinned inner server JAR is missing or invalid")
    if len(libraries) != 39:
        raise RuntimeError(f"expected 39 library JARs, found {len(libraries)}")

    classpath = os.pathsep.join(str(path) for path in [classes, inner, *libraries])
    command = [
        resolve_java(args.java),
        f"-Xms{args.xms}",
        f"-Xmx{args.xmx}",
        "-cp",
        classpath,
        args.class_name,
        *args.class_args,
    ]
    return subprocess.call(command, cwd=REPO_ROOT)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1)
