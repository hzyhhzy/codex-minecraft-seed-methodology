#!/usr/bin/env python3
"""Download and verify the official Minecraft Java 26.2 server bundle.

The script extracts only the known inner server JAR and bundled library JARs.
It does not execute or launch Minecraft.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import urllib.request
import zipfile


VERSION = "26.2"
SERVER_URL = (
    "https://piston-data.mojang.com/v1/objects/"
    "823e2250d24b3ddac457a60c92a6a941943fcd6a/server.jar"
)
OUTER_SHA1 = "823e2250d24b3ddac457a60c92a6a941943fcd6a"
INNER_SHA256 = (
    "183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8"
)
INNER_ENTRY = "META-INF/versions/26.2/server-26.2.jar"
LIBRARY_PREFIX = "META-INF/libraries/"
EXPECTED_LIBRARY_COUNT = 39

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CACHE = REPO_ROOT / ".cache" / "minecraft-26.2"


def digest(path: Path, algorithm: str) -> str:
    value = hashlib.new(algorithm)
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def download_verified(destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix(destination.suffix + ".download")
    try:
        with urllib.request.urlopen(SERVER_URL) as response, temporary.open("wb") as out:
            shutil.copyfileobj(response, out, length=1024 * 1024)
        actual = digest(temporary, "sha1")
        if actual != OUTER_SHA1:
            raise RuntimeError(
                f"server bundle SHA-1 mismatch: expected {OUTER_SHA1}, got {actual}"
            )
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)


def copy_zip_entry(bundle: zipfile.ZipFile, entry: zipfile.ZipInfo, target: Path) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    with bundle.open(entry, "r") as source, target.open("wb") as destination:
        shutil.copyfileobj(source, destination, length=1024 * 1024)


def extract_verified(outer_jar: Path, cache: Path) -> tuple[Path, list[Path]]:
    inner_jar = cache / "server-26.2.jar"
    library_root = cache / "libs"

    with zipfile.ZipFile(outer_jar) as bundle:
        try:
            inner_info = bundle.getinfo(INNER_ENTRY)
        except KeyError as error:
            raise RuntimeError(f"official bundle is missing {INNER_ENTRY}") from error

        library_infos = [
            info
            for info in bundle.infolist()
            if info.filename.startswith(LIBRARY_PREFIX)
            and info.filename.endswith(".jar")
            and not info.is_dir()
        ]
        if len(library_infos) != EXPECTED_LIBRARY_COUNT:
            raise RuntimeError(
                "official bundle library count mismatch: "
                f"expected {EXPECTED_LIBRARY_COUNT}, found {len(library_infos)}"
            )

        names: dict[str, str] = {}
        for info in library_infos:
            name = Path(info.filename).name
            previous = names.setdefault(name, info.filename)
            if previous != info.filename:
                raise RuntimeError(
                    f"cannot flatten libraries with duplicate basename {name}: "
                    f"{previous} and {info.filename}"
                )

        cache.mkdir(parents=True, exist_ok=True)
        library_root.mkdir(parents=True, exist_ok=True)
        temporary_inner = cache / "server-26.2.jar.extracting"
        temporary_library_paths: list[Path] = []
        try:
            copy_zip_entry(bundle, inner_info, temporary_inner)
            actual_inner = digest(temporary_inner, "sha256")
            if actual_inner != INNER_SHA256:
                raise RuntimeError(
                    "inner server JAR SHA-256 mismatch: "
                    f"expected {INNER_SHA256}, got {actual_inner}"
                )

            for info in library_infos:
                temporary_library = library_root / (
                    Path(info.filename).name + ".extracting"
                )
                copy_zip_entry(bundle, info, temporary_library)
                temporary_library_paths.append(temporary_library)

            expected_names = set(names)
            for existing in library_root.glob("*.jar"):
                if existing.name not in expected_names:
                    existing.unlink()
            os.replace(temporary_inner, inner_jar)
            for temporary_library in temporary_library_paths:
                final_name = temporary_library.name.removesuffix(".extracting")
                os.replace(temporary_library, library_root / final_name)
        finally:
            temporary_inner.unlink(missing_ok=True)
            for temporary_library in temporary_library_paths:
                temporary_library.unlink(missing_ok=True)

    libraries = sorted(library_root.glob("*.jar"))
    if digest(inner_jar, "sha256") != INNER_SHA256:
        raise RuntimeError("cached inner server JAR failed its final hash check")
    if len(libraries) != EXPECTED_LIBRARY_COUNT:
        raise RuntimeError(
            f"cache contains {len(libraries)} libraries; expected {EXPECTED_LIBRARY_COUNT}"
        )
    return inner_jar, libraries


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--cache",
        type=Path,
        default=DEFAULT_CACHE,
        help=f"artifact cache (default: {DEFAULT_CACHE})",
    )
    parser.add_argument(
        "--force-download",
        action="store_true",
        help="download the pinned outer bundle even if a valid copy is cached",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    cache = args.cache.expanduser().resolve()
    outer_jar = cache / "server-bundle-26.2.jar"

    outer_valid = outer_jar.is_file() and digest(outer_jar, "sha1") == OUTER_SHA1
    if args.force_download or not outer_valid:
        print(f"Downloading official Minecraft Java {VERSION} server bundle...")
        download_verified(outer_jar)
    print(f"outer SHA-1  {digest(outer_jar, 'sha1')}")

    inner_jar, libraries = extract_verified(outer_jar, cache)
    manifest = {
        "version": VERSION,
        "server_url": SERVER_URL,
        "outer_jar": str(outer_jar),
        "outer_sha1": OUTER_SHA1,
        "inner_jar": str(inner_jar),
        "inner_sha256": INNER_SHA256,
        "library_count": len(libraries),
    }
    (cache / "artifacts.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
    )
    print(f"inner SHA-256 {digest(inner_jar, 'sha256')}")
    print(f"libraries     {len(libraries)}")
    print(f"cache         {cache}")
    print("Setup complete; no Minecraft process was started.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
