# 算法与运行方法

> **[English](ALGORITHM_AND_USAGE.md)**

本文描述最终产出冻结版高 305 结果集的搜索策略、各阶段之间的接口，以及随
本案例保存的源码快照。

这里有意比普通使用指南写得更严谨。这是一条在冲击纪录的过程中不断组装和
修改的研究流水线，不是打磨过的一键式搜索器。精确的最终前门 plan 和结果表
保存了下来，但整理公开快照时无法取得逐字一致的远程冻结源码 tar。特别是当前
收录的 H52 CUDA 和初步 Java 复核器是冻结后的可读后继版本，远程最终版 `v6`
runner 也没有以完整本地源码闭包保存。因此不能声称仓库中的某一条命令可以
重建冻结二进制或独立复现原来的 23 个结果。

## 坐标口径与精确目标

代码、公式、文件名和 CSV 字段使用原始方块坐标：

```text
topY = 最高一个浮冰方块的 Y 坐标
对外高度 = topY + 1
冰刺本体高度 = topY - baseY + 1
```

生产搜索条件是：

```text
Minecraft Java Edition 26.2，默认主世界
baseY >= 253
冰刺本体高度 = 52
topY >= 304
特征尝试次数 = 第一次
位置不限，但必须在世界边界以内
```

因此技术结果 `baseY=253`、`topY=304`、本体高度 52 在面向人的文字中称为
**高 305**。此前的 `topY=303` 纪录称为高 304。

生产系统允许漏掉种子和坐标。目标是每小时得到尽可能多的、经过验证的高 305，
而不是穷尽式召回。

## 证据层级

流水线包含几个不同的证据层级：

1. **种子级统计门。** 用极低成本预测某个种子是否有较重的 `base3d` 正向长尾，
   有意允许漏检。
2. **坐标级 `base3d` 扫描和细化。** 对保留的格点计算完整 `base3d`，但前面带有
   会漏检的早退。
3. **GPU H52 放置 RNG 扩展。** 在保留的母峰附近精确计算第一次尝试的高度 RNG，
   但不证明地形和群系。
4. **官方 JAR 初步地形复核。** 使用官方 26.2 噪声、群系、表面、基础高度和必要
   密度检查。
5. **按顺序进行的 LocalChunk 特征重放。** 使用真实的局部地形方块，按模型中的
   顺序重放候选以及其前驱的 `SpikeFeature` 写入。

只有同时通过第 4 和第 5 层的结果才进入
[`data/verified-topY304.csv`](data/verified-topY304.csv)。冻结表中的状态是：

- `PRELIMINARY_PASSED`：官方 JAR 地形阶段保留；
- `VERIFIED_EXACT`：按顺序进行的 LocalChunk 重放得到记录中的底座和顶端。

`VERIFIED_EXACT` 是相对于本文所述局部重放模型的精确结果。它没有重建所有可能
的结构、此前放置的其他特征、旧区块混合状态或存档中的区块 ticket/load 历史。

## 源码映射

使用代码前先读 [`src/README.zh-CN.md`](src/README.zh-CN.md)。下表是整理后
源码快照的映射。它是**冻结后的可读研究快照和 source map**，不是逐字一致的
生产源码，也不保证所有历史构建包装器已经具有可移植性。

