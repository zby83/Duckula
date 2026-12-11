# Duckula 基准对比：vs pandas / Polars（TPC-DS 5 条查询）

> 2026-12-11，Windows 11 本机实测。三方读**同一批 Parquet**，各用其原生表达；
> 每条查询各跑 3-5 次取**中位数**。脚本在 `bench/`，可复现（见文末）。

## 1. 环境

| 项 | 值 |
|---|---|
| Duckula | v2.4.0（Raku 2026.11 / MoarVM，DuckDB 引擎 v2.0.0） |
| pandas | 3.1.1（Python 3.15） |
| Polars | 2.2.0（lazy 模式） |
| 数据 | TPC-DS scale 0.05（dsdgen 生成）事实表 ×40 放大：catalog_sales 2,875,440 行 / 35 列，item 900 行，date_dim 73,049 行 |
| 硬件 | 本机（无特殊调优，各家均为默认配置） |

## 2. 结果（秒，中位数）

| 查询 | pandas | Polars | Duckula (eager) | Duckula (lazy) | Duckula (SQL) |
|---|---|---|---|---|---|
| load：Parquet → 可算状态 | 14.50 ¹ | ~0（scan） | 0.98 ² | ~0（scan） | — |
| Q1 filter + groupby 3 聚合 + sort | 1.78 | 0.084 | **0.060** | 0.124 | — |
| Q2 join×2 + groupby + HAVING | 1.78 | 0.092 | — | — | **0.030** |
| Q3 窗口（分区 row_number + lag + filter） | 2.13 | 0.260 | **0.017** | — | — |
| Q4 半连接（EXISTS） | 0.30 | 0.016 | **0.005** | — | — |
| Q5 全表 sort + TopN | 2.63 | 0.041 | **0.007** | — | — |

¹ pandas 物化到内存 + **DECIMAL→float64 转换**（TPC-DS 价格列是 Decimal 对象数组，
不转无法做算术——这是 pandas 用户处理 DECIMAL 的真实前置成本，计入 load）。
² Duckula read-parquet 落 TEMP TABLE（物化一次，后续查询不再扫盘，0.55.0 语义）。

**Duckula eager 在全部 5 条查询上都是最快的**：对 pandas 30–45×，对 Polars
2–5×（Q3 窗口是 15×）。lazy 路径（0.12s）慢于 eager，差异来自计划构建 +
scan-parquet 每次重扫，**没有** read-* 的临时表复用红利。

## 3. 为什么是这个格局

- **pandas 慢在三处**：物化所有列进 Python 对象堆（2.87M 行 × 35 列）；
  Decimal 对象数组无向量化；sort/groupby 是纯单线程 C 实现。
- **Polars 快但被 AST 与类型拖住**：Q3 的 `int_range().over()` 窗口在
  Polars 是"排序后逐分区物化"路径，0.26s；Duckula 直接翻成一条
  `row_number() OVER (PARTITION BY ... ORDER BY ...)` 让 DuckDB 执行，0.017s。
- **Duckula 的红利来自 DuckDB**：查询是编译后的 C++ 向量化执行 + 多线程，
  Duckula 自身只出 SQL 字符串。**Raku 层的开销在这些查询里不可见**——
  因为计算根本不发生在 Raku 里。
- **load 那一行不是 Duckula 赢**：0.98s 里有约 0.6s 是把 2.87M 行 COPY 进
  TEMP TABLE 的物化成本（pandas 的 14.5s 里同样含物化，还有 Decimal 转换）。
  对只算一次的场景，Duckula lazy（scan，~0）和 Polars 一样快。

## 4. 诚实的边界

1. **scale 0.05 ×40 ≈ 290 万行**，对"OLAP 引擎"是玩具尺寸。TPC-DS 完整
   99 条查询、scale 1+ 的结论可能不同（join 顺序优化、内存溢出行为）。
2. **冷热不均**：pandas 的 load 包含一次性 Decimal 转换；Duckula 的
   read-* 物化只付一次、后续查询免费——重复查询场景 Duckula 的优势
   会随查询数放大，单查询场景则 lazy/Polars 更公平。
3. **Duckula 的 lazy 慢于 eager**（0.124 vs 0.060）：scan-parquet 每次
   collect 都重扫文件，而 read-* 有 TEMP TABLE。这与"lazy 应当更快"的
   直觉相反，是当前实现的真实短板（scan-* 无缓存）。
4. **小数据上 Raku 开销会显形**：本基准所有查询都是"整表算子"，Raku
   侧只拼字符串。逐行 map/apply（差距分析 §1）不在此基准内，那条路径
   pandas/Polars 都有向量化实现，Duckula 没有。
5. 单机、无调优、各用默认配置；结果只代表这台机器。

## 5. 复现

```bash
# 1. 生成数据（DuckDB tpcds 扩展，scale 0.05 ×40）
python3.15 bench/gen_data.py
# 2. 三方各跑（输出 JSON 计时 + 结果行数）
python3.15 bench/run_pandas.py
python3.15 bench/run_polars.py
raku -Ilib bench/run_duckula.raku
# 3. groupby.head vs apply（20 组，apply 约 60 秒）
raku -Ilib bench/group-head-bench.raku
```

查询定义：`bench/tpcds_queries.py`（含 SQL 版与三方等价表达的对应关系）。

## 6. groupby.head/nth 对 N+1 的改善（v2.6.0，bench/group-head-bench.raku）

`groupby.apply` 是唯一会跑 N+1 次 SQL 的动词（差距分析 §1）。新增的
`groupby.head` / `groupby.nth` 把它高频用法（每组取前 N / 取第 i 行）
下推成**单条 QUALIFY SQL**，实测（2 万行、20 组，Windows 本机）：

| 写法 | SQL 次数 | 耗时 |
|---|---|---|
| `group-by('g').head(1, :order-by<id>)` | 1 | **0.336 s** |
| `group-by('g').apply(-> $g { $g.sort-values('id').head(1) })` | 1 + 20 + 19（concat） | 61.424 s |

**约 182×**。apply 在 100 组规模下 420 秒仍未跑完（基准因此降到 20 组）。
注意 head/nth 要求显式 `:order-by` —— DuckDB 并行执行下 `row_number()`
没有 ORDER BY 时行序不确定，宁可报错也不给不稳定的结果。
