# Notice and artifact policy

This repository contains independently written research code and documentation about Minecraft Java world generation. “Minecraft” is a trademark of Microsoft/Mojang; this project is not affiliated with or endorsed by them.

The repository intentionally does not contain:

- Minecraft client or server binaries;
- bundled third-party library JARs;
- Mojang mappings or decompiled Minecraft source;
- generated worlds, region files, or player data;
- build products and benchmark recordings.

`scripts/setup_minecraft.py` downloads one version-pinned official server bundle from Mojang's distribution host and verifies its hashes before local use. Users remain responsible for complying with Minecraft's EULA and the licenses of downloaded dependencies.

The repository-authored source code and documentation are available under the MIT License; see `LICENSE`. That license applies only to rights held by the repository copyright holder. It does not grant rights to Minecraft binaries, libraries, mappings, decompiled source, generated game data, trademarks, or other third-party material.