| 路径 | 作用 |
|---|---|
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan` | 精确的最终固定阈值前门配置 |
| `src/research-snapshot/cuda/base3d_grid_scan.cu` | 完整 `base3d` 对照实现、二进制记录定义和回退模式 |
| `src/research-snapshot/cuda/base3d_dominant_threshold.cuh` | dominant octave 精确早退计算器 |
| `src/research-snapshot/cuda/base3d_single_pair_threshold.cuh` | 最终 Refine 使用的有损第一对 cutoff |
| `src/research-snapshot/cuda/base3d_grid_scan_dominant_candidate.cu` | tile/refine 可读后继版本 |
| `src/research-snapshot/cuda/base3d_grid_scan_phase_gate_candidate.cu` | 低成本种子相位前门 |
| `src/research-snapshot/cuda/base3d_grid_scan_phase_fixed_candidate.cu` | 固定阈值相位调度器 |
| `src/research-snapshot/cuda/progressive_phase_gate_stream.cu` | 渐进式 `-15/-14/-13` 相位特征 |
| `src/research-snapshot/cuda/base3d_grid_scan_multistage_candidate.cu` | 配置驱动的相位与采样前门 |
| `src/research-snapshot/cuda/base3d_tile_h52_expander.cu` | 经过审查的 H52 扩展对照后继版本 |
| `src/research-snapshot/cuda/base3d_tile_h52_expander_packed_pipeline.cu` | 打包并重叠执行的 H52 批处理后继版本 |
| `src/research-snapshot/experiments/cheap_phase_gate_20260722/` 与 `progressive_octave_gate_20260722/` | 冻结的相位模型查找表 |
| `src/research-snapshot/src/main/java/mcseed/terrain/TileH52OfficialVerifier.java` | 官方 JAR 初步复核后继版本 |
| `../ice-spike-height/src/reference/java/mcseed/LocalChunkSpikeVerifier.java` | 共用的有序 LocalChunk 重放核心 |
| `src/reference/java/mcseed/LocalChunkOfficialResultVerifier.java` | 从官方初步结果转到 LocalChunk 精确结果的终端适配器 |
| `src/research-snapshot/scripts/build-base3d-multistage-candidate.ps1` | 原目录布局的 Windows CUDA 前门构建脚本 |
| `src/research-snapshot/scripts/build-base3d-dominant-candidate-linux.sh` | 原目录布局的 Linux CUDA tile/refine 构建脚本 |
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/multistage_output_adapter_26_15_10_n10_250k.py` | 验证并转换最终前门输出 |
| `src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/run-fast-finalizer-ab.sh` | fast finalizer 的历史 A/B 调用契约；环境相关，不能在这里直接运行 |

一些较旧的实验 CUDA 文件也被保留，因为它们能说明设计的演化过程。最终流程
不需要其中所有文件。独立的 `fast_finalize_campaign.py` 和精确远程 runner 没有
收录；下面的文件契约来自已经审查的本地证据。

## 最终生产链

### 阶段 0：有方向的原始种子批次

每条 GPU lane 接收一个有符号起始种子、原始数量和方向 `+1` 或 `-1`。最终每批
是 500 万个原始种子，生产中的两条 lane 使用互不重叠的区间。

不能仅因为临时文件存在就认为一个区间已经完成。只有下游复核和发布达到定义
好的终止状态后，runner 才向 ledger 追加完成记录。整理后的快照并没有完整保存
runner/ledger 自动化本身。

### 阶段 1：固定 dominant-octave 相位门

在为种子构造全部 Perlin permutation 表之前，GPU 先从最重要的 lower/upper
octave 对中提取低成本的 Y-origin 相位特征。它不按每批 top-N 排名；固定阈值
使一个种子是否通过不依赖同批其他种子：

| 累积特征 | 分数阈值 | 目标累积保留率 |
|---|---:|---:|
| lower/upper `-15` | `0.397521377` | 约 20% |
| 加入 lower/upper `-14` | `1.2486385` | 约 5% |
| 加入 lower/upper `-13` | `3.84906721` | 约 1% |

![渐进式相位门权重与固定 cutoff](figures/progressive-phase-weight-curves.png)

这些分数是查找表学习出的分数，不是 octave 原始幅度，也不是 `base3d`。该门有意
允许漏检。在最早的三个技术 `topY=304` 样例中，`81786104` 和 `532837685`
通过了最终渐进式相位策略，`402922133` 没有通过。

### 阶段 2：累积式长尾采样

幸存种子进入一条确定性的累积点序列。后续阶段继续同一个前缀，而不是重新抽取
互不相关的点：

| 累计采样点数 | 条件 |
|---:|---|
| 12,500 | `base3d >= 0.8` 的点至少 26 个 |
| 50,000 | `base3d >= 0.9` 的点至少 15 个 |
| 250,000 | `base3d >= 1.0` 的点至少 10 个 |

对应的最低观测比例是 0.208%、0.030% 和 0.004%。某计数器在最后一次被条件
使用后就不再更新，因此输出会记录每个指标实际对应的分母。

最终相位加采样前门每 500 万种子约保留 4540 个，即约 0.0908%。幸存种子只是
更可能具有较重的全局 `base3d` 长尾；还不能确定它有冰刺群系、`baseY=253`
高台或 H52 放置。

