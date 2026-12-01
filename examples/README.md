# Duckula 示例

三个可运行的脚本，都不依赖外部数据文件（数据用 SQL `VALUES` 现造）：

| 文件 | 内容 |
|---|---|
| [`setops.raku`](setops.raku) | `Duckula::SetOps`：`∈` / `∉` 表达式，`∪` / `⊎` / `∩` / `∖` / `⊍` 表算子，`⊆` / `⊂` / `⊇` / `⊃` 包含判断，以及 NULL、空集合、重复行的语义 |
| [`pandas-api.raku`](pandas-api.raku) | pandas 风格：`head` / `select` / `drop` / `rename` / `filter` / `with-column` / `sort-values` / `group-by().agg()` / `value-counts` / `join` / `fill-nulls` / `to-csv` ↔ `read-csv` |
| [`polars-api.raku`](polars-api.raku) | Polars 风格：`$df.lazy` 搭计划、`explain` 看 SQL、`collect` 才执行；惰性 `filter` / `select` / `with-columns` / `group-by().agg()` / `sort-values` / `head` / `LazyFrame.sql` |

运行（在仓库根目录）：

```powershell
C:\rakudo\bin\raku.exe -Ilib examples\setops.raku
C:\rakudo\bin\raku.exe -Ilib examples\pandas-api.raku
C:\rakudo\bin\raku.exe -Ilib examples\polars-api.raku
```

三份脚本都只读、没有副作用（`pandas-api.raku` 的 CSV 往返写在系统临时目录并删掉）。

## 三套写法对照

| 意图 | pandas | Polars | Duckula |
|---|---|---|---|
| 读 CSV | `pd.read_csv(p)` | `pl.read_csv(p)` | `$d.read-csv(p)` |
| 选列 | `df[['a','b']]` | `df.select('a','b')` | `$df.select('a','b')` |
| 过滤 | `df[df.a > 1]` | `df.filter(pl.col('a') > 1)` | `$df.filter(col('a') > 1)` |
| 新增/覆盖列 | `df.assign(c=...)` | `df.with_columns(...)` | `$df.with-column(...)` / `with-columns(...)` |
| 分组聚合 | `df.groupby('k').agg(...)` | `df.group_by('k').agg(...)` | `$df.group-by('k').agg(...)` |
| 排序 | `df.sort_values('a', ascending=False)` | `df.sort('a', descending=True)` | `$df.sort-values('a', :desc)` |
| 连接 | `df.merge(other, on='k', how='left')` | `df.join(other, on='k', how='left')` | `$df.join($other, on => 'k', :how<left>)` |
| 惰性 | —（`pd.eval` 不算） | `df.lazy()...collect()` | `$df.lazy...collect` |
| 集合成员 | `df[df.a.isin([...])]` | `df.filter(pl.col('a').is_in([...]))` | `$df.filter(col('a') ∈ (...))`（`use Duckula::SetOps`） |

## 说明

- 这里的 `∈` / `∉` / `∪` / `⊆` 等来自可选的 `Duckula::SetOps`；不 `use` 它就不导出，核心 API 不变（见 ARCHITECTURE §8.68）。
- `examples/` 里另有几份本地实验脚本（补充医疗计算、ibis 对照）没有入库，它们依赖各自的外部数据/环境，不属于示例集。
