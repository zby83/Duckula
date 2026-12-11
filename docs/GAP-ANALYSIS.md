# Duckula 与 pandas / Polars 的差距分析

> 基于 v2.3.0 逐模块核对源码得出（v2.4.0 把 D4 的 API 缺口补上了，见 §10）；
> 每条都标注了依据（源码文件 / 文档章节），不是凭印象写的。
> 结论先行：**API 面已经相当完整，差距集中在 ①可编程性、②IO 参数面、
> ③join 语义、④类型系统边界、⑤性能叙事 五处。**

---

## 0. 项目现状速览

| 项 | 值 |
|---|---|
| 版本 | 2.4.0（首个正式版 1.0.0 冻结公共 API） |
| 规模 | lib/ 40 个模块；t/ 64 个测试文件、2211 项断言、0 失败（Windows 87.9 s） |
| 定位 | DuckDB 之上的关系算子层 + 表达式层；**不拥有任何一行数据**，层间只传 SQL 字符串 |
| 引擎 | DB::DuckDB 1.4.3（DuckDB v2.0.0），零拷贝列读经 ColumnView |
| 依赖 | Arrow::IPC 0.1.3+、Alien::Libduckdb 1.2.2+、Compress::Zlib::Raw、DB 0.5+ |

已有能力（核对过方法表）：

- **表达式**：算术/比较/字符串/日期分量（year/month/day/age）/清洗函数
  （v2.2.0：normalize-space、try-cast、to-number、map-values、mask 等 15 个）；
- **Frame 算子**：filter/select/with-column(s)/sort/limit/slice/join
  （inner/left/right/full/semi/anti/cross）/merge-asof/group-by
  （agg/transform/apply/head）/窗口全套（rolling/expanding/ewm/rank/
  shift/over）/pivot/unpivot(melt)/explode/get-dummies/unique/sample/describe/crosstab；
- **Series**：Raku 协议迭代、算术/比较方法（.gt/.lt 形式）、.str/.dt/.cat
  访问器、聚合（已下推 SQL）、rank/nunique/quantile/factorize/cut/qcut；
- **Index**：真 Index/MultiIndex（v0.28.0），set-index/xs/swaplevel/droplevel/sort-index/reindex；
- **IO**：read-csv/parquet/json/excel、read-sql/sqlite、to-csv/parquet/json/excel/markdown、
  Arrow IPC 双向（file/stream/buf）、Excel 原生兜底（0.55.0 起输入文件只扫一次落临时表）；
- **v2.3.0 clean 流水线**：trim→cast→coalesce→rename→drop-cols→drop-null→dedup 一条 SQL；
- **SetOps**（可选）：Raku 原生 `∈/∪/∩/⊆` 编译成 SQL 集合运算。

架构上的核心优势（pandas 没有、Polars 部分有的）：
**filter/join/groupby/window 全部由 DuckDB 执行器完成，大表永不物化进宿主语言**；
LazyFrame 做结构融合（相邻 filter 合并、互不依赖的 with-columns 合并成一层 SELECT，
120 列 build 5.659s → 0.017s）。

---

## 1. 可编程性：最大的一堵墙（差距 ★★★★★）

自定义逻辑只有两条路：SQL 宏（`register-macro`，宏体**必须是 SQL 表达式**，
不能是 Raku 回调）和逐行 Raku 循环。

| 能力 | pandas / Polars | Duckula 现状 | 依据 |
|---|---|---|---|
| 自定义函数 | Python 原生回调，可调任意库 | 只有 SQL 宏；无 Raku 回调型 UDF | Session.register-macro 注释："宏体是 SQL 表达式而非 Raku 回调" |
| map / apply 逐行 | 向量化（np.where）或批量执行 | **逐元素过 Raku 循环**，N 行数据逐个装箱 | Frame.rakumod:2335 起 apply；ARCHITECTURE §1596 "N 行数据过一遍 Raku，不是向量化路径" |
| groupby.apply | 单次执行 | **N+1 次 SQL**（DISTINCT 取组键 → 每组一次查询 → concat） | GroupBy.rakumod:232 起，自注 "数据量大时优先用 transform"；ARCHITECTURE §1446 代价表 |
| 绘图 | matplotlib/seaborn 生态 | 无 | 全库无 plot 相关代码 |
| Excel 输出样式 | 样式/公式/合并单元格 | 无样式、无日期格式、无合并单元格 | ARCHITECTURE:1555 |
| notebook 集成 | Jupyter 原生 | 依赖独立的 Rakuish 内核项目 | HANDOFF §52-rakuish-boundary |