### 阶段 3：验证并转换前门输出

多阶段程序输出：

```text
raw_offset,seed,total_points,n08,n09,n10,max,phase_features,
n08_points,n09_points,n10_points
```

适配器验证：

- `seed == start_seed + direction * raw_offset`；
- offset 唯一且在批次范围内；
- 最终分母分别为 `12500`、`50000` 和 `250000`；
- `n08>=26`、`n09>=15`、`n10>=10`；
- 有六个相位特征，且采样最大值是有限数。

随后它写出：

- 按 offset 排序的完整指标 CSV；
- 与旧后段兼容的 `prefilter.csv`；
- 包含策略参数和 SHA-256 的 JSON sidecar。

兼容 CSV 字段是：

```text
rank,seed,points,n07,n08,n09,max,elapsed_ms
```

其中 `points=0` 和 `n07=0` 表示“混合分母策略中不适用”，不能解释成实测为零。

### 阶段 4：公共 tile 扫描和局部细化

对每个入选种子，最终 Refine 参数是：

```text
全局粗网格步长：                    64 格
lower/upper -15 第一对有损 cutoff：0.60
完整粗筛 base3d 阈值：              0.92
粗筛命中点周围半径：                32 格
局部细化步长：                       4 格
最终保留的 base3d 阈值：            1.17
top-K 上限：                         0（不限）
粗筛命中容量：                       1,000,000
```

批处理的精确参数向量是：

```text
tile-refine-batch MANIFEST 64 0.92 32 4 1.17 0 1000000
```

第一对 `0.60` cutoff 通过 `DOMINANT_LOSSY_STAGE1_CUTOFF=0.60` 编译进程序，
不是命令行参数。保留下来的点仍由完整 `base3d` 实现计算。因此 cutoff 造成的是
假阴性，而不是在输出里写近似 `base3d`。

扫描的完整公共 tile 每个轴约 245,133.282 格。Minecraft 整数密度格上的复制点
并非完全相同，所以所有复制坐标必须在下游以真实世界坐标重新计算或复核。

### 阶段 5：H52/R48 GPU 扩展

细化后的母峰先聚类，再复制到世界边界内，并在半径 48 内扩展 source chunk。
打包 GPU kernel 检查第一次尝试得到下列条件所需的精确装饰 RNG：

```text
lift = 3
cone height = 10
稀有高冰刺分支成功
extra height = 39
本体高度 H = 52
```

每次合格的真实尝试得到该事件的概率是 `1/28,800`。GPU 阶段知道种子、source
chunk、特征 X/Z、尝试序号、母峰、复制位置和距离，但不知道这个位置是否位于
正确群系或真实雪面上。

生产只保留 attempt 1。Attempt 2 和 3 会依赖地形和此前特征写入，因此有意没有
加入高吞吐主线。

### 阶段 6：官方 Java 初步复核

`TileH52OfficialVerifier` 在命令行 JVM 中加载官方 Java 26.2 registry 和主世界
噪声配置。它**不会**启动 Minecraft 客户端或服务器主程序。

它按成本由低到高检查每个 H52 坐标：

1. 分阶段/fuzzy 的冰刺群系条件；
2. 顶部密度单元需要的 Y248 四角 `sloped_cheese`；
3. 真实特征位置的官方群系；
4. 官方 `getBaseHeight`；
5. 官方高度调用包含的 cave/noodle 影响；
6. 真实表面方块和候选雪底座。

纪录目标在生产中使用 `minimumBaseY=253`、52 个工作线程和
`attemptPolicy=first`。它的输出仍标为 `PRELIMINARY`，因为还没有按特征顺序
重放全部浮冰写入。

### 阶段 7：按顺序进行的 LocalChunk 重放

每个初步阳性都会交给 `LocalChunkOfficialResultVerifier`，它复用
`LocalChunkSpikeVerifier`。程序生成触及的局部区块，按顺序重放模型中的前驱
source 和 attempt，观察它们写入的浮冰，然后重放候选 `SpikeFeature`。

终止结果只有两类：

- `VERIFIED_EXACT`，同时给出 `actual_base_y`、`actual_top_y` 和实际高度；
- `REJECTED`。

最终发布器要求初步阳性数与 LocalChunk 终止结果行数相同。只有两层一致时，
结果才进入公开表。

