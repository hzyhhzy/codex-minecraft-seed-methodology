# 保留的数据

> **[English](README.md)**

- [`verified-topY304.csv`](verified-topY304.csv) 保存 23 条精确阳性结果。
  `topY=304` 是方块坐标；面向人的文档称为高 305。
- [`search-summary.json`](search-summary.json) 以便于程序读取的形式保存经过
  审计的搜索量和最终阶段耗时。
- [`base3d-dense-tail-summary.csv`](base3d-dense-tail-summary.csv) 是估计
  高 306 时使用的精简理论长尾网格。
- [`base3d-distribution-comparison.json`](base3d-distribution-comparison.json)
  保存分布对比图所用的实测分箱数据。

结果产率来自一条持续调整、而且有意允许漏检的流水线，不能当作均匀随机种子的
无偏概率。理论长尾是模型结果，其不确定性见
[`../THEORY.zh-CN.md`](../THEORY.zh-CN.md)。