**为什么难**：Raku 没有 NumPy 级别的向量计算生态，"回调里跑 Python 库"
这条路在 Raku 里没有等价物。可做的缓解：
1. `groupby.apply` 去 N+1 —— 大多数用法（每组过滤/每组 topN）可改写成
   窗口函数单条 SQL，至少提供 `groupby.filter` / `groupby.head` / `groupby.nth`
   这类高频场景的下推版；
2. map 走 SQL 表达式翻译（常见 lambda 模式：条件映射、字典映射已有 map-values），
   文档引导用户少用逐行 apply。

---

## 2. IO 参数面：read-csv 几乎没有参数（差距 ★★★★☆）

`Session.read-csv` 的实现就是 `read_csv_auto(path)`，并且
`reject-named(%extra)` **拒绝一切命名参数**：

```raku
method read-csv(Str:D $path, *%extra --> Duckula::Frame) {
    reject-named(%extra, 'read-csv');
    self!read-file('csv:' ~ input-fingerprint($path),
        'SELECT * FROM read_csv_auto(' ~ sql-literal($path) ~ ')');
}
```

| 参数 | pandas read_csv | Duckula |
|---|---|---|
| sep / delimiter | ✅ | ❌ 固定自动探测 |
| encoding | ✅ | ❌ |
| dtype / converters | ✅ | ❌ |
| na_values | ✅ | ❌ |
| header / names | ✅ | ❌ |
| usecols | ✅ | ❌（可用 select 事后裁，但要先全扫） |
| nrows / skiprows | ✅ | ❌ |
| parse_dates | ✅ | ❌ |
| quoting | ✅ | ❌ |
| chunksize（迭代器） | ✅ | ❌（只有一次性 read + Frame.chunks） |

而 DuckDB 的 `read_csv` 本身支持
`delim/quote/nullstr/columns/types/skip/header/all_varchar` ——
**只是包一层参数透传**，成本极小、日常感知最强。`read-json`
（JSONPath/records 选择）、`read-parquet`（行组裁剪/二进制列选择）同理。

附带问题：`read-*` 落 TEMP TABLE 的策略（0.55.0，为修"重复扫盘"）
对超大文件意味着数据在内存里多住一份 —— ARCHITECTURE 已自注
"超大文件请用 scan-*"，但 scan-* 没有参数透传，也无法控制这份缓存的存废。

---

## 3. Join 语义缺件（差距 ★★★☆☆）

`Frame.join` 只有 `:on / :how / :suffix` 三个参数（Frame.rakumod:1165）：

| 参数 | pandas merge | Duckula | 影响 |
|---|---|---|---|
| `:validate` | ✅ 一对一/一对多校验 | ❌ | 静默多对多膨胀无防护 |
| `:indicator` | ✅ `_merge` 列 | ❌ | 行来源分析需手写 anti/semi 组合 |
| `:left_on` / `:right_on` | ✅ 独立命名 | ⚠️ 只能用 Pair 挤在 `:on` 里 | 语义等价、写法不同 |
| `:suffixes=(l, r)` | ✅ 双侧后缀 | ⚠️ 只给冲突右列加 `_right` | **有意的设计取舍**（ARCHITECTURE §8.7：比 pandas 贴近直觉），但与 pandas 代码互译时必踩坑 |
| `how='cross'` 后接 on 过滤 | ✅ | ✅ 有 cross | OK |
| merge_asof tolerance/direction/by | ✅ | ✅ backward/forward 下推原生 ASOF；nearest 走代价更高的距离排序 | nearest 性能差距 |

另：`concat` 不支持 `:axis`（竖向拼接是唯一行为，COOKBOOK:1636 已列为已知报错）；
`merge_asof` 是独立方法而非 merge 的 how 选项（pandas 互译时注意）。

---

## 4. 类型系统边界（差距 ★★★☆☆）