### 阶段 8：发布与清理

生产中经过审查的 `fast_finalize_campaign.py` 会在发布 manifest 或 readiness
marker 前验证全部逐种子文件。当前整理快照没有它的源码；保留的 A/B harness
记录了它的调用方式和 fail-closed 契约。生产自动化保留：

- 批次起点、数量、方向和入选种子数；
- 策略与可执行文件 provenance；
- 前门输出和 manifest 哈希；
- official summary；
- LocalChunk 结果行；
- 只追加的已完成区间 ledger；
- 紧凑的公开结果行。

大型 `.refine.bin` 和 `.h52bin` 是可重新生成的中间文件。只有在 official 和
LocalChunk 终止结果通过验证，并且完成区间已经可靠写入 ledger 后才能删除。

## 文件契约

### Refine 批处理 manifest

每行一个以空白分隔的任务：

```text
<seed> [output.refine.bin]
```

空行和 `#` 注释会被忽略。`-` 表示丢弃候选输出。

Refine 二进制是原生 x86 ABI 的 24 字节记录数组：

```text
uint64 linear_index
int32  block_x
int32  block_z
double base3d
```

它没有 magic header。文件长度必须能被 24 整除。应把它视为 little-endian x86
研究数据，而不是稳定的跨平台格式。

### H52 批处理 manifest

每行一个以空白分隔的任务：

```text
<seed> <input.refine.bin> [output.csv-or-h52bin]
```

CSV 输出字段是：

```text
seed,mother_x,mother_z,mother_base3d,tile_x,tile_z,
replica_x,replica_z,source_chunk_x,source_chunk_z,
attempt,failed_prefix,feature_x,feature_z,distance
```

生产使用紧凑 `.h52bin`。它的显式 little-endian `H52CAND1` v1 契约是：

```text
header：40 字节
record：52 字节
flags bit 0：精确 attempt-1 数据
文件长度 = 40 + count * 52
```

每条记录保存母峰 X/Z 和 `base3d`、tile 与复制索引、source chunk X/Z、特征
X/Z 和距离。Java 复核器会先检查 magic、版本、尺寸、flags、种子、记录数和
精确文件长度。

### Campaign manifest

最终整理器输出：

```text
rank,seed,n08,n09,sampled_max,mother_candidates,h52_candidates,
refine_file,h52_file,radius
```

`TileH52OfficialVerifier` 也接受更小的 CSV：必须有 `seed` 和 `input` 或
`h52_file`，可选 `output`。

### Official 输出

每个种子的初步 CSV：

```text
seed,source_chunk_x,source_chunk_z,attempt,rng_status,
feature_x,feature_z,base_y,packed_ice_top_y,top_face_y,tier,
actual_base3d_y248,s248,mother_x,mother_z,mother_base3d,
tile_x,tile_z,replica_x,replica_z,distance,status
```

`packed_ice_top_y` 是原始 `topY`；`top_face_y` 是 `topY+1`。

## 编译保存的组件

### 要求

- 带有支持 C++17 的 `nvcc` 的 NVIDIA CUDA toolkit；
- 与选择的 architecture 兼容的 NVIDIA GPU；最终生产使用两张 RTX 4090D 和
  `sm_89`；
- Python 3；
- 用于 Minecraft Java 26.2 类的 JDK 25 或更新版本；
- 锁定的官方 26.2 server bundle 及其 39 个库；
- 足够容纳逐种子 Refine 和 H52 文件的临时空间。

仓库不重新分发 Mojang 二进制。从仓库根目录运行：

```bash
python scripts/setup_minecraft.py
```

锁定的 artifact 是：

```text
官方外层 server bundle SHA-1：
823e2250d24b3ddac457a60c92a6a941943fcd6a

内层 server-26.2.jar SHA-256：
183c0499c5f855570ee487dd38e141a53f0121f83a0b07a3bac2d8b6698823e8

打包库数量：39
```

### Windows CUDA 前门

在 `examples/highest-natural-terrain` 中运行：

```powershell
.\src\research-snapshot\scripts\build-base3d-multistage-candidate.ps1 `
    -CudaArch sm_89 -SampleThreads 128
