# Repository scripts

All scripts are Python standard-library programs and are intended to work on Windows, macOS, and Linux.

## `setup_minecraft.py`

Downloads the pinned official Java 26.2 server bundle, verifies the outer SHA-1, extracts the known inner server JAR and 39 libraries, verifies the inner SHA-256, and writes an artifact manifest under `.cache/minecraft-26.2/`. It does not execute Minecraft.

```bash
python scripts/setup_minecraft.py
```

## `build_examples.py`

With no flags it builds only the Java 17 standalone ice-spike example. `--official` compiles all selected official-JAR sources and needs both the verified cache and JDK 25+.

```bash
python scripts/build_examples.py --standalone
python scripts/build_examples.py --official
python scripts/build_examples.py --all
```

Use `--cache` to point at an already verified cache elsewhere. Use `--javac` and `--jar` when `JAVA_HOME`/`PATH` do not select the intended JDK.

## `run_official.py`

Builds the version-pinned runtime classpath and runs a repository main class. It does not run the Minecraft server main class.

```bash
python scripts/run_official.py mcseed.LavaSeedFilter 0 100000 --threads=16 --quiet
python scripts/run_official.py mcseed.ThreadScalingBenchmark 3000 1000
```

## `benchmark_ice_recall.py`

Runs three independently selected recall batches and sums raw confusion counts. The defaults are deliberately expensive and reproduce the documented sample design:

```bash
python scripts/benchmark_ice_recall.py
```

Do not average per-batch recall percentages; sum `TP/FN/FP/TN`, then calculate the ratios. Sample selection consults the nine-point biome condition but not tall-spike RNG.