- **Categorical 是"假"的**：SQL 侧统一存 VARCHAR，类别顺序只存在
  Dtype 元数据里（Dtype.rakumod:8-27）。没有字典编码 → 没有内存收益、
  没有 `cat.codes`、没有 ordered comparison 语义。pandas 的 category
  和 Polars 的 Categorical 在这里都只是标签。
- **不可写类型**：`Interval` 写出直接拒绝（Appender 不支持
  VARCHAR→INTERVAL，ARCHITECTURE:1101）；Duration 落成 BIGINT（丢单位语义）；
- **不可读类型**：`FixedSizeList` / `Union` / `RunEndEncoded` 读入未做，
  项目自己列为"收益递减项"（ARCHITECTURE §10 路线图末尾）；
- **无 complex / 无 nullable dtype 隔离**（nullable 标记存在 Dtype 元数据，
  但 SQL 侧同为底层类型，语义与 pandas 的 Int64Dtype 不对等）。

---

## 5. 性能与执行模型（差距 ★★★☆☆，且无数字背书）

- **每次取列重跑 SQL**：`Frame.column` 每次重新 query `relation-sql`
  拿新 Result（物化路径消耗游标，ARCHITECTURE §7.1）。Series 链式
  操作每一步都是一次完整查询 —— 小数据上 Raku 调用开销 + 重复 SQL
  会明显慢于 pandas 的内存操作；
- **查询无 streaming 选项**：DuckDB 支持 `SET streaming` / 部分聚合，
  Duckula 未暴露；LazyFrame.collect 是一次性物化；
- **索引对齐是浅的**：Index 是标签元数据，没有 pandas 那种
  "两个 Series 运算按索引自动对齐"的语义（Series.combine-first /
  reindex 有，但普通算术不对齐）；
- **无公开基准**：README/ARCHITECTURE 全文没有一条与 pandas/Polars
  的对比数字。目前性能叙事完全靠"DuckDB 背书"，项目内记录过的
  唯一性能数据是 Series.sum 下推（1M 行 0.80–5.37s → 0.006–0.061s）
  和 with-columns 合并投影（5.659s → 0.017s），都是自我对比。

---

## 6. 工程与生态（差距 ★★★☆☆）

| 项 | pandas/Polars | Duckula |
|---|---|---|
| CI | GitHub Actions 全矩阵 | **无**（HANDOFF §3 明确写"剩余只有 CI 接线"；测试靠本机 Windows + WSL 双跑） |
| 文档 | 站点 + cookbook + API ref | README/COOKBOOK/ARCHITECTURE 三份 markdown，无站点；COOKBOOK 88 块示例有脚本校验（这点很强） |
| 发布 | PyPI/conda | zef + gitee 单仓库 |
| 品牌背书 | 数十/数百贡献者 | 单作者 |
| 错误消息质量 | 一般 | **优于均值**（列名+类型的报错、X:: 类异常、§8.x 全记录） |

---

## 7. 小落差（★☆☆☆☆，单独列出备查）

- Series 比较运算符不能重载（`($s > 100)` 报错，必须 `.gt(100)`）——
  Raku 核心算术 multi 分派冲突导致的有意回避（COOKBOOK:1004），
  对 pandas 用户是高频惊吓点；
