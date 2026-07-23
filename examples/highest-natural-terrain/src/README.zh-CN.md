# 源码快照

> **[English](README.md)**

这个目录保存了足以解释和继续研究最高自然地形项目的源码。它是一张源码地图，
不声称靠一个命令就能完整复现当时的生产搜索。

## 来源边界

冻结结果表和最终种子前门 plan 是精确保留下来的证据。远端冻结记录还保存了
部署二进制和 runner 的哈希，但整理这个公开快照时，无法再取得逐字节一致的
冻结源码包。尤其是本机的 H52 CUDA 和 `TileH52OfficialVerifier` 文件，在冻结
之后还有过便于维护的改动。

所以：

- [`../data/verified-topY304.csv`](../data/verified-topY304.csv) 是 23 条结果的
  权威表格；
- [`research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan`](research-snapshot/experiments/front_26_15_n10_250k_20260723/deployment/deep-26-15-10-n10-250k-progressive13.plan)
  是精确的最终种子前门配置；
- CUDA 与 preliminary Java 文件是生产代码的可读后续版本，不宣称与冻结
  二进制逐字节一致；
- 绑定远端目录、PID 与哈希的生产 runner 不作为受支持入口。

这项区别影响法证式复现，但不削弱已经列出的阳性结果：那些结果和精确验证状态
是单独冻结保存的。

[`SHA256SUMS`](SHA256SUMS) 记录了快照中每个非文档源码文件的指纹，便于以后
区分归档状态与后续修改。

## 目录

```text
src/
  reference/java/mcseed/
    LocalChunkOfficialResultVerifier.java  最终按顺序重放的驱动程序
  research-snapshot/
    cuda/                                  base3d、各级门、refine、H52
    experiments/
      cheap_phase_gate_20260722/           固定相位模型
      progressive_octave_gate_20260722/    渐进相位模型
      front_26_15_n10_250k_20260723/       精确最终 plan 与适配脚本
      base3d_staged_distribution_20260723/ 长尾模型脚本
      base3d_distribution_comparison.../   实测绘图数据生成器
    scripts/                               原研究构建与复核脚本
    src/main/java/mcseed/terrain/          官方 preliminary 复核器
```

最终复核器直接复用另一个案例中的
[`LocalChunkSpikeVerifier.java`](../../ice-spike-height/src/reference/java/mcseed/LocalChunkSpikeVerifier.java)
及共享的官方 JAR 局部流水线，不重复复制。

## 文件政策

这里不保存 Minecraft JAR、Mojang 依赖库、生成世界、CUDA 二进制或构建产物。
收录的源码没有第三方版权头，是为本研究独立编写的。别人提供但来源和许可未知的
`old program.c` 没有收入仓库。搜索设计参考了
[MinecraftAtHome/COMMISSION](https://github.com/MinecraftAtHome/COMMISSION)
中的一些思路，但没有复制该仓库的源码。最终主线也没有使用可选的 Cubiomes
派生气候代理，因此这里没有复制它。

另见仓库的 [NOTICE](../../../NOTICE.md) 与
[MIT License](../../../LICENSE)。
