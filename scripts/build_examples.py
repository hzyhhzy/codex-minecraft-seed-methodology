#!/usr/bin/env python3
"""Build the standalone and/or official-JAR Java examples."""

from __future__ import annotations

import argparse
import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys


REPO_ROOT = Path(__file__).resolve().parents[1]
BUILD_ROOT = REPO_ROOT / "build"
DEFAULT_CACHE = REPO_ROOT / ".cache" / "minecraft-26.2"
INNER_SHA256 = (
    "183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8"
)
EXPECTED_LIBRARY_COUNT = 39


def executable(name: str, explicit: str | None = None) -> Path:
    suffix = ".exe" if os.name == "nt" else ""
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit))
    java_home = os.environ.get("JAVA_HOME")
    if java_home:
        candidates.append(Path(java_home) / "bin" / f"{name}{suffix}")
    found = shutil.which(name)
    if found:
        candidates.append(Path(found))
    # The official launcher may already provide a full JDK even when JAVA_HOME
    # is unset. Keep this as a convenience fallback after explicit/PATH choices.
    appdata = os.environ.get("APPDATA")
    if appdata:
        candidates.extend(
            [
                Path(appdata)
                / ".minecraft"
                / "runtime"
                / "java-runtime-epsilon"
                / "bin"
                / f"{name}{suffix}",
                Path(appdata)
                / ".minecraft"
                / "runtime"
                / "java-runtime-epsilon"
                / "windows-x64"
                / "java-runtime-epsilon"
                / "bin"
                / f"{name}{suffix}",
            ]
        )
    home_runtime = Path.home() / ".minecraft" / "runtime" / "java-runtime-epsilon"
    if home_runtime.is_dir():
        candidates.extend(home_runtime.glob(f"**/bin/{name}{suffix}"))
    for candidate in candidates:
        if candidate.is_file():
            return candidate.resolve()
    raise RuntimeError(
        f"could not find {name}; set JAVA_HOME or pass --{name}=/path/to/{name}"
    )


def javac_major(javac: Path) -> int:
    result = subprocess.run(
        [str(javac), "-version"], text=True, capture_output=True, check=True
    )
    match = re.search(r"javac\s+(\d+)", result.stdout + result.stderr)
    if not match:
        raise RuntimeError(f"could not parse javac version: {result.stdout}{result.stderr}")
    return int(match.group(1))


def run(command: list[str]) -> None:
    print("+", shlex.join(command), flush=True)
    subprocess.run(command, cwd=REPO_ROOT, check=True)


def clean_build_directory(path: Path) -> None:
    resolved = path.resolve()
    try:
        resolved.relative_to(BUILD_ROOT.resolve())
    except ValueError as error:
        raise RuntimeError(f"refusing to clean non-build path: {resolved}") from error
    if resolved.exists():
        shutil.rmtree(resolved)
    resolved.mkdir(parents=True)


def java_sources(root: Path) -> list[str]:
    sources = sorted(str(path) for path in root.rglob("*.java"))
    if not sources:
        raise RuntimeError(f"no Java sources under {root}")
    return sources


def file_sha256(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def build_standalone(javac: Path, jar_tool: Path) -> None:
    if javac_major(javac) < 17:
        raise RuntimeError("the standalone ice-spike example requires JDK 17 or newer")
    source_root = (
        REPO_ROOT / "examples" / "ice-spike-height" / "src" / "standalone" / "java"
    )
    classes = BUILD_ROOT / "ice-standalone"
    clean_build_directory(classes)
    run(
        [
            str(javac),
            "--release",
            "17",
            "-encoding",
            "UTF-8",
            "-d",
            str(classes),
            *java_sources(source_root),
        ]
    )
    output_jar = BUILD_ROOT / "ice-spike-standalone.jar"
    output_jar.unlink(missing_ok=True)
    run(
        [
            str(jar_tool),
            "--create",
            "--file",
            str(output_jar),
            "--main-class",
            "mcseed.standalone.KnownAreaBatch",
            "-C",
            str(classes),
            ".",
        ]
    )
    print(f"standalone classes: {classes}")
    print(f"standalone CLI:     {output_jar}")


def official_classpath(cache: Path, include_build: bool = False) -> list[Path]:
    inner = cache / "server-26.2.jar"
    libraries = sorted((cache / "libs").glob("*.jar"))
    if not inner.is_file() or file_sha256(inner) != INNER_SHA256:
        raise RuntimeError(
            f"missing or invalid {inner}; run scripts/setup_minecraft.py first"
        )
    if len(libraries) != EXPECTED_LIBRARY_COUNT:
        raise RuntimeError(
            f"expected {EXPECTED_LIBRARY_COUNT} library JARs in {cache / 'libs'}, "
            f"found {len(libraries)}"
        )
    prefix = [BUILD_ROOT / "official"] if include_build else []
    return [*prefix, inner, *libraries]


def build_official(javac: Path, cache: Path) -> None:
    if javac_major(javac) < 25:
        raise RuntimeError("Minecraft Java 26.2 official-JAR sources require JDK 25+")
    classpath = official_classpath(cache)
    classes = BUILD_ROOT / "official"
    clean_build_directory(classes)

    source_roots = [
        REPO_ROOT / "shared" / "java",
        REPO_ROOT / "examples" / "surface-lava-lake" / "src" / "main" / "java",
        REPO_ROOT / "examples" / "surface-lava-lake" / "src" / "reference" / "java",
        REPO_ROOT / "examples" / "ice-spike-height" / "src" / "standalone" / "java",
        REPO_ROOT / "examples" / "ice-spike-height" / "src" / "reference" / "java",
        REPO_ROOT / "examples" / "highest-natural-terrain" / "src" / "reference" / "java",
        REPO_ROOT
        / "examples"
        / "highest-natural-terrain"
        / "src"
        / "research-snapshot"
        / "src"
        / "main"
        / "java",
    ]
    sources: list[str] = []
    for source_root in source_roots:
        sources.extend(java_sources(source_root))
    run(
        [
            str(javac),
            "-encoding",
            "UTF-8",
            "-cp",
            os.pathsep.join(str(path) for path in classpath),
            "-d",
            str(classes),
            *sources,
        ]
    )
    runtime_classpath = os.pathsep.join(
        str(path) for path in official_classpath(cache, include_build=True)
    )
    classpath_file = BUILD_ROOT / "official-classpath.txt"
    classpath_file.write_text(runtime_classpath + "\n", encoding="utf-8")
    print(f"official classes:   {classes}")
    print(f"runtime classpath:  {classpath_file}")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--standalone", action="store_true", help="build Java 17 code")
    parser.add_argument("--official", action="store_true", help="build Java 26.2 code")
    parser.add_argument("--all", action="store_true", help="build both paths")
    parser.add_argument("--cache", type=Path, default=DEFAULT_CACHE)
    parser.add_argument("--javac", help="explicit javac executable")
    parser.add_argument("--jar", help="explicit jar executable")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    build_standalone_requested = args.standalone or args.all
    build_official_requested = args.official or args.all
    if not build_standalone_requested and not build_official_requested:
        build_standalone_requested = True

    javac = executable("javac", args.javac)
    jar_tool = executable("jar", args.jar) if build_standalone_requested else None
    print(f"javac: {javac} (major {javac_major(javac)})")
    if build_standalone_requested:
        assert jar_tool is not None
        build_standalone(javac, jar_tool)
    if build_official_requested:
        build_official(javac, args.cache.expanduser().resolve())
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (RuntimeError, subprocess.CalledProcessError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(1)