- Excel sheet 名限 31 字符、写侧 `[]:*?/\` 拒绝（硬限制，已文档化）；
- JSON 空文件无 schema 不能无损恢复（格式限制）；
- `merge-asof` nearest 方向无原生 ASOF 下推（代价更高但语义正确）；
- pivot 的 `:on` 支持多键是 v0.60.0 才加的（已补齐）。

---

## 8. 建议的补齐优先级

| # | 事项 | 为什么先做 | 工作量 |
|---|---|---|---|
| 0 | ~~D4 API 缺口~~ **✅ v2.4.0 已补齐**（造表 / 独热 / 分箱 / 插值 / 转置 / `assign` / `to-markdown` / `factorize`，见 §10） | 关系算子的"最后一公里" | 已做 |
| 1 | **read-csv/read-json/read-parquet 参数透传** | 包 DuckDB 已有能力；reject-named 改成白名单透传即可 | 小 |
| 2 | **groupby.apply 去 N+1** | 常见用法（每组过滤/topN/每组 head）可改写窗口函数单条 SQL；加 groupby.filter/head/nth 下推版 | 中 |
| 3 | **join 的 :validate / :indicator** | SQL 可实现（前后 COUNT 校验 + CASE WHEN 标注），语义补齐 | 小 |
| 4 | **发布基准对比**（TPC-DS 子集 / airline 数据，vs pandas 2.x / Polars） | 目前性能叙事零数字；也顺带把"何时该用 scan-*"讲清楚 | 中 |
| 5 | **Series 比较语法糖**（先只做与标量的 > < >= <= 返回 Bool Series） | 高频惊吓点，COOKBOOK 里专门列了报错 | 小-中 |
| 6 | CI 接线（GitHub Actions 或 gitee Go） | HANDOFF 一直挂着的事；基础测试脚本已有（tools/run-tests.raku） | 小 |
| 7 | Interval / FixedSizeList 读写 | 项目自评收益递减，最后做 | 大 |

---

## 9. 一段话总结

Duckula 的架构选择（"不拥有数据，只传 SQL"）让它在**关系算子、窗口函数、
大数据不物化**这些核心场景上已经站到了正确的一边，API 覆盖面与
pandas/Polars 的日常交集已完成约八成。剩余差距不是零散的 bug，而是四类
结构性空白：**宿主语言可编程性**（Raku 没有向量生态，逐行回调天然慢）、
**IO 参数面**（read_csv_auto 裸奔）、**语义补件**（join validate/indicator、
真 Categorical）、**工程背书**（无 CI、无基准、单作者）。
前两处靠"包 DuckDB 已有能力"就能补上；后两处需要设计决策，建议先出
RFC 再动手。

---

## 10. v2.4.0 对 D4 的收口（2026-12-11）

本文 §1–§7 列的 API 缺口在 v2.4.0 补掉一批，实现见
`lib/Duckula/Feature.rakumod` 与 ARCHITECTURE §8.72，回归
`t/51-v240-features.rakutest` 55 项（eager / lazy 双路径）。

| pandas | Duckula 2.4.0 | 备注 |
|---|---|---|
| `pd.DataFrame(...)` | `$d.frame(@names, @rows, :%types)` / `frame(@hashes)` | 逐格 `CAST`；哈希行列序按 `keys.sort` |
| `get_dummies` | `get-dummies(@cols, :prefix, :sep, :drop-first, :dummy-na)` | `dummy-na` 无条件加 `<col>_nan`（pandas 语义） |
| `cut` | `cut('col', :bins, :labels, :right, :include-lowest, :name)` | 等宽第一箱强制左闭，避免丢最小值 |
| `qcut` | `qcut('col', :q, :labels, :name)` | 分位点重合时报错（对齐 pandas "Bin edges must be unique"） |
| `interpolate` | `interpolate(@cols, :order-by)` | 双窗口 `IGNORE NULLS`；前导/尾随 NULL 不补 |
| `df.T` | `transpose(:max-rows(1000))` | 超限报错，值统一转 VARCHAR |
| `nunique`（帧级） | `$df.nunique(:!dropna)` | 一列一个计数 |
| `assign` | `$df.assign(c => 标量 | Expr | Callable)` | 具名/位置 Pair 都收，同名覆盖 |
| `to_markdown` | `$df.to-markdown(:limit(20))` | NULL 是空格子，数字列右对齐 |
| `factorize` | `$col.factorize(:sort)` | 首现顺序；NULL → -1 |

仍然不做的：`stack` / `unstack`（`melt` / `pivot` 已覆盖）、
`read_html` / `read_xml` / `read_clipboard` / `read_pickle` / `read_stata` /
`read_sas` / `read_hdf`、`to_html` / `to_latex`、绘图 / `style`、
`memory_usage`、帧级 `concat(axis=1)`、`groupby.rolling`。理由都是「收益低于
维护成本，或 Raku 侧没有对应生态」，不是待办。

注意 §8 的优先级表没变：D4 只是把"日常交集"补到约九成，**真正拉开差距的
仍是可编程性（§1）、IO 参数面（§2）与 CI/基准（§6）**。
