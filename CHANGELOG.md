# 变更记录

## 2.8.2（2026-12-17）

**Reku 全量格式化 + 版本号同步。**

- 用 `reku fmt . --write` 格式化 36 个 Raku 源文件（`lib/` 与 `t/`），
  仅空白/缩进/换行调整，行为不变；`reku check .` 通过。
- 补齐 `lib/Duckula.rakumod` 的 `$VERSION` 与 `META6.json` 同步：
  2.8.1 只改了 `META6.json`，模块内版本号仍停在 `2.8.0`。

验证：68 文件 2279 项测试 0 失败。

## 2.8.1（2026-12-15）

**性能修复：数据规模 slurpy 的 where 校验从 O(n) 降到 O(1)。**

2.8.0 给全部 slurpy 补了 `where { @x.all ~~ Any }` 约束，对列名/绑定参数这类
小列表无感，但 `insert` / `map` / `frame` / `reindex` 的 `@rows`/`@values`
是数据规模参数——junction 逐元素校验实测 10 万元素 6ms、290 万元素 166ms
一次调用。这 13 处改为 O(1) 的容器级校验 `where { @x ~~ Positional }`，
语义不变（对数组恒真），审计约束照旧成立。

验证：68 文件 2279 项测试 0 失败。

## 2.8.0（2026-12-15）

**全量签名补齐（strict-all 审计）+ Reku 类型检查漏检修复。**

- **32 模块 371 处签名标注**：公开方法/导出 sub 全部补上参数类型与返回类型
  （`Str:D` / `Int:D` / `Callable:D` / `Mu $x where {…}` / slurpy `where` 约束），
  编译循环无法引用类型处（如 `Accessor`→`Series`、`GroupBy`→`Frame`）用 `Any`
  兜底。行为不变，API 契约从「裸参数」变为显式类型。
- **Reku fork 类型检查修复**：`plan-filter` / `plan-limit` 返回标注改为具体子类
  `Duckula::Plan::Filter` / `Duckula::Plan::Limit`；`ExcelRead` 的
  `python-command` 拆成 `python-available(--> Bool)` + `python-command(--> List)`，
  `python-csv-cache` 返回域改为 `Str`（失败返回未定义的 `Str`，不再把 `Nil`
  coerce 成 `Any` 类型对象）。
- 补齐过程中顺手修掉两处真实缺陷：`RowsView.pull-one` 返回 `IterationEnd`
  （`--> Any` 会运行时 TypeCheck 崩）、`Arrow.chunks` 的 `&code` 调用未随
  `Callable:D` 化更新。

验证：35 模块全部编译通过；全量测试 68 文件 2279 项 0 失败。

## 2.7.1（2026-12-11）

**打包修复：META6 provides 补登记 `Duckula::Feature`。**

v2.4.0 新增 `lib/Duckula/Feature.rakumod` 时漏写 META6 的 provides 条目，
导致 `-Ilib` 本地跑测试正常，但 `zef install` 装出的包缺该模块，下游
`use Duckula` 报「Could not find Duckula::Feature」。补条目后安装、测试、
下游脚本（supp-med）实跑全部通过。纯打包修复，无代码行为变化。

## 2.4.0（2026-12-11）

**D4 API 缺口补齐：造表与特征工程（对标 pandas）。**

新增 `lib/Duckula/Feature.rakumod`（纯 SQL 构件层，只拼字符串、不引用
`Frame` 类型）与一批 `Frame` / `LazyFrame` / `Session` / `Series` 方法：

- `Session.frame(@names, @rows, :%types)` / `frame(@hash-rows, :%types)`：
  从 Raku 值造表，逐格 `CAST`；哈希行列序按 `keys.sort`，缺键补 NULL；
  Raku 的 `[[1,'x'],[2,'y']]` 是平坦列表，元素数能整除列数时自动 `rotor`
  切行，否则报错而不是猜；
- `Frame.get-dummies` / `LazyFrame.get-dummies`：独热编码，`:prefix` /
  `:sep` / `:drop-first` / `:dummy-na`（`dummy-na` 无论有无 NULL 都加
  `<col>_nan`，与 pandas 一致）；
- `cut` / `qcut`：等宽分箱与等频分箱。等宽时第一箱强制左闭（否则
  `:bins(4)` 会丢掉最小值）；`qcut` 分位点重合时按 pandas 口径报错，不
  静默少切几箱；
- `interpolate`：线性插值，窗口函数 `last_value … IGNORE NULLS` +
  `first_value … IGNORE NULLS` 求两侧锚点，前导/尾随 NULL 不补（pandas
  默认）；`:order-by` 指定推进顺序；
- `transpose`：首列 `index` 装原列名，其余列名是行号，值统一转字符串；
  默认 `:max-rows(1000)`，超限报错；
- `Frame.nunique`：每列去重计数，默认不计 NULL；
- `Frame.assign`：`assign(c => 7)`、`assign(('c' => Expr))` 或 Callable
  都收；同名覆盖；