```

历史 PowerShell 构建器还会记录编译日志和 SHA-256。如果整理后的源码位于
`src/research-snapshot/` 镜像保留了脚本所需的同级 `cuda/` 和 `experiments/`
布局，输出位于 `src/research-snapshot/build/cuda/`。

多阶段源码本身是普通 CUDA C++，可以在 Linux 上编译，但当前快照不声称已经有
经过验证的一键式 Linux 前门构建器。移植时必须保留原有相对 include 关系。

### Linux CUDA tile refiner

最终生产编译策略是：

```bash
mkdir -p build/cuda

CUDA_ARCH=sm_89 \
DOMINANT_SCAN_THREADS=256 \
DOMINANT_SKIP_KEY_DEDUP=1 \
DOMINANT_LOSSY_STAGE1_CUTOFF=0.60 \
bash src/research-snapshot/scripts/build-base3d-dominant-candidate-linux.sh \
    src/research-snapshot/cuda \
    build/cuda/base3d_grid_scan_record060_t092
```

构建脚本会输出源码闭包和二进制的 SHA-256。为其他 GPU 修改 `CUDA_ARCH` 后，
必须重新做正确性与吞吐检查。

### Packed H52 程序

Packed translation unit 会 include 经过审查的 H52 对照实现：

```bash
nvcc -O3 -std=c++17 -arch=sm_89 -Xptxas=-v \
    -o build/cuda/base3d_tile_h52_expander_packed_pipeline \
    src/research-snapshot/cuda/base3d_tile_h52_expander_packed_pipeline.cu

build/cuda/base3d_tile_h52_expander_packed_pipeline selftest
```

### 官方 Java 类

本小节命令从仓库根目录运行。先构建仓库共用的官方 JAR 源码：

```bash
python scripts/build_examples.py --official
```

仓库构建 helper 已经包含本案例两个复核器的源码目录。若要在 POSIX shell 中
手动或局部重编译，等价的额外编译命令是：

```bash
OFFICIAL_CP="$(cat build/official-classpath.txt)"
javac -encoding UTF-8 -cp "$OFFICIAL_CP" -d build/official \
    examples/highest-natural-terrain/src/research-snapshot/src/main/java/mcseed/terrain/TileH52OfficialVerifier.java \
    examples/highest-natural-terrain/src/reference/java/mcseed/LocalChunkOfficialResultVerifier.java
```

终端适配器共用的 LocalChunk 依赖也由同一个仓库 helper 构建。

仓库 helper 启动的是命令行 JVM，不是 Minecraft：

```bash
python scripts/run_official.py \
    mcseed.terrain.TileH52OfficialVerifier
```

不提供参数时，该类会输出接受的模式。

## 运行各组件

下面是组件级复现步骤。它有意不把缺失的远程最终 runner 伪装成已保存的一键
流程。GPU 命令从 `examples/highest-natural-terrain` 运行；仓库 Java helper
从仓库根目录运行。

### 1. 运行前门

```bash
<multistage-binary> \
    multistage 0 5000000 1 \
    src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan \
    campaign/front-raw.csv 0
```

冒烟测试可减小原始种子数量。最后的 `0` 选择编译时默认 launch-work 分片，
不是阈值。保存的 Windows 构建器通常输出
`src/research-snapshot/build/cuda/base3d_grid_scan_multistage_candidate.exe`；
在实际完成编译的平台上使用对应的可执行文件路径。

验证并转换输出：

```bash
python src/research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/multistage_output_adapter_26_15_10_n10_250k.py \
    campaign/front-raw.csv \
    campaign/front-sorted.csv \
    campaign/prefilter.csv \
    campaign/prefilter-contract.json \
    0 5000000 1
```

### 2. 细化入选种子

生成一个空白分隔 manifest，每行是一个入选种子和一个输出路径，然后运行：

```bash
build/cuda/base3d_grid_scan_record060_t092 \
    tile-refine-batch campaign/refine-jobs.txt \
    64 0.92 32 4 1.17 0 1000000
```

缺失的生产 runner 原本负责生成该 manifest，并写入
`refine-provenance.txt`；上面的文件契约才是稳定接口。

### 3. 扩展 H52 位置

为每个入选种子生成：

```text
<seed> <seed-N-refine.bin> binary:<seed-N-h48.h52bin>
```

然后运行 packed batch：

```bash
build/cuda/base3d_tile_h52_expander_packed_pipeline \
    batch-packed campaign/h52-jobs.txt 32 48 0 0