- `Frame.to-markdown`：Markdown 表格，数字列右对齐，NULL 是空格子；
- `Series.factorize`：返回 `codes` / `uniques`，`codes` 为 0 起的首现序号，
  `:sort` 先按值排序，NULL → -1。

eager / lazy 两条路径行为一致；`t/51-v240-features.rakutest` 55 项回归。
新增 `docs/GAP-ANALYSIS.md`（与 pandas / Polars 的差距审计，§10 记本次收口），
COOKBOOK 新增 §15（98 个可执行代码块）。

## 2.3.0（2026-12-08）

**声明式清洗流水线 `clean`（对标 etlite 的 `clean --trim/--cast/...`）。**

`Frame.clean` / `LazyFrame.clean` 一次串起常见清洗，生成**一条** SQL，按固定
顺序生效：

- `:trim`：所有文本列去首尾空白（非文本列不动）；
- `:cast(%( col => 'TYPE' ))`：逐列 `CAST`，类型名走白名单校验；
- `:coalesce(%( col => 值 ))`：逐列填默认值（值经 `sql-literal`，不拼 SQL 文本）；
- `:rename(%( old => 'new' ))`：改名，校验目标非空、不重复、不撞已有列；
- `:drop-cols(...)`：删列；
- `:drop-null(...)`：任一指定列为 NULL 则删行；
- `:dedup(...)`：按键去重，保留每组首行、保持行序。

顺序固定：trim → cast → coalesce → rename → drop-cols → drop-null → dedup；
`drop-null` / `dedup` 按**改名后**的输出列名工作。惰性路径在 `:trim` 时对已编译
SQL 做一次 DESCRIBE 取列类型（和 `schema` 一样只问 schema）。

底层为纯 SQL 构建器 `Duckula::Clean::clean-ops-sql`，eager / lazy 共用一个实现，
保证结果一致。本方法不做索引元数据维护。

测试：`t/62-clean-pipeline.rakutest`。

## 2.2.0（2026-12-08）

**数据清洗函数（Expr 级）+ 宏 / UDF 注册。**

`Duckula::Expr` 新增一组纯 SQL 拼装、不执行的清洗方法，eager `Frame` /
`LazyFrame` / `Series` 三条路径行为一致（保留列白名单、标签、聚合与窗口标志）：

- 文本归一：`normalize-space`（全角空格转半角、压缩连续空白并去首尾）、
  `remove-whitespace`、`normalize-fullwidth`（全角 ASCII/数字转半角）、
  `remove-zero-width`（ZWSP/ZWNJ/ZWJ/WORD JOINER/BOM）、`normalize-digits`
  （只保留 0-9）；
- 空值/脱敏/截断：`null-if-blank(*@sentinels)`（空白、空串、哨兵值转 NULL，
  大小写不敏感）、`mask(:keep-left, :keep-right, :char)`、`clip($lo, $hi)`；
- 类型转换：`try-cast($type)`（非法值转 NULL）、`to-number`（去千分位/货币符/
  空白）、`to-date($format)`（`try_strptime` 解析失败转 NULL）；
- 值映射：`map-values(%map, :$default)`（未命中且有默认值时用默认值，否则保留原值）。

新增宏 / UDF 注册（`Duckula::Session`）：

- `register-macro($name, :$params, :$body, :$replace)`：对应当前连接
  `CREATE [OR REPLACE] MACRO`；宏名与参数名走标识符白名单；
- `drop-macro($name)`：`DROP MACRO IF EXISTS`，不存在时静默；
- `list-macros()`：返回当前库/当前 schema 下用户宏的 Frame；
- `Duckula::Expr::udf($name, *@args)`：把已注册宏（或 DuckDB 函数）当 Expr 调用。

宏体是 SQL 表达式而非 Raku 回调，只接受可信定义；文件库中的宏持久化，内存库中
随连接消失。

测试：`t/60-clean-helpers.rakutest`、`t/61-udf-macro.rakutest`。

## 2.1.0（2026-12-03）

- `Duckula::Expr` 新增 `year` / `month` / `day` / `age`：
  `col('出生日期').year.alias('出生年')`、`col('出生日期').age.alias('年龄')`；
- 文本日期（如 SQLite 的 `TEXT`）自动 `CAST(... AS DATE)`，NULL 仍为 NULL；
- `age` 默认参考今天，也可传 `Date` / `DateTime`；
- `t/06-expr.rakutest` 增加 8 项日期分量与周岁用例。

## 2.0.0（2026-12-03）

**Breaking：`version()` 不再导出。** 1.0.1 的命名空间修正按破坏性变更重新发布；
旧的 `use Duckula; version()` 需改为 `Duckula::version()`。

同时修正 SQLite 直读直写的边界：

- 同一默认别名先读后写会自动 `DETACH` 后以可写重挂，不再要求手动 detach；
- 表存在性按 SQLite 大小写不敏感规则判断，`T` 与 `t` 视为同一张表；
- 同一 SQLite 文件换别名重复挂载会被拒绝，避免 SQLite 层开第二个句柄；
- `append` 指向不存在的文件会在挂载前报错，不再留下 0 字节文件；
- `LIST` / `STRUCT` / `MAP` / `UNION` / `ARRAY` 列在写入前直接拒绝，
  需先转 JSON/VARCHAR；`DECIMAL` 等标量按 SQLite 动态类型落成 `VARCHAR`；