```

这里 `32` 是母峰聚类半径，`48` 是 hotspot 半径，两个零分别表示不限制母峰数量
和自动确定输出容量。

### 4. 整理 GPU campaign

当 `selected-seeds.txt`、`prefilter.csv`、`prefilter-contract.json`、
`refine-provenance.txt`、全部 `.refine.bin` 和全部 `.h52bin` 已经存在后：

```bash
python <restored-fast_finalize_campaign.py> campaign \
    --policy deep-26-15-10-n10-250k-progressive13 \
    --start-seed 0 \
    --raw-seeds 5000000 \
    --refiner-format record060-t092-v1 \
    --refiner-sha256 <SHA256-OF-REFINER> \
    --refiner-argv "64 0.92 32 4 1.17 0 1000000" \
    --emit-nonzero-official-manifest
```

这是经过审查的历史接口；恢复缺失的 finalizer 源码前，它不是可运行命令。保存的
`run-fast-finalizer-ab.sh` 是环境相关 A/B harness，不能替代 finalizer。经过
审查的 finalizer 在记录数、文件尺寸、种子、magic、策略或哈希不一致时会
fail closed。

### 5. 运行官方初步复核

```bash
python scripts/run_official.py --xms 2g --xmx 12g \
    mcseed.terrain.TileH52OfficialVerifier \
    batch campaign/official-manifest.csv campaign/official-output \
    253 52 first
```

连续处理多批时应使用 `multi` 或 `multi-stream`，让 registry 和噪声 bootstrap
只支付一次：

```text
multi <jobs.csv>
multi-stream <maximumThreads>
```

`multi` jobs CSV 必须有 `manifest` 和 `output_directory`；可选字段包括
`minimum_base_y`、`threads`、`attempt_policy`、`summary`、`completion`、
`failure` 和 `log`。

### 6. 运行精确 LocalChunk 重放

原生产包装器读取初步复核输出目录：

```text
mcseed.LocalChunkOfficialResultVerifier \
    <official-output-directory> <localchunk-results.csv> 253