- `t/59-sqlite.rakutest` 扩展到 45 项（Windows）/49 项（Linux）。

## 1.1.0（2026-12-03）

**SQLite 直读直写。** 新增 `Duckula::SQLite`，把 DuckDB 的 `sqlite_scanner`
扩展包成 Duckula 入口：

- `read-sqlite-table` / `scan-sqlite-table` / `read-sqlite` / `attach-sqlite` /
  `detach-sqlite`，Session 与模块级两套入口；
- `to-sqlite` 覆盖 Session / Frame / LazyFrame，`if_exists` 三态
  fail / replace / append；
- 默认只读挂载；写时自动以可写模式 `ATTACH ... (TYPE SQLITE)`；
- 路径走 `sql-literal`、别名/表名走 `quote-ident`，沙箱会话拒绝挂载；
- 扩展首次使用 `INSTALL sqlite`（联网，之后走本地缓存），`:install(False)`
  只尝试 `LOAD`；
- `t/59-sqlite.rakutest` 27 项。

## 1.0.1（2026-12-03）

**命名空间修正。** `version()` 不再从 `Duckula` 导出，改用 `Duckula::version()`。
裸 `version()` 会注入调用方命名空间，和 REPL / rakuish 的同名函数相互遮蔽。

- 行为不变：仍返回 `Version`，可直接 `>=` 比较；
- 旧的 `use Duckula; version()` 调用需改成 `Duckula::version()`；
- `t/00` / `t/55` 的版本门槛断言同步改为完全限定形式。

## 1.0.0（2026-12-02）

**首个正式版。** 行为与 `0.60.1` **完全一致**，只改版本号、补本文档并冻结公共 API。

从 0.49.0 起的稳定性工作（详见 `ARCHITECTURE.md` §8.56–§8.70、`HANDOFF.md`）：

- 0.49.0–0.51.1：修掉 26 条隐患——共享连接的临时视图串数据、lazy 排序键被换、
  `Expr` 丢窗口/聚合标志、Rat 精度、写后抛错、`close` 后静默重开、ARRAY/UNION
  解码、Excel 大整数与 NULL、Excel 非法 XML、Arrow IPC 可空布尔写坏（含上游
  `Arrow::IPC` 0.1.3 修复）。
- 0.50.0：生命周期改为视图引用计数（`ViewRef` + `%!view-refs`），`drop-views`
  默认保护活引用、`:force` 确定性清理；`:sandbox` 拒绝 `write-ipc` 与借用连接。
- 0.52.0：一批"静默出错"改成当场报错（iloc 行号、unpivot NULL、asof 毫秒容差、
  `sql-literal` 微秒、`read-arrow(:name)` 撞名、缓存指纹加 ctime、Excel 原生兜底）。
- 0.53.0：`Series` 五个聚合重新下推 SQL（1M 行 0.80–5.37 s → 0.006–0.061 s）。
- 0.55.0：输入文件第一次读即落连接级临时表，派生查询不再重扫盘（issue IKYJSY）。
- 0.56.0：`Expr` 补 median/abs/round/is-null；`LazyFrame` 补物化桥方法；
  入口拒绝未知命名参数；`fill-nulls`/`with-column` 保列序；iloc 越界报错。
- 0.57.0：字符串裁剪/拼接、`uuid`/`uuid-v7` 助手。
- 0.58.0 / 0.59.0：可选的 `Duckula::SetOps`——`∈`/`∉` 与表算子
  `∪`/`⊎`/`∩`/`∖`/`⊍`，以及包含判断 `⊆`/`⊂`/`⊇`/`⊃`/`⊄`/`⊅`。
- 0.59.1：`with-columns` 合并投影（120 列 build 5.659 s → 0.017 s）、原生
  Arrow IPC stream 路径真正生效。
- 0.60.0：`pivot`/`pivot-table` 多键、`melt` 别名。
- 0.60.1：缺文件与 sheet 名超长的入口毛刺。

### 兼容性

- 公共 API 冻结；后续版本只做向后兼容的增补与修复。
- 依赖：`DB::DuckDB` 1.4.3+、`Alien::Libduckdb` 1.2.2+、`Arrow::IPC` 0.1.3+、
  `Compress::Zlib::Raw` 1.0.1+、`DB` 0.5+。
- 已知格式边界（记录不修）：xlsx 数值单元格是 IEEE double（>2^53 丢精度）、
  尾部全 NULL 行不被 xlsx 视为数据、0 行 JSON 无 schema。

### 验证

- Windows：59 文件 2024 项 0 失败；WSL FedoraLinux-45：59 文件 2024 项 0 失败。
- `tools/check-cookbook.raku`：88/88；`zef install .` 1.0.0 通过。