```

只有在适配器源码存在且已经编译时才能使用。如果没有，应逐行检查初步结果，并
按照同级[冰刺高度案例](../ice-spike-height/README.md)中的说明运行共用
`mcseed.LocalChunkSpikeVerifier`。不能仅因为缺少适配器，就把 preliminary 行
改称 exact。

## 性能

冻结前最后两个完整的 500 万种子批次：

| Lane | 相位/采样前门 | Refine | H52/R48 | 阶段合计 | 前门幸存 | H52 行 |
|---|---:|---:|---:|---:|---:|---:|
| GPU 0 | 8.034 s | 30.757 s | 14.074 s | 52.865 s | 4,544 | 4,161,085 |
| GPU 1 | 8.049 s | 31.486 s | 14.327 s | 53.862 s | 4,540 | 4,237,646 |

对应单卡约 92,800–94,600 原始种子/秒，两条并发 lane 合计约 187,000/秒。这些
是阶段时间相加，不表示所有队列、发布和维护动作都有完全相同的 wall time。

官方复核器在 52 线程下用 3.040 秒 warm compute 处理 2,266,745 个坐标，约
745,600 坐标/秒。一次冷启动总计约 9.093 秒，其中约 6.053 秒是 bootstrap。
因此生产设计让 Java 常驻。

## 已测优化历史

| 改动 | 实测效果 | 证据边界 |
|---|---:|---|
| 两条 RTX 4090D lane 对比早期单 RTX 5090 campaign | 原始种子总速率约 1.34x | 硬件和流水线均有差异 |
| 完整计算器内的 dominant-octave 早退 | GPU 全流程约 1.50x | 对保留输出做过交叉检查 |
| 两阶段种子 propensity 策略 | 1.227x | 历史样本召回 99.04%，不是零漏检 |
| Packed H52 流水线 | 1.175x | 交叉检查中输出逐字节等价 |
| 上面两项组合 | 约 1.29x | 混合了实测和投影 |
| 最终 `.60/.92` Refine 对比严格基线 | 4.403x | 26 个 `>=1.17` 峰保留 17 个，8 个 `>=1.20` 峰全部保留，最早三个纪录均保留 |
| 共享 JVM 的七个任务对比七次冷 JVM | 40.9 s 降为 9.47 s，4.32x | 混合 bootstrap 与计算的测试 |
| 生产中常驻 Java 的预计吞吐提升 | 2.25–3.2x | 根据队列组成推算 |
| 最终双 lane 阶段速率对比早期双 lane 基线 | 约 11.8x | 不是相同召回率比较；最终策略更激进 |

递归 `du` 和同步清理也被移出热路径。缓存的空间探针和异步已验证文件清理消除了
GPU 长时间空闲，但没有为该维护改动单独给出干净的加速比。

## 假阳性、假阴性和证据边界

### 一个阳性分别表示什么

- 前门阳性：种子级长尾倾向较高；
- Refine 阳性：某个保留采样点的完整 `base3d` 确实至少为 1.17；
- H52 阳性：保留母峰附近有精确的第一次尝试高度 RNG；
- `PRELIMINARY_PASSED`：官方地形和群系检查保留；
- `VERIFIED_EXACT`：本文所述有序局部重放实际生成了记录中的浮冰。

### 已知假阴性来源

- 固定 `-15/-14/-13` 相位阈值；
- 有限的 12.5k/50k/250k 长尾采样；
- 第一对 cutoff 0.60；
- 步长 64 和粗阈值 0.92；
- 只在半径 32 内局部细化；
- 只在半径 48 内找 H52；
- 只搜索 attempt 1；
- 近似周期复制和整数格点相位损失；
- 生产目标限于 `baseY>=253 + H52`。

第一对 `.60/.92` 测试在 26 个独立保留的 `base3d>=1.17` 峰中只留下 17 个。
这对追求发现吞吐可以接受，但它不是高召回过滤器。

### Java 之前已知的假阳性来源

- 极端 `base3d` 落在不利的地形 spline；
- 气候或群系不对；
- Y248 四角密度不足；
- cave/noodle 或表面效应降低底座；
- H52 RNG 位置没有落在雪上；
- 先前的局部冰刺写入改变或阻止候选；
- 近似周期复制带来的坐标漂移。

Official 和 LocalChunk 阶段正是用来排除这些情况的。

## 被否决或尚未上线的优化

下面是未来工作，不属于冻结搜索已具备的性质：

- **49k lower/upper 分解加 25 个 main phase。** CPU 原型在样本上约有 2.64x
  端到端加速，但整数格点误差达到约 0.071，没有迁移到生产 GPU。
- **严格的渐进式 octave 上界。** 先计算便宜 dominant octave，仅当所有剩余
  octave 的数学安全上界也无法达到阈值时才拒绝。
- **合并 Refine 与 H52。** 将保留母峰直接流式交给 H52 kernel，消除逐种子
  `.refine.bin` 写入。
- **常驻 CUDA context。** 早期测量表明避免进程启动可能再有约 1.08–1.10x。
- **H52 使用 R32 而不是 R48。** 最早三个纪录全部保留，几何面积仅为 R48 的
  44.9%；预计全链快 20–25%，但三个阳性不足以证明召回率。
- **Java 跳过零 H52 种子。** 最近一批约 37.3% 入选种子没有 H52 行。预计仅把
  非零 manifest 交给 Java 每 500 万批可省约 10.3 秒，但完整生产集成没有冻结为
  主线。
- **GPU 气候前筛。** 只有 official Java 成为瓶颈时才值得做；气候窗口必须保持
  启发式地位。
- **重放 attempt 2/3。** 更完整，但依赖地形且更昂贵。
- **其他纪录组合。** 除了 `baseY=253 + H52`，还应搜索
  `baseY=254 + H51`、`baseY=255 + H50`。
- **峰形打分。** 宽高原可能提供更多 H52 机会，但不能硬删窄峰，因为一个已验证
  纪录种子就是窄顶。
- **四角/气候联合长尾模型。** 要得到可信的高 306 概率，需要它而不是单点必要
  上界。

## 安全解读

保存下来的流水线证明：有意允许漏检的分层筛选可以把原本不可承受的全位置世界
搜索变成能实际产出纪录的任务。它没有证明被拒绝种子中不存在结果，也没有证明
精确召回、通用种子搜索方法，或形式化证明没有其他自然特征能超过冰刺路线。
