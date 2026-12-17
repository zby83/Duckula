# Duckula 架构设计

> pandas / Polars 风格的 DataFrame API，跑在 DuckDB 上，用 Raku 写。

---

## 1. 定位

一句话：**Duckula 是 DuckDB 之上的关系算子层与表达式层，对外提供 pandas 和 Polars 两种风味的 API。**

明确**不写**的三件事：

| 不写 | 因为已经有 |
|---|---|
| DuckDB FFI / NativeCall 绑定 | `DB::DuckDB::Native`（632 行，C API 全覆盖） |
| 列式内存模型与零拷贝取值 | `DB::DuckDB::ColumnView`（806 行） |
| 计算引擎（filter / join / groupby 的实现） | DuckDB 本身就是引擎，翻译成 SQL 交给它 |

明确**只写**的三件事：

1. **表达式系统**（`col("x") + 1` 这类，惰性构建）
2. **关系算子 → SQL 的编译**（`filter/select/group-by/join/sort/limit`）
3. **三种入口**（pandas 的 eager 风格 + Polars 的 lazy 风格 + 直接写 SQL）

这个边界的意义：**Duckula 不拥有任何一行数据**。数据永远在 DuckDB 的向量里，Duckula 只拥有"下一步算什么"的描述。

---

## 2. 命名

`Duckula` = **Duck** + **Dracula** 的混成词，取自 1988 年 Cosgrove Hall 动画《Count Duckula》（内地译《怪鸭历险记》，92 年江苏台引进）。

选它的四个理由：

- **Duck** 直接指向 DuckDB，比 `Panduck` 之类只含半只鸭的名字更纯。
- 词本身就是混成词，天然隐喻"同时兼容两套 API 的缝合体"。
- 角色设定是家族里的**异类**——素食吸血鬼、不吸血、怕血、讨厌阴森城堡、"不是传统吸血鬼"。这正是"一个不像传统 DataFrame 库的 DataFrame 库"。
- 无命名冲突：`panduck` 已被 DuckDB 官方社区扩展占用（`INSTALL panduck FROM community`），且 npm / crates.io 各有同名包；`Duckula` 干净。

家族命名：`DB::DuckDB`（驱动）→ `App::DuckETL`（ETL 应用）→ `Duckula`（DataFrame API），三者构成 `Duck*` 系列。

---

## 3. 分层

```
┌─────────────────────────────────────────────────────────┐
│ Duckula · 新建                                          │
│                                                         │
│   ┌──────────────────┐      ┌──────────────────┐        │
│   │ Frame / Series   │      │ Expr / LazyFrame │        │
│   │ pandas 风格门面   │      │ 惰性计划 + SQL 生成│        │
│   └──────────────────┘      └──────────────────┘        │
│   ─────────────────────────────────────────────────     │
│   借鉴 DuckETL：Planner 拓扑排序 · SQL 纯函数 · Step 模型 │
└──────────────────────────┬──────────────────────────────┘
                           │  only SQL strings
┌──────────────────────────▼──────────────────────────────┐
│ DB::DuckDB 1.4.3 · 直接 use，零改动                      │
│                                                         │
│  Result · ColumnView   │   Arrow   │  Appender · Parquet │
│  零拷贝列视图           │  零拷贝嵌套│  批量写与落盘       │
└─────────────────────────────────────────────────────────┘
```

关键约束：**层间只传 SQL 字符串和 Result 引用**，不传数据副本。

---

## 4. 直接复用清单（`use` 即可）

| Duckula 需要 | 从 DB::DuckDB 取 | 备注 |
|---|---|---|
| 连接 / 查询 / 执行 | `DB::DuckDB.new(...).connect` → `.query` / `.execute` | 支持 `:stream` 流式结果 |
| 列数据（零拷贝） | `Result.column-views` → `ColumnView` | 数值型直读向量内存 |
| 单列取值 | `Result.column($idx)` | 装箱 Array，慢但通用 |
| 标量聚合 | `ColumnView.sum/min/max/count/mean` | **禁止自己写循环** |
| 窗口切片 | `ColumnView.slice($from, $count)` | 返回新 view |
| 空值判定 | `ColumnView.is-null($i)` | |
| 嵌套类型遍历 | `DB::DuckDB::Arrow` | LIST/STRUCT/MAP 递归，不 stringify |
| 批量写入 | `Appender.append-rows` / `Connection.insert-rows` | |
| Parquet 读写 | `Connection.read-parquet` / `write-parquet` / `parquet-schema` | |
| DBIish 互通 | `DB::DuckDB::Bridge` | 若 Duckula 要暴露到 DB 接口 |
| 元信息 | `Result.names` / `column-types` | 列名与 SQL 类型 |

---

## 5. 借鉴设计（模式复用，非代码复用）

### 5.1 SQL-first + 惰性计划

DuckETL 的 `App::DuckETL::Planner`（553 行）已验证这条路：Step 建模 → 拓扑排序 → 生成 SQL → Executor 执行。

Duckula 照此建模 LazyFrame（v0.9.0 已实现，细节见 §8.11）：

```
LazyFrame.filter(expr)   → 计划节点（不入库）
LazyFrame.group-by(col)  → 计划节点
LazyFrame.sort(col)      → 计划节点
LazyFrame.collect        → 编译成一条 SQL，一次执行
```

红利：
- 零计算代码，`join/groupby/window` 全部由 DuckDB 执行器完成。
- 天然支持 lazy，且能做结构层面的融合（相邻 filter 合并、filter 与 group-by 同层）。
  真正的谓词/列裁剪下推不自己写 —— DuckDB 优化器已经在做，重复实现只是自娱。
- 大表不物化，内存只受 DuckDB 控制。

### 5.2 `App::DuckETL::SQL` 纯函数层（必须复用）

412 行纯函数、无 I/O、无连接句柄：

- `quote-ident(Str)` — 双引号包裹并转义内部 `"`
- `sql-literal($value)` — Bool/Numeric/Str/Positional 的多重分派
- `split-target("schema.table")` — 校验并拆分
- `qualified-target(Str)` — 输出 `"schema"."table"`

原注释明确写了："标识符可含任意字符，Unicode（含 CJK）、空格、引号都安全"。**Duckula 自己拼 SQL 若不复用这套，中文列名一定出事。**

### 5.3 Step 的纯数据建模

`App::DuckETL::Step` 每个步骤都是可 `to-hash` / `from-hash` 往返的纯数据，带 `materialize`（是否落地临时表）与 `depends_on`（依赖）。

Duckula 的计划节点照此建模，白送：序列化、调试打印、跨进程传递。

### 5.4 `from-hash` 白名单校验

`%allowed` 集合 + 未知字段直接 `die`。Duckula 若支持从 JSON / 配置构建 Frame，照抄这个防御式写法。

---

## 6. 明确不继承

| 内容 | 原因 |
|---|---|
| `App::DuckETL::TUI`（2736 行） | 产品形态不同 |
| `App::DuckETL::CLI`（1458 行） | 同上 |
| `augment class` + `MONKEY-TYPING` 的 DSL 扩展 | 能用但脆弱，预编译/多模块场景易炸 |
| `IsolatedRun` 进程隔离 | 与 DataFrame 语义无关 |
| `Store` / `Repo` 元数据层 | ETL 的编排概念，Duckula 不需要 |

---

## 7. 已知坑（动手前必读）

### 7.1 ColumnView 的生命周期（最容易翻车）

`ColumnView` 的指针属于 `duckdb_result`，不是 view 自己。`DB::DuckDB::ColumnView` 的头注释写明：

> The pointers belong to the `duckdb_result`, not to the view. ... Calling `.free` on the result yourself invalidates every view taken from it.

因此 **`Duckula::Series` 若长期持有 ColumnView，必须同时持有 Result 的引用**，否则 GC 掉 Result 就是悬垂指针。

v0.4.0 的实现：`Series` 有两个"保命"属性——`$!result`（钉住 result）与 `$!frame`（来源 Frame，
给 `head` 之类需要重走 SQL 的操作）。`Frame.column` 每次都会重新 `query` 一次 `relation-sql`
拿新 Result，因为物化路径已经消耗掉上一个结果集的游标。

另外：`DB_DUCKDB_NO_COLUMN_VIEW=1` 会让 `column-views` 整体回退到 `column-arrays`；非数值类型（VARCHAR / LIST / STRUCT / ENUM / 日期 / interval）的 `$.raw` 为 False，只能懒解码。Series 必须容忍这两条路径。

### 7.2 `sink` 的 sink-context 陷阱

Raku 在表达式被丢弃时会调用无参 `.sink()`。若类里定义了 `multi method sink($target)`，不加 no-op 候选会报 `Cannot resolve caller sink`。

DuckETL 的 DSL 里留了这条注释，Duckula 写 `$df.sink("table")` 时直接照抄：

```raku
multi method sink(--> Nil) { }              # 必须有
multi method sink(Str:D $target, *%opts) { ... }
```

### 7.3 不要用 `augment class`

见 §6。链式 API 直接在类里定义即可。

---

## 8. API 草案

### 8.1 读取

```raku
use Duckula;

my $df = duckula.read-csv("orders.csv");        # ✅ v0.4.0
my $df = duckula.read-parquet("orders.parquet");# ✅ v0.4.0
my $df = duckula.read-json("orders.json");      # ✅ v0.26.0（§8.24）
my $df = duckula.read-excel("book.xlsx");       # ✅ v0.26.0（§8.24）
my $df = duckula.sql("select * from read_csv_auto('orders.csv')");

# 惰性入口（Polars 的 scan_csv）：只建计划节点，一个字节都不读
my $lf = duckula.scan-csv("orders.csv");        # ✅ v0.9.0
my $lf = duckula.scan-parquet("orders.parquet");# ✅ v0.9.0
my $lf = duckula.scan-json("events.ndjson");   # ✅ v0.26.0
my $lf = duckula.scan-excel("book.xlsx");      # ✅ v0.26.0（先解码，再建计划）

my %types = $df.dtypes;                        # ✅ v0.27.0（§8.25）
say $df.info;                                  # ✅ v0.27.0（返回 Str）
say $df.where(col("amount") > 100, 0).rows;    # ✅ v0.27.0
say $s.rolling(3).mean.to-list;                # ✅ v0.27.0（§8.26）
say $s.ewm(:span(10)).mean.to-list;            # ✅ v0.27.0
say $df.resample("D", :on<ts>).agg(col("v").sum).rows; # ✅ v0.27.0
$df.to-json("out.json");                       # ✅ v0.27.0（§8.27）
$df.to-excel("out.xlsx");                      # ✅ v0.27.0
```

`read-csv` / `read-parquet` 的**路径作为绑定参数**传入，不拼进 SQL 文本；
带单引号的文件名（`tmp-o'rders.csv`）已实测安全。

> 没有 `Duckula.read-csv` 这种模块级函数：`read-csv` 太通用，不想污染导出的命名空间。
> 统一走会话：`duckula.read-csv(...)` 或 `Duckula::Session.new.read-csv(...)`。

### 8.2 pandas 风格（eager，每次操作立即出结果）

```raku
$df.head(5);
$df.shape;                       # (rows, cols)
$df.names;                       # 列名
$df{'amount'};                   # 单列 → Series（注意是 {} 不是 []，见 8.6）
$df[0];                          # 按位置取列
$df.select('city', 'amount');    # 多列 → Frame
$df.filter({ $^r<amount> > 100 });
$df.group-by("city").sum("amount");
$df.sort-values("amount", :desc);
$df.to-parquet("out.parquet");

# SQL 直写：self 指当前 Frame（内部落成临时视图，见 §9）
$df.sql("select city, sum(amount) as total from self group by city");
```

> v0.4.0 已实现：`head` / `shape` / `names` / `{'col'}` / `[i]` / `select` / `sql`。
> `filter` / `group-by` / `sort-values` / `to-parquet` 属阶段 2、5、7。

### 8.3 Polars 风格（lazy，collect 才执行）

```raku
my $lf = $df.lazy
   .filter(col('amount') > 100)
   .with-column((col('amount') * 1.1).alias('taxed'))
   .group-by('city')
   .agg(col('amount').sum.alias('total'))
   .sort-values('total', :desc)
   .limit(10);

say $lf.explain;      # 计划树 + 生成的 SQL
my $out = $lf.collect;   # 这里才执行
```

读文件也有惰性入口（Polars 的 `scan_csv`）：

```raku
my $lf = $duckula.scan-csv('orders.csv');   # 一个字节都不读
say $lf.names;                              # 只问 schema（LIMIT 0）
say $lf.collect.rows.elems;                 # 这才扫文件
```

`Frame` 与 `LazyFrame` 的分工（v0.9.0）：

| | `Frame`（pandas 风格） | `LazyFrame`（Polars 风格） |
|---|---|---|
| 真相 | 已经拼好的 SQL 字符串 | 计划树 |
| 每次算子 | 立刻在外面套一层 `SELECT` | 只加一个计划节点 |
| SQL 形状 | 十步十层子查询 | 融合后通常只有一层 |
| 执行时机 | 取数据时（`rows`；`elems` 只跑 `count(*)`，不搬行） | 取数据时（`collect`） |
| 参数绑定 | 拼 SQL 时固化 | 一直留 `?`，`collect` 才绑 |

**两者语义完全一致**：列名白名单、表达式、聚合规则、join 后缀规则、窗口锚定
都走同一套代码（`GroupBy.spec` / `join-layout` / `Plan::Project`），所以
`t/12-lazy.rakutest` 直接拿 eager 结果当标准答案逐条对账。

细节见 §8.11。

### 8.4 表达式

```raku
col("amount") + 1;                  # ("amount" + 1)
col("amount") > 100;                # ("amount" > 100)
col("city").starts-with("北");      # starts_with("city", '北')
col("city").contains("京");         # contains("city", '京')
col("amount").sum;                 # sum("amount")
col("amount").mean;                # avg("amount")
col("flag").not;                   # (NOT "flag")
```

每个 Expr 自身持有一段 SQL 片段，`render` 时拼成完整查询。v0.5.0 已实现。

除 `$.sql` 外，Expr 还带三样元信息，都是下游算子要用、但事后无法从字符串反推的：

| 属性 | 用途 |
|---|---|
| `$.columns` | 引用了哪些列 → Frame 拿它和 `names` 对账（防注入白名单） |
| `$.label` | 自动列名候选（`amount_sum`）→ `agg` 用它命名 |
| `$.is-aggregate` | 顶层是否聚合 → `agg` 用它拒绝非聚合表达式 |

`.alias($n)` 会把三者一并带过去，只覆盖输出名。

**Expr 自带 `$.columns`，这是防注入的关键。** 表达式是拼出来的，Frame 拿到的只是
一段字符串，没法再反解出列名。所以每个 Expr 在构造时就把「引用了哪些列」记进一个
`Set`，Frame 执行前拿它和 `names` 对账——拼错列名当场报错，而不是让 DuckDB 在外层
子查询里默默绑定到别的列。

#### Raku 运算符重载的三个坑

这些是实现时才发现的，重写一遍还会再撞：

| 坑 | 现象 | 对策 |
|---|---|---|
| `prefix:<!>` 不能重载 | `Too many symbols provided for categorical of type prefix; needs only 1` | 取反写成 `.not` 方法 |
| 类别内前向引用崩 resolver | `Use of Nil in string context` + `Cannot unbox a type object (Nil) to a str`，不是友好报错 | 别让 `A` 的方法返回类型指向后面才定义的 `B` |
| 插值里的 `$fn(...)` | `No such method 'CALL-ME' for string 'sum'` | 写成 `$fn ~ '(' ~ $!sql ~ ')'` |
| 方法体引用文件后面才声明的 lexical 常量 | 同样的 `Use of Nil in string context` + `Cannot unbox a type object (Nil) to a str` | 常量声明挪到 `class` 之前 |

第三条特别阴——`"$fn({$!sql})"` 看起来像模板插值，但 Raku 会把 `$fn(...)` 当成函数调用
去执行，而 `$fn` 只是个 Str。

第四条也是 v0.6.0 撞的：`%AGG-SUFFIX` 原本写在 `class Duckula::Expr` 之后，方法里
`%AGG-SUFFIX{$fn}` 直接让编译器内部崩掉，报的错跟常量完全无关。**文件和类的布局顺序
在 Raku 里是有语义的**，这类崩溃不给出真实原因，只能靠二分编译定位（`raku -c` 逐个
文件、逐段删代码）。

#### 为什么是 `.starts-with` 而不是 `.str.starts-with`

原本想做 `.str` 二级对象（更像 Polars），但它会引入 `Duckula::Expr` → `Duckula::ExprStr`
的跨类前向引用，直接触发上表第二条。改成扁平的 `col('city').starts-with('北')`，
反而更短。

### 8.5 Series

```raku
my $s = $df{'amount'};
$s.sum; $s.mean; $s.min; $s.max; $s.elems;
$s.head(3); $s.to-list;
```

Series 是 `ColumnView` 的薄包装，聚合方法直接代理，零计算开销。✅ v0.4.0 已实现。

#### 协议与单列变换（v0.19.0）

v0.4.0 的 Series 只有 9 个读值方法，`for $s` 只迭代一次、`$s[0]` 返回 Series 本身、
`$s + 1` 直接报错 —— 按「兼容 pandas / Polars」的目标看远不完整。v0.19.0 分两层补齐：

| 层 | 方法 | 实现 |
|---|---|---|
| 读值/聚合 | `at` `to-list` `elems` `count` `sum` `min` `max` `mean` | 代理 ColumnView，零计算 |
| Raku 协议 | `iterator` `.list` `AT-POS` `.Array` `.List` `Bool` | 逐值访问与互转 |
| 切片 | `head` `tail` `reverse` | 重跑 SQL，拿回 raw view |
| 单列变换 | `unique` `value-counts` `sort` `drop-nulls` `fill-nulls` `cast`/`astype` `round` `abs` `clip` | 代理回来源 Frame |
| 窗口 | `rank` `shift` `diff` `cum-sum/max/min/count` `rolling-sum/mean` | 代理回 Expr + `with-column` |

**为什么变换不自己在 Raku 里算**：那会重新实现 NULL 传播、类型提升、DECIMAL
精度，还绕开 SQL-first。代理回 Frame 后 API 像 pandas，执行仍在 DuckDB。
`head` 早就踩过反面：`ColumnView.slice` 出来的 view `.raw` 是 False，聚合直接
返回 Any；所以每个变换都走 `$frame.<算子>.column($!name)` 重跑 SQL 换回 raw 列。

**Raku 协议的两个坑**：
1. `for $s -> $v` 只迭代一次 —— scalar 变量天然 itemize，`for $list` 对普通
   List 也一样。要逐值得写 `for $s.list` 或 `for |$s`；因此补了小写 `.list`。
2. 字面 `$s[-1]` 被编译期拒绝（Raku 要求写 `$s[*-1]`），所以 AT-POS 除了
   `Int:D` 还要接 `WhateverCode:D`，把「最后下标」交给它自己算。

`value-counts` 返回 **Frame 而不是 Series**（两列：原列 + count）—— 这也正是
Polars `Series.value_counts()` 的形态；pandas 返回带 index 的 Series，Duckula
没有隐藏 index（v0.21.0 起可显式 `with-row-index`），塞进单列 Series 只会把值丢掉。
`clip` 必须显式保护 NULL：DuckDB 的 `greatest/least` 会**忽略** NULL 参数，
`least(NULL, 5)` 给 5，一个空值被静默变成上界。

#### 运算与统计（v0.20.0）

| 类别 | 方法 | 返回 |
|---|---|---|
| 算术 | `add` `subtract` `multiply` `divide` `mod` `power` `negate` | Series |
| 比较 | `eq` `ne` `gt` `lt` `ge` `le` | 布尔 Series |
| 成员 | `isin` `between` `is-null` `not-null` | 布尔 Series |
| 字符串/数学 | `upper` `lower` `contains` `starts-with` `length`；`sqrt` `exp` `ln` `log10` `floor` `ceil` `sign` | Series |
| 日期 | `year` `month` `day` `age($as-of?)` | 数值 |
| 统计 | `median` `std(:ddof)` `var(:ddof)` `quantile($q)` `nunique` `product` `mode` `any` `all` | 标量 |

**为什么是方法而不是运算符**（踩坑记录）：Raku 核心的算术 multi —— 尤以
`infix:<->` 为甚 —— 有 `(Int,Int)` / `(Num,Num)` / `(Real,Real)` 等具体候选，
multi 分派窄化时会对 Series （类型对象与实例两路都）调用 `Numeric()`。我们试过
精确候选、`where` 约束、类型对象 `Numeric` 桩、加/不加 `:D`，全部被核心候选
抢先命中，结果 `$s - 1` 变成标量 `Int`。Expr 用运算符没问题，是因为它没有
Iterable / 协议方法干扰窄化。Series 改用方法名就没有这层分派歧义。

同来源（`.same-origin` 用 `===` 比来源 Frame）直接逐行算；不同来源时只有
两边声明了相同的 `set-index` key 才按 key 对齐（v0.22.0，见 §8.20）。
Duckula 没有隐式 index，所以「按位置对齐」会静默算错行 —— 没有 key 就拒绝。

统计走 Frame 上的单行聚合 SQL，结果经 `Frame.rows` 还原 HUGEINT→Int /
DECIMAL→Rat，不会漏出十进制字符串。`std` / `var` 默认 `ddof=1`（样本），
`:ddof(0)` 取总体。`any` / `all` 先 CAST 成 BOOLEAN 再 coalesce 到 false，
全 NULL 列给 False（同 pandas）。

**解决了字符串聚合的旧问题。** v0.3.0 里 `sum(amount)` 经 `Result.arrays` 出来是
字符串（HUGEINT 被解码成十进制文本），现在 `Series.sum` 直接走 `ColumnView.sum`
走向量内存，BIGINT 列返回真正的 `Int`（实测 `is $s.sum, 600` 且 `.WHAT === Int`）。

#### Frame.rows 的类型还原（v0.6.1）

`Frame!materialize` 原先走 `Result.arrays`，而 `sum(bigint)` 在 DuckDB 里是
**HUGEINT（128 位整数）**，驱动把它解码成十进制字符串——于是 `$grouped.rows`
里会出现 `"450"`，分组聚合一看就像 bug。

改成优先走 `ColumnView`：每个视图带 `.type`，据此按列还原：

| DuckDB 类型 | 还原成 | 说明 |
|---|---|---|
| `HUGEINT` / `UHUGEINT` / `BIGNUM` | `Int` | Raku 的 Int 无位宽上限，128 位也不溢出（实测 `92233720368547758070` 不失真） |
| `DECIMAL(p,s)` | `Rat` | 精确有理数，不是浮点 |
| 其余 | 原样 | `VARCHAR` 本来就是字符；`BIGINT` / `DOUBLE` 驱动已解码正确 |

`DB_DUCKDB_NO_COLUMN_VIEW=1` 关掉视图时自动退回 `arrays` 路径，两条路径的行都是
`Array`，对调用方形态一致。

**剩下的真实边界**：只有 `ColumnView` 能给出类型，所以 `Result.arrays` 那条退路
下 HUGEINT 仍然是字符串。这是驱动的解码层行为，不是 Duckula 能修的。

**`head` 走 SQL 而不是 `ColumnView.slice`**：`slice` 返回的是重新解码出来的 view，
`$.raw` 为 False，而 `ColumnView!agg` 开头就是 `return Any unless $!raw` —— 聚合会直接
返回空值。所以 `Series.head` 改成 `$!frame.head($n).column($!name)`，多一次查询换回
raw 列，`$s.head(2).sum` 才能算出东西。

### 8.6 为什么是 `$df{'col'}` 而不是 `$df["col"]`

Raku 的 `[ ]` 是**位置**下标，会把索引先转成 `Int`：

```
> $df['amount']
Cannot convert string to number: base-10 number must begin with valid digits or '.' in '<HERE>amount'
```

实测连 `multi method AT-POS(Str:D $s)` 也救不回来——参数在进方法前就已经变成 `Failure` 了。
所以 pandas 的 `df["col"]` 在 Raku 里没有对应写法，只能用 `{}` / `<>`：

| 写法 | 结果 |
|---|---|
| `$df{'amount'}` / `$df<amount>` | 单列 Series |
| `$df{'city', 'amount'}` | 两个 Series 的 List（Raku 多值下标语义） |
| `$df[0]` | 第 0 列的 Series |
| `$df.select('city', 'amount')` | 多列 Frame |

注意 `$df{'city', 'amount'}` **不是**多列 Frame——Raku 会对每个 key 调一次 `AT-KEY`
再把结果收集成 List。要多列 Frame 就用 `.select`，语义更明确。

### 8.7 分组聚合（v0.6.0）

```raku
use Duckula::Expr;

$df.group-by('city')
   .agg(col('amount').sum.alias('total'), len().alias('n'));

$df.group-by('city', 'kind').agg(col('amount').sum);          # 列名自动为 amount_sum
$df.group-by(col('city').upper.alias('city_up')).agg(col('amount').max);
$df.group-by('city').count;                                    # 列名 count
$df.agg(len().alias('n'), col('amount').sum.alias('total'));   # 全表聚合
```

`group-by` 返回中间对象 `Duckula::GroupBy`，必须接 `.agg(...)` / `.count` 才出结果。
这样「只分组不聚合」的半成品在类型上就不存在。

**拼出的 SQL 长这样**（`GROUP BY` 用位置而不是重复表达式）：

```sql
SELECT "city" AS "city", sum("amount") AS "total", count(*) AS "n"
FROM (<上游 relation-sql>) AS __duckula_group
GROUP BY 1
```

#### 名字从哪来：`Expr.label`

`agg` 不强制写 `.alias(...)`，靠 Expr 自带的 `$.label` 推：

| 表达式 | label | 输出列名 |
|---|---|---|
| `col('amount')` | `amount` | （键）`amount` |
| `col('amount').sum` | `amount_sum` | `amount_sum` |
| `col('amount').mean` | `amount_mean` | `amount_mean`（`avg` 后缀统一成 `mean`，与 Series 对齐） |
| `len()` | `len` | `len` |
| `col('amount').sum * 2` | 类型对象（推不出） | 必须 `.alias(...)`，否则报错 |

推不出来就当场报错，而不是让 DuckDB 生成 `sum("amount")` 这种怪列名。重名（键与键、
键与聚合、聚合与聚合）也在 `agg` 里提前检测。

#### `is-aggregate` 挡住一半的错误用法

`agg(col('amount'))` 拼出来的 SQL 会报 "column must appear in the GROUP BY clause"，
天书一样。所以 Expr 自带 `$.is-aggregate`，`agg` 先查这个标志，非聚合表达式直接给出
「try col('x').sum / .mean / .min / .max / .count, or len()」。

`binop` 会把这个标志往下传，所以 `col('amount').sum * 2` 仍算聚合。

#### 键也要 `AS`

`col('city')` 渲染成 `"city"`，不加 `AS` 恰好同名；但 `col('city').upper.alias('cu')`
渲染成 `upper("city")`，不加 `AS` 输出列名就变成 `upper(city)`。所以键一律
`<expr> AS <quote-ident(名字)>`。

#### 循环依赖的处理：`Frame.derived`

`GroupBy` 需要造下游 `Frame`，但它不能 `use Duckula::Frame`——`Frame` 已经
`use Duckula::GroupBy`，双向 use 会在预编译期形成环。而且 `Duckula::Frame.new(...)`
在编译期会被解析成子例程调用，报 `Could not find symbol '&Frame' in 'Duckula'`。

解法是 `Frame.derived($sql)`：`GroupBy` 只在它握着的上游 frame 上调用这个方法，
一个 Frame 类型名都不写。以后别的外部模块（Planner、写入器）也照这个模式走。

### 8.8 连接（v0.7.0）

```raku
$orders.join($depts, on => 'dept_id');                    # 同名键，inner
$orders.join($depts, on => <dept_id region>);             # 多个同名键
$orders.join($depts, on => 'dept_id' => 'did');           # 异名键（Pair）
$orders.join($depts, on => 'dept_id', :how<left>);        # left / right / full / semi / anti
$orders.join($depts, :how<cross>);                        # 笛卡尔积，不需要 :on
$orders.join($depts, on => 'dept_id', :suffix('_d'));     # 冲突列的后缀，默认 _right
```

`:how` 取 `inner`（默认）/ `left` / `right` / `full`（`outer` 同义）/ `semi` / `anti` / `cross`。

**`on => ('a', 'b')` 被理解为两个同名键，不是「左 a 接右 b」** —— 异名必须写 Pair，
这样两种意图不会混。`on` 归一化后逐条白名单校验（左键必须在左表 `names` 里、
右键必须在右表 `names` 里、左键不许重复），所以拼错列名当场报错。

#### 拼出的 SQL

```sql
SELECT l."oid" AS "oid", l."dept_id" AS "dept_id", l."amount" AS "amount",
       r."dname" AS "dname", r."amount" AS "amount_right"
FROM (<左 relation-sql>) AS l
INNER JOIN (<右 relation-sql>) AS r ON l."dept_id" = r."dept_id"
```

不用 `USING`：`USING` 会按名匹配、拿不到「异名键」和「自定义后缀」。
手写列清单多几行，但输出列名、顺序、去重规则全在掌控里。

#### 列名规则：只在真冲突时加后缀

| 情况 | 输出 |
|---|---|
| 左表列 | 原名 |
| 右表**键**列 | 不输出（键列只在左侧出现一次，等价 `USING` 语义） |
| 右表非键列、与左侧不冲突 | 原名 |
| 右表非键列、与左侧冲突 | `原名 + :suffix`（默认 `_right`） |
| 后缀叠加后仍冲突 | 继续叠加（`amount_r` → `amount_r_r`） |

不做 pandas 那种「两边都加后缀」：为了 join 一次就把左表的列名全改掉，
在链式调用里代价太大。

#### `right` / `full` 的键列要 `coalesce`

右连接里未匹配的左行、全连接里两侧未匹配的行，键列必有一侧是 NULL。
直接用 `l."k"` 会让键列莫名变 NULL（实测过：`right` 连接下 `dept_id` 变成 `Any`）。
所以这两种情况键列写成 `coalesce(l."k", r."k") AS "k"` —— 这也正是标准 SQL
`USING` 的语义，只是手写列清单时得自己补。

#### `semi` / `anti` 不是 JOIN

半连接 / 反连接只输出左表的列，用 `WHERE [NOT] EXISTS` 表达：

```sql
SELECT l.* FROM (<左>) AS l
WHERE NOT EXISTS (SELECT 1 FROM (<右>) AS r WHERE l."dept_id" = r."dept_id")
```

#### `names` 改成只问 schema

`join` 要问两次列名（左右各一次）才能拼出输出列清单。原本 `Frame.names` 会
`!materialize`，也就把整张表拉进 Raku——join 一次等于白读两张表。

现在 `names` 走 `SELECT * FROM (<relation-sql>) LIMIT 0`，只拿 schema 一行不搬，
并缓存进 `$!names-known`。`select` / `filter` / `group-by` / `join` 都跟着变便宜。

#### 这一节踩到的四个 Raku 坑

| 坑 | 现象 | 对策 |
|---|---|---|
| `my List $x = (...,)` 被 itemize | `for $x -> $i` 把整个 List 绑给 `$i`，Pair 判断永远为假 | 收进 `my @x`（本文件第三次踩） |
| `$bool && %h{$k}:exists` | `You can't adverb &infix:<&&>` | 加括号：`$bool && (%h{$k}:exists)` |
| `$kind eq 'right' \| 'full'` | 得到 Junction，赋给 `Bool` 类型检查失败 | `$kind ∈ <right full outer>` |
| `:suffix => '_x'` | 解析成位置 Pair，报 `Cannot resolve caller join` | `:suffix('_x')` 或 `:suffix<_x>` |

第四个尤其值得记：**`:` 开头的命名参数后面不要再跟 `=>`**。`:suffix('_x')` 是
标准的「冒号对」写法，`suffix => '_x'` 也是，但两者混用会得到一个位置 Pair。

### 8.9 窗口函数（v0.8.0）

窗口是表达式的一部分，不是 Frame 的算子——它产出的是一列新值，所以入口是
`with-column`（`with-columns` 可一次加多列）：

```raku
$df.with-column(col('amount').sum.over('dept').alias('dept_total'));
$df.with-column((col('amount') / col('amount').sum.over()).alias('share'));
$df.with-column(col('amount').cum-sum('dept', :order-by<day>).alias('running'));
$df.with-column(col('amount').shift.alias('prev'));
$df.with-column(col('amount').diff.alias('d_dod'));
$df.with-column(col('amount').rank(:desc).alias('rk'));
$df.with-column(col('amount').rolling-sum(7, :order-by<day>).alias('ma7'));
```

| 方法 | SQL | 备注 |
|---|---|---|
| `.over(*keys, :$order-by, :$desc)` | `f(x) OVER (PARTITION BY … ORDER BY …)` | 给聚合加窗口 |
| `.cum-sum/-max/-min/-count` | `f(x) OVER (… ROWS UNBOUNDED PRECEDING)` | 按扫描顺序或 `:order-by` |
| `.shift($n)` | `lag(x, n)` / `lead(x, -n)` | 正数往前、负数往后 |
| `.diff($n)` | `x - lag(x, n) OVER (…)` | 环比 |
| `.rank(:desc, :$method)` | `rank` / `dense_rank` / `row_number` | 默认 `min`（并列跳号） |
| `.rolling-sum/-mean($w)` | `… ROWS BETWEEN w-1 PRECEDING AND CURRENT ROW` | 不满窗口按现有行算 |

#### 裸聚合自动广播

`with-column(col('x').sum.alias('t'))` 里的 `sum` 是**裸聚合**，会被补一个
`OVER ()` 变成逐行广播：

```sql
SELECT *, sum("x") OVER () AS "t" FROM (…)
```

不补会得到 `SELECT *, sum("x") AS "t"` —— DuckDB 按全表聚合处理，整个 frame
**当场塌成一行**。这与 Polars `with_columns(pl.col('x').sum())` 和 pandas
`df['t'] = df['x'].sum()` 的语义一致，所以不是"魔法"，是对齐。

补不上的情形（`(sum(x) / count(*))`）会明确报错而不是给个坏 SQL —— `OVER`
只能跟在一个函数调用后面，补在算术表达式末尾是语法错误。写法是让每个聚合
各自 `.over()`。

#### 窗口会改变行序，必须用行号锚回去

```raku
$t.with-column(col('v').rank(:desc).alias('r')).rows
# 期望：行序不变，只多一列
```

实测：`rank() OVER (ORDER BY v DESC)` 之后 DuckDB **直接按 v 降序吐行**，
`sum() OVER (PARTITION BY g)` 之后按组聚拢。这就违反了 with-column「只加一列、
别动别的」的约定（`t/09-window.rakutest` 里五个用例全挂在这上面）。

修法：内层先钉一个扫描序行号，算完窗口再按它排回来。

```sql
SELECT * EXCLUDE ("__duckula_ord") FROM (
  SELECT *, <窗口表达式> AS "r",
         row_number() OVER () AS "__duckula_ord"
  FROM (SELECT *, row_number() OVER () AS "__duckula_ord" FROM (…))
) AS __duckula_win_out ORDER BY "__duckula_ord"
```

行号列名会和现有列对账后改名（`__duckula_ord_`、`__duckula_ord__`……），
撞名时不会吞掉用户数据。**只对窗口表达式付这个代价**，普通 `with-column` 仍然是
一层 `SELECT *`。

#### 累积窗口为什么显式写 `ROWS`

`sum(x) OVER (ORDER BY id)` 的默认帧是 `RANGE UNBOUNDED PRECEDING`，**同值的行
被当成一个 peer group**，排序键有重复时多行拿到同一个累积值。显式写
`ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` 才是严格按行推进，和 Polars
的 `cum_sum()` 一致。

### 8.10 切片（v0.8.0）

```raku
$df.head(10);   $df.limit(10);      # 前 10 行（两个名字等价）
$df.tail(10);                       # 末 10 行
$df.slice(5, 10);                   # 从第 6 行起取 10 行
$df.slice(-10);                     # 倒数 10 行
```

`head` / `limit` / 非负 `slice` 都是纯 `LIMIT` / `OFFSET`，零成本。

`tail` 和负 `slice` 麻烦一点：SQL 里没有"末尾"这个概念，必须先知道总行数。

- **`tail`** 用 `row_number() OVER ()` + `count(*) OVER ()`，**只扫一遍**数据，
  外层筛 `rn > 总数 - n`，顺序沿用扫描顺序（和 Polars 依赖 frame 行序一个意思）。
- **负 `slice`** 用 `OFFSET (SELECT greatest(count(*) - k, 0) FROM (…))` ——
  这会让关系被算两遍，但只多一次 `count(*)`，且 `greatest(…, 0)` 保证
  offset 比总行数还长时跳过全部而不是报负 OFFSET。

备选的「`tail` 也用 count 子查询」写法会让 CSV/Parquet 被完整扫两遍，所以没选。

### 8.11 计划树与 collect（v0.9.0）

`Frame` 的真相是一条 SQL 字符串，所以每加一个算子就在外面套一层
`SELECT * FROM (...)`。十步链式就是十层子查询 —— DuckDB 优化器吃得下，
但日志里没法看、给人 review 更没法看。

`LazyFrame` 改存**计划树**，`collect` 时才一次渲染：

```
aggregate 按 "g"          ← $lf.group-by('g').agg(...)
  filter   ("v" > 5)      ← $lf.filter(...)
    source   SELECT * FROM read_csv_auto(?)
```

#### 节点

| 节点 | 字段 | 渲染成 |
|---|---|---|
| `Source` | `sql`、`params` | `(<sql>) AS <alias>`（裸着就直接输出原 SQL） |
| `Project` | `items`、`anchored`、`exclude`、`anchor` | `SELECT <items> FROM (<input>)` |
| `Filter` | `pred`、`params` | 当前层的 `WHERE` |
| `Aggregate` | `items`、`group` | 当前层的 `SELECT` + `GROUP BY` |
| `Sort` | `order` | 当前层的 `ORDER BY` |
| `Limit` | `limit`、`offset` | 当前层的 `LIMIT` / `OFFSET` |
| `Join` | `left`、`right`、`mode`、`on-sql`、`items` | `JOIN` / `CROSS JOIN` / `WHERE EXISTS` |

渲染器把树自底向上累积成一个 `Query`（还没闭合的 SELECT 的各子句）。
**能往当前层塞就塞，塞不进去才物化成子查询**：

| 上游状态 | `Filter` | `Project` | `Aggregate` | `Sort` / `Limit` |
|---|---|---|---|---|
| 只有 FROM | 加 WHERE | 设 SELECT | 设 SELECT + GROUP BY | 设 ORDER BY / LIMIT |
| 已投影 / 已分组 | 物化 | 物化 | 物化 | 物化 |
| 已 LIMIT | — | 保留 | 物化 | 物化 |

于是 `filter().filter().filter().group-by().agg()` 渲染出来**只有一层**
（`WHERE` 和 `GROUP BY` 同层），而 `select().filter()` 该物化就物化 ——
因为 `WHERE` 引用的是投影后的列名，不物化会绑错列。

建树时还顺手合并了两种最常见的相邻节点：

- 相邻 `Filter` → 一个 `WHERE a AND b`；
- 相邻 `Limit` → 小的那个（`LIMIT 10` 套 `LIMIT 5` = `LIMIT 5`，offset 相加）；
- `Sort` 套 `Sort` → 外层覆盖内层，直接丢掉内层节点。

#### 参数一路不固化

惰性路径下 `?` 从头到尾留在 SQL 里，`collect` 时才交给驱动绑定：

```raku
my $lf = $duckula.scan-csv($path).filter('amount > ?', 1000);
$lf.relation-sql;   # ... WHERE amount > ?   ← 1000 不在这里
$lf.collect;        # 这时才绑
```

比 eager 路径更严的一条线：eager 为了能重新执行 `relation-sql`，会在拼 SQL
时就用 `render-bindings` 把值固化进去（转义正确，但值确实进了文本）。

参数顺序靠「深度优先 + 子查询总排在外层子句之前」保证：`Query` 带着
`params` 一起物化，所以 `(SQL, 参数)` 里 `?` 的出现顺序永远对得上。
`t/11-plan.rakutest` 里有专门的对账用例。

#### 计划树的边界

有些算子天生要「先知道结果」才能表达，只能在这里断开：

- `tail(n)` / 负 `slice` —— 要先数总行数（§8.10）；
- `LazyFrame.sql(...)` —— `self` 必须绑成临时视图，而建视图得立刻执行
  `CREATE VIEW`。所以它会把上游先渲染成 SQL、建好视图（参数此时用
  `render-bindings` 固化，视图里不能留占位符），再把用户 SQL 包成新的
  `Source` 节点继续往下攒。

断开不影响正确性，只是那一段不再参与融合。

#### 为什么类里全是标量属性

`Plan` 节点里「一列值」的字段一律写成 `$.items` 而不是 `@.items`：
`@`-sigil 属性在 `new` 里收到一个 `List` 会被 itemize 成 `((...),)`，
`@!items.elems` 于是永远等于 1。第一版就把聚合投影拼成了
`"g" AS "g" sum("v") AS "s"`（逗号没了），而且不报错 —— 是断言比字符串时
才发现。同 §7.1 那类「静默错」，只是这次栽在属性声明上。

---

### 8.12 Arrow 出口（v0.10.0）

`Frame.arrow` 返回 `Duckula::Arrow`，把一条关系同时导成**类型**和**数据**：

```raku
my $arrow = $df.filter(col('amount') > 100).arrow;
say $arrow.schema.gist;          # struct { id: l  city: u  amount: d:18,2 }
say $arrow.format-of('amount');  # d:18,2
$arrow.chunks(-> $chunk, $i { ... });
$arrow.free;
```

#### 为什么必须成对

Arrow 的 C data interface 有两半：`ArrowArray` 是 buffer（数据），`ArrowSchema`
是类型。只给 array 等于给一堆没人能命名的字节 —— `pyarrow.RecordBatch._import_from_c`
要求两个地址同时给。`DB::DuckDB` 在 1.0.x 只有 array 那一半，所以 Duckula 这一层
之前根本没法导出成"能被别人读懂的东西"。

#### 由 Duckula 持有 result

Arrow 的 schema 引用着构建它时的那份 result（format 字符串与 children 数组都指向
result 的 arrow options / logical types）。所以 `Duckula::Arrow` 自己 query 一份
result 并**持有**它，`free` 时一起放掉。

不这么做的后果很具体：如果直接返回 `DB::DuckDB::Arrow::Schema` 而让临时 result
被 GC，调用方拿到的是一个指向已释放内存的 schema —— 读 `.format` 可能还对，
读 `.children` 就崩。

代价是多执行一次 `SELECT`。比起"借用 Frame 内部那个 result、然后担心它什么时候
被物化路径消耗掉"，多一次扫描更可预测。

#### format 字符串与读取方法要对上

`Column` 的读取方法按 Arrow 物理布局分，**不能乱用**：

| Arrow format | 类型 | 正确的读法 |
|---|---|---|
| `l` | int64 | `.ints` |
| `i` | int32 | `.int32s` |
| `g` | double | `.nums` |
| `u` | utf8 | `.strs` |
| `b` | boolean | `.bools` |
| `tdD` | date32 | `.int32s` |
| `ts*` | timestamp | `.ints`（物理上是 int64） |
| `d:*` | decimal128 | 无现成方法（16 字节定点，要自己拼） |
| `+l` / `+s` / `+m` | list / struct / map | `.children` 递归 |

拿 `.ints` 读 int32 列会**静默给出错位的数据**（两个 int32 被当成一个 int64），
这是 §7.1 那类最难查的错。所以先用 `.format-of($col)` 看类型，再决定读法。

DuckDB 对不带类型标注的字面量（`values (1,...)`）推断成 INT32，想稳定拿到 `l`
就写 `1::BIGINT`。

#### 阶段 6 的剩余部分

已经打通的是"导出去"（schema + array），跨进程的文件级交换见 §8.13，
反方向（读别人的 IPC 文件）见 §8.15。

C 指针那条路（`ArrowArrayStream`）仍然没做，结论维持不变：它**不是做不了**
（`ArrowArrayStream` 就是五个函数指针的公开结构，自己组装即可），而是用途太窄
—— 裸指针只在本进程有效。v0.14.0 给了它一个不需要裸指针的替代：
`ipc-buf` 把同一份编码结果留在内存里当 `Buf`，`pa.ipc.open_stream(bytes)` 直接读。
真正解决"跟 Python 交换"的还是字节，不是指针。

`COPY … (FORMAT ARROW)` 依然是堵的：`arrow` 扩展只发布在标准平台，本机的
`windows_amd64_mingw` 构建在核心仓和社区仓都是 404。这也是 §8.13 自己写
编码器、§8.15 自己写解码器的直接原因。

### 8.13 Arrow IPC 导出（v0.11.0）

```raku
$df.write-ipc('out.arrow');                    # file 格式：magic + messages + footer
$df.write-ipc('out.arrows', :format<stream>);  # stream 格式：messages + EOS
```

产物是自描述字节能，pyarrow / polars / 任何 Arrow 实现都能直接打开：

```python
import pyarrow.ipc as ipc
t = ipc.open_file('out.arrow').read_all()
```

#### 为什么要自己写编码器

`COPY … TO … (FORMAT ARROW)` 需要 DuckDB 的 `arrow` 扩展，而该扩展只发布在标准
平台 —— 本机 `windows_amd64_mingw` 构建去核心仓和社区仓拿都是 404。但 Arrow IPC
的格式本身是完全公开的：一串「continuation + metadata(FlatBuffers) + body」，外加
file 格式的 footer 索引。

而写入所需的原材料，DuckDB 已经全给了：`duckdb_to_arrow_schema` 给格式字符串与
children，`duckdb_data_chunk_to_arrow` 给 buffer 裸指针与长度。缺的只有
**FlatBuffers 序列化**这一层。于是 `lib/Duckula/ArrowIPC.rakumod` 里手写了一个
最小构造器（table / struct / vector / string / union），再按 Arrow 的
`Message.fbs` / `Schema.fbs` / `File.fbs` 摆布局。

#### 三层结构

| 层 | 内容 |
|---|---|
| `FlatBuf` | 从后往前写的最小 FlatBuffers 构造器：`start-table` / `slot` / `end-table`、`start-vector` / `end-vector`、`prepend-string`、`finish` |
| 表布局 | `parse-format` 把 Arrow format 字符串翻成 Type union 标签；`build-field` / `build-schema` / `build-record-batch` / `footer-message` |
| 封装 | `BodyAcc` 收集 FieldNode 与 buffer 描述并拼 body；`write-ipc` 负责 message 封装、footer、EOS |

#### 六个布局坑（都是「报错指向别处」型）

1. **soffset 的方向**：vtable 在 table 的**低地址**侧，所以存的是
   `vtable_off - table_off`。写反了表头照样能被当成数字读出来，但字段全错位，
   症状是 pyarrow 说「Old metadata version not supported」。
2. **vtable 字段表被 itemize**：`my @slots = %t<slots>` 会把 Array 再套一层，
   取出来是 `[[...]]`，于是 vtable 里只剩一个字段。`TblState` 用标量属性持有
   Array 就是为了躲这个。
3. **`Date.unit` 的默认值是 MILLISECOND**，不是 DAY。省略不写等于声明 date64，
   4 字节的 date32 会被按 8 字节读，日期飞到几千年后。
4. **`Block` 的填充位置**：`{int64 offset; int32 metaDataLength; int64 bodyLength}`
   里 4 字节填充在 metaDataLength **之后**。从后往前写时若只靠 `align(8)` 自动补，
   填充会落在 offset 和 metaDataLength 之间。
5. **body 尾部要补到 8 字节**：否则下一条 message 的起点不正，报「Unaligned block」。
6. **位图尾部高位要清零**：有效位与 bool 数据都是位图，最后那个字节里超出
   `n` 的高位在 Arrow 里未定义，DuckDB 会留着上一位的残值。

#### 字典（ENUM）

DuckDB 的 ENUM 在 C data interface 里是「索引数组 + `dictionary` 指针」：
列的 format 是 `C`（uint8），值类型在 `dictionary` 指向的 schema 里（`u`）。
这里有两处必须一起对上：

- `Field.type` 要写**值类型**（utf8），索引类型放在
  `DictionaryEncoding.indexType`；照列自己的 `C` 写，pyarrow 会认为字典值是 uint8。
- 字典值本身要作为 `DictionaryBatch`（`MessageHeader` = 2）发出去，且必须排在
  第一条引用它的 `RecordBatch` 之前。

顺带一条硬的：`Map` 的 `entries` 必须不可空，`entries.key` 也必须不可空，
少一条 pyarrow 直接拒收（「Map's keys must be non-nullable」）。

#### 覆盖范围与已知边界

已覆盖：全部整型/浮点、varchar、blob、bool、date、time、timestamp、interval、
decimal（含 HUGEINT → decimal128(38,0)）、list、struct、map、ENUM。

边界：

- 写读已闭合：v0.14.0 起 `read-arrow` 能把这类文件读回来（§8.15），v0.15.0 起
  `struct` / `map` 也在读侧落地。
- 字典按「每个 chunk 重新发一份」处理，不做 delta（读侧支持 delta）。
- **null 槽已规范化**（v0.15.0）：Arrow 规定空值那一格的内容未定义，DuckDB 目前
  多数时候会顺手清掉，但规范不保证、不同版本不一致。写出侧现在显式做一遍归一 ——
  定长槽清零、位图的空值位清零、变长槽先清掉自己占的那段数据再把 offset 改成
  「长度 0」、复合类型把父级的空传给子级。于是**同一份逻辑数据必然写出逐字节
  相同的文件**，与算子顺序、物理布局、DuckDB 版本都无关。代价是写出时多一次
  线性扫（只扫空值槽，非空行完全不碰）。

#### 怎么验

`t/14-arrow-ipc.rakutest` 分两层：先断言文件结构（magic、footer 自洽、EOS、
continuation），再**让 pyarrow 当裁判**把数据读回来比对。第二层是本机装了
`python` + `pyarrow` 才跑，没有就 `skip` —— 结构断言能证明"我们写的和读的一致"，
只有外部实现能证明"字节真的符合规范"。

---

### 8.14 写出：Parquet / CSV / 表（v0.12.0）

```raku
$df.to-parquet('out.parquet');                       # 返回行数，默认 zstd
$df.to-csv('out.csv', :delimiter<;>, :null<NA>);
$df.to-table('clean_orders');                        # CREATE TABLE AS
$df.append-to('clean_orders');                       # INSERT INTO ... SELECT

$s.execute('CREATE TABLE t (i BIGINT, s VARCHAR)');  # 写语句，返回受影响行数
$s.insert('t', ((1, 'a'), (2, Any)));                # Raku 行 -> Appender
$s.create-table('x', $df);                           # 也接 LazyFrame / SQL 字符串
```

#### 三条路径，一个判断标准：数据要不要经过 Raku

| 入口 | 落到哪里 | 机制 | 数据过不过 Raku |
|---|---|---|---|
| `to-parquet` | 文件 | `COPY (<sql>) TO '…' (FORMAT PARQUET, COMPRESSION …)` | 不过 |
| `to-csv` | 文件 | `COPY (<sql>) TO '…' (FORMAT CSV, HEADER …, DELIMITER …)` | 不过 |
| `to-table` | 库里 | `CREATE [OR REPLACE] [TEMP] TABLE "x" AS <sql>` | 不过 |
| `append-to` | 库里 | `INSERT INTO "x" <sql>` | 不过 |
| `Session.insert` | 库里 | `Appender` 逐行 | **过**（数据本来就在 Raku 里） |

前四条都是把「一条 SELECT」换个去处，DuckDB 自己搬，一行都不进 Raku —— 这也是
为什么它们比 `Frame.rows` 再 `insert` 快几个数量级。`Session.insert` 是唯一的
反方向：数据在 Raku 里，只能逐行走 Appender（批量、单事务，失败整批回滚）。

#### `COPY` 不接受绑定参数 —— 所以必须转义

这是本节唯一真正需要注意的事。`COPY (SELECT … WHERE x = ?) TO …` 里那个 `?`
不会被 prepared statement 填上，执行时报语法错误。写文件只能拼文本，于是：

- 路径 / 分隔符 / NULL 标记 → `sql-literal`（单引号双写）
- 表名 → `quote-ident`（双引号双写）
- 压缩算法 → 白名单（`uncompressed brotli gzip snappy lz4 lz4_raw zstd`）

`t/15-write.rakutest` 里直接拿 `o'rders.parquet` 和 `weird"name` 当输入，并断言
「没有多出第二个文件」—— 证明引号没有把字面量提前闭合。

惰性路径因此要先渲染参数：`LazyFrame!write-sql` 把 `compile-plan` 出来的 `?` 用
`render-bindings` 变成字面量。这一步只在出库那一刻发生，计划树本身与 `collect`
走的查询路径仍然是绑定参数。好处是不必 `collect`（省一次取数）——
`$lf.to-parquet(...)` 直接就是一条 `COPY (SELECT …)`。

#### 行数从哪来

`COPY` 不回报行数。统一在写之前 `SELECT count(*) FROM (<sql>)`：DuckDB 对这条
有统计信息可用，通常不扫数据。`append-to` 例外，`INSERT` 的 rows-affected 直接
就是答案。

#### 沙箱

`Session.new(:sandbox)` 会 `SET enable_external_access=false`。写文件此时必然失败，
所以在入口就 `die` 并说清原因（"create it with `Duckula::Session.new(:!sandbox)`"），
而不是让 DuckDB 抛一句 `Cannot access file`。写表不受影响 —— 表不出库。

---

### 8.15 Arrow IPC 读入（v0.14.0 起，v0.15.0 补齐嵌套）

```raku
my $df = $s.read-arrow('out.arrow');                     # file 格式
my $df = $s.read-arrow('out.arrows');                    # stream 格式，自动识别
my $df = $s.read-arrow('out.arrow', :name<imported>);
my $df = $s.read-arrow('out.arrow', :native(False));     # 强制纯 Raku 解码
say $s.describe-arrow('out.arrow').gist;                 # 不读数据，只看骨架
```

#### 为什么只能自己解

DuckDB 没有 `read_arrow()`。能读 Arrow 的只有两条路，都不通：

| 路 | 为什么不行 |
|---|---|
| `arrow` 扩展（`scan_arrow_ipc`） | 只发布在标准平台，`windows_amd64_mingw` 拿不到（同 §8.13） |
| `duckdb_arrow_array_scan` | 已标 DEPRECATED，且要求调用方亲手构造并维护 `ArrowSchema` / `ArrowArray` 的 C 结构树 |

所以走第三条：**解码成 Raku 值 → `CREATE TEMP TABLE` → Appender 灌入**。代价是
数据过一次解释器（几十万行/秒量级），换来的是没有裸指针、没有废弃 API，且每个
不支持的类型都能报出**列名 + Arrow 类型**，而不是一句 `scan failed`。

#### FlatBuffers 读的三个点

写侧是从后往前拼，读侧是顺着偏移跳，难点正好互补：

1. **table 的首字段是有符号 soffset**：`vtable = table_pos - int32(table_pos)`。
   vtable 在低地址侧时 soffset 为正，负值表示 vtable 在 table 之后。取反会读到
   邻居 table 的字段表 —— 数字照样读得出来，只是全是别人的。
2. **缺省字段不占字节**：FlatBuffers 不写默认值，所以「字段偏移为 0」必须回落到
   该字段的**类型默认值**，而不是 0。踩过的两个具体例子：
   - `FloatingPoint.precision` 默认是 HALF(0)，float16 的字段根本不出现，
     用 0 当"缺失"会把它误判成别的精度；
   - `Date.unit` 默认是 MILLISECOND，所以 date32 必须显式读 unit。
3. **struct vector 与 table vector 不同**：`FieldNode` / `Buffer` / `Block` 是内联
   的固定宽度结构（16 / 16 / 24 字节），元素本身没有 uoffset；而 `Field` /
   `KeyValue` 的元素是 uoffset。混用会整天偏移。

#### 词汇表复用：Type union → format 字符串

`ArrowRead` 不重复定义一套类型系统。`type-format($tag, $type)` 把 FlatBuffers 的
`Type` union 翻译成 Arrow 的 format 字符串（`l` / `u` / `d:18,4,128` / `tsu:` …），
再交给写侧的 `Duckula::ArrowIPC::parse-format` 归一成 `%(kind => 'fixed')` 这类
词汇。于是：

- 解码分支与 `walk-node` 的编码分支一一对称（`fixed` / `utf8` / `list` 三种 buffer
  布局就是全部）；
- 写出侧修一个 format 解析 bug，读侧自动跟着修 —— v0.14.0 里 `'e'`（half）的
  precision 是 0 当假值处理导致漏判，就是这一次两边一起暴露出来的。

#### 列存 → Raku 值

```
定点宽度（int/float/date/time/timestamp/decimal/interval/fixedsizebinary）
    buffers: [validity, values]
bool
    buffers: [validity, bitmaps]
utf8 / binary / large*
    buffers: [validity, offsets, data]
list / large_list
    buffers: [validity, offsets] + 子节点递归
struct
    buffers: [validity] + 各子节点递归（无 offsets）
map
    buffers: [validity, int32 offsets] + entries 子节点（一个 Struct）
fixedsize_list / union
    明确 die
```

`struct` 与 `map` 是 v0.15.0 补上的，两者都不改变上面那套流式消费的规矩：

- **struct** 自己没有 offsets，一个 FieldNode + 一个 validity，然后各子列按声明
  顺序各来一遍；子列长度与父列相同，所以逐行拼值即可。
- **map** 在 Arrow 里就是 `List<Struct<key, value>>` —— 只有 offsets 要自己读，
  entries 整个交给 `decode-field` 当 Struct 解。这是规范省下来的力气：`KeyValue`
  不是新类型，是 struct 的一个特例。
- 元素大小写回时靠 `StructVal` / `MapVal`：**不能**用 Raku 的 `Hash`，因为它
  不保证遍历顺序，而 STRUCT 字面量必须按 schema 的顺序写字段名；Map 的键也不
  一定是字符串。两个类都只装一个 Array，属性用标量 `$.vals` /
  `$.pairs` —— `@`-sigil 属性装 Array 会被 itemize 一层，取出来就成了「一个
  元素的数组」。

`validity` 为空（长度 0）表示「这一列没有 NULL」，不能按"剩余字节"推断 ——
这正是 `Bytes` 要同时带 `base` 与 `len` 的原因：长度为 0 的合法 buffer 和
"窗口到末尾"是两件事。

节点与 buffer 是两条独立的流，都按**深度优先前序**排列。少消费一个 buffer，
后面整条流就错位，症状是"某列的值全变成隔壁列的"。所以这里只能严格按 schema 走。

#### 值怎么进 DuckDB

`Appender` 对 `Bool` / `Int` / `Rat` / `Num` / `Str` / `Blob` 有原生绑定，其它
走 `.Str`。Arrow 的时间和日期在 Raku 侧先转成 `YYYY-MM-DD[ HH:MM:SS.ffffff]` 文本，
DuckDB 自己 cast。

三种容器都渲染成 DuckDB **能 cast 回来**的文本：

| 类型 | 写法 |
|---|---|
| `LIST` | `[1, 2, NULL]` |
| `STRUCT` | `{'name': <value>, ...}` |
| `MAP` | `{'key'=<value>, ...}` |

这里的转义规则不是 SQL 标准的「单引号双写」，而是 DuckDB 自己打印 VARCHAR 时
用的那一套：**反斜杠双写、单引号写成 `\'`**。两种写法混用不会报错，只会静默
给出错误的字符串（`'q''r'` 被读成 `qr`），所以必须与打印格式对齐。

`MAP` 尤其要注意：`MAP {…}` 前缀和 `k:v` 冒号只在小写 SQL 字面量里成立，
`VARCHAR -> MAP` 的 cast 只认 `{k=v}`。

`BLOB` 在容器里也走 `\xNN` 转义 —— 而它得先经过容器字面量自身那一层反转义
（`\x00` 在那一层会被吃成 `x00`，字节就变成字面量 `x00`），所以反斜杠同样要
双写，`quoted-str` 一视同仁。

两处有意的降级：

| Arrow | DuckDB | 原因 |
|---|---|---|
| `Interval` | `VARCHAR` | Appender 的 cast 不支持 `VARCHAR -> INTERVAL`（DuckDB 只实现了 SQL 侧的 cast）。压成整数会丢语义：月不是固定天数 |
| `Duration` | `BIGINT` | 保留原始计数，单位随 format 字符串给出 |

`Decimal` 不走 `Num`：`1.10` 经 double 会变成 `1.1000000000000000888…`。这里用
Raku 的任意精度 `Int` 拼出十进制文本（4 个 u32 → 128 位有符号整数），
`DECIMAL(18,4)` 往返后仍是 `DECIMAL(18,4)`。

#### 临时表与命名

`read-arrow` 是**急切**的：必须现在就把内容落成表（v0.36 起默认由 DuckDB 的
`read_arrow` 做这件事，见 §8.41），表名默认 `__duckula_arrow_N`，进程内单调递增，
所以两次导入不会互相覆盖；`:$name` 可指定。
连接一关表就没了 —— 这是与 `read-parquet`（惰性、SQL 谓词、无中间表）最本质的
区别，也意味着 Frame 不能跨连接使用。

顺便一个坑：`state Int $seq = 0;` 写在 `do { }` 块里时编号会从 1 重来（每次进入
都可能是新闭包），第二次导入就覆盖了第一次的表。计数器因此放在模块作用域。

#### 怎么验

`t/17-arrow-read.rakutest`（40 项）：

- **自往返**：18 列覆盖全部标量类型 + `LIST` + `BLOB`，读回后逐列比对
  `describe` 类型字符串，再用 `EXCEPT ALL` 双向比对每一行；
- **嵌套自往返**：`STRUCT` / `MAP` / `LIST<STRUCT>` / 结构套结构，比对类型、
  双向 `EXCEPT ALL`、以及 `s.x` / `m['k']` / `ls[2].u` / `ns.a.p` 的叶子值；
- **别人的文件**：pyarrow 写一个 3 批次、含字典列 / list 列 / decimal 列的 250 行
  文件，我们读回来做聚合断言；再写一个 struct / list<struct> / map 且三层 NULL
  位置不同的文件，逐行比对；
- **坏输入**：缺文件、非 Arrow 字节、截断文件都必须 die 而不是解出垃圾行；
- **不支持类型**：`FixedSizeList` 的报错必须带列名。这个断言逼出一个改动 ——
  类型不支持的判定发生在 schema 解析阶段，那时只有 tag 数字，所以
  `parse-field` 要把它接住再抛一次，把列名补进去。

---

### 8.16 清洗与重塑（v0.16.0）

> 现状：阶段 11 的第一批。`concat` / `unique` / `value-counts` / `rename` /
> `drop` / `drop-nulls` / `fill-nulls` / `cast`，外加表达式级的 `col('x').cast(...)`。
> eager 与 lazy 两侧语义一致，回归 `t/18-clean.rakutest`（81 项）。

#### 为什么先做这批

阶段 0–10 把 Arrow 的读写和嵌套类型都闭合了，但那张 API 表仍然缺「日常动词」。
最要命的是**没有行拼接**：读十个 CSV 再合并，只能手写
`duckula.sql("select * from a union all by name select * from b")` —— 而这恰好是
`pd.concat` / `pl.concat` 的日常用法。Arrow 再完整也不能把这件事变简单。

判断标准就一条：**这批动作用户每天都在写，而每个都只要一行 SQL**。相比之下
`FixedSizeList` / `Union` 的读入属于「真实数据里几乎不出现」，收益完全不对等。

#### 一处语义，两个壳

所有 SQL 片段都放在 `Duckula::Clean`（纯函数，不依赖 Frame 类型），eager 与 lazy
各自把它塞进自己的壳里。这么分的理由和 `Duckula::Join` 一样：语义写两遍就一定会
漂 —— 第一版 `drop-nulls(:how<all>)` 就是这么差点在两条路径上"一致地错"。

lazy 侧并不是全部进计划树的，分界是**计划树能不能表达**：

| 算子 | eager | lazy | 分界原因 |
|---|---|---|---|
| `rename` / `drop` / `cast` | `SELECT <items>` | `Plan::Project` | 就是一个投影 |
| `drop-nulls` | `WHERE <pred>` | `Plan::Filter` | 就是一个过滤，能和相邻 filter 合并成一个 `WHERE` |
| `fill-nulls`（值 / mean / median） | 投影 | `Plan::Project` | 同上 |
| `fill-nulls`（ffill / bfill） | 三层嵌套 | `Plan::Project`（anchored） | 需要行序锚，渲染器已有这套 |
| `concat` | `UNION ALL BY NAME` | `Plan::Source` | `Plan::Query` 只描述单个 SELECT，表达不了集合运算 |
| `unique` / `value-counts` | 三层嵌套 / 分组 | `Plan::Source` | 同上（`DISTINCT ON`、窗口计数都没有对应的子句） |

"退化成 `Source`"不是放弃优化：`Source` 的参数照原顺序带上去，`collect` 时仍然
走绑定参数，只是计划树从这一点往下不再合并。

#### 行序：唯一真正需要动脑的地方

SQL 结果集没有行序，但四个语义都建立在"顺序"上：

- `unique(:keep<first>)`：留每组的第一行 —— 哪一行是第一行？
- `unique(:keep<last>)`：同理；
- `unique(:keep<none>)`：只留不重复的行，但仍然要保持原顺序；
- `fill-nulls(:strategy<ffill|bfill>)`：上一个/下一个非空值是哪个？

解法统一：内层 `row_number() OVER ()` 钉一个扫描序，按它做窗口计算，最后
`ORDER BY` 排回去再 `EXCLUDE` 掉辅助列。所以 Duckula 的 `unique` **保证保序**，
比 Polars 的 `unique` 更可预期（后者不保证），也更容易写成断言。

`unique(:keep<any>)` 是唯一的例外：`DISTINCT ON` 最省，但输出顺序由执行计划决定。
要顺序就选 `first` / `last`。

#### `UNION ALL BY NAME`

按位置的 `UNION ALL` 是个陷阱：两张表列序不同就会把「城市」拼进「金额」。
`BY NAME` 按名字对齐、缺的列补 NULL、列序取第一个分支再追加后续新列，正是 pandas
`concat` 的默认行为，也等于 Polars 的 `how="diagonal"`。

`:strict` 对应 Polars 的 `how="vertical"`：拼接前逐帧比对列集合，报错时说清
「少了什么、多了什么」。默认宽松是刻意的 —— pandas 用户的第一反应就是直接拼。

跨会话拼接直接拒绝：`Frame` 握着 `$.session`，而拼出来的 SQL 会在错误的连接上
执行，结果要么报错要么含糊。

#### 一次写反的谓词

`drop-nulls(:how<all>)` 的谓词第一版写成：

```
NOT (a IS NOT NULL AND b IS NOT NULL)      # 错：这是"至少一个为空"
```

于是它只留下了含空值的行 —— 与语义正好相反。正确写法是"全空的否定"：

```
NOT (a IS NULL AND b IS NULL)              # 对：至少一个非空
```

用「被丢掉的形状」来写谓词，比用德摩根展开成 `a IS NOT NULL OR b IS NOT NULL`
更不容易读反。测试里把行号 `[1,2,3,4,5]` 钉死，就是为了这种反向量身定做。

#### `fill-nulls` 的类型粒度

`coalesce("col", <literal>)` 要求字面量能隐式转成列类型。所以：

- `fill-nulls(:value(0))` 套在整帧上时，所有列必须彼此相容 —— 遇到 VARCHAR 列
  DuckDB 会直接拒绝（`Cannot mix values of type VARCHAR and INTEGER_LITERAL`）；
  混合类型请指定列子集。
- 而 `Frame` 是惰性的，这个错误在**物化**（`gist` / `rows` / `collect`）时才出现，
  不在调用时。文档里写清了这一点，否则用户会以为调用成功了。

不替用户加 `CAST` 是故意的：自动转成列类型意味着 `'abc'` 填 INT 列会变成 NULL，
静默丢数据比报错糟得多。

#### `cast` 的类型名为什么要白名单

`CAST(x AS ?)` 是语法错误 —— 类型名没法参数绑定，只能拼文本。于是它和列名一样
属于「必须由我们自己保证合法」的一类，走形态白名单（`Duckula::Clean::check-type-name`）：

```
BIGINT  DECIMAL(18,4)  VARCHAR[]  STRUCT(a INTEGER)  DOUBLE PRECISION
```

带引号、分号、注释符的一律拒绝。表达式的类型转换走 `col('x').cast('BIGINT')`，
列级的走 `$df.cast(id => 'VARCHAR')` —— 前者能塞进 `with-column` / `select`，
后者一次改一批。

#### 两个 Raku 坑

1. **`my List $x = ...` 会 itemize**。之后 `for $x -> $i` **只迭代一次**，把整个
   List 当成一个元素交出来，而 `$x.elems` 照样返回真实长度 —— 所以很难发现。
   第一版就因此把三个列名当成一个叫 `id g v` 的列名报错。现在 `Duckula::Clean`
   的参数一律用 `@`-sigil，调用侧也一律 `my @names = ...`。

2. **`[[3, 'b']]` 会摊平成 `[3, 'b']`**。数组构造符对单个数组参数会展开，所以
   "一行"的期望值必须写成 `[[3, 'b'],]`（带尾逗号）。`t/18` 里踩了两次。

### 8.17 重塑与概览（v0.17.0）

阶段 11 第二批，五个动词：`explode` / `unpivot` / `pivot` / `sample` / `describe`。
SQL 构件集中在 `Duckula::Reshape`（纯函数），eager / lazy 各套一层壳。与 §8.16
的分界线一样：能表达成投影的（`explode`）进计划树，其余退成 `Source` 节点。

**`pivot` 为什么不用 DuckDB 原生 PIVOT**：实测把 `PIVOT ... USING ...` 交给
`duckdb_extract_statements`，DuckDB 自己把它判成 **MULTI**（包成子查询也一样）。
只读守卫不能为它开口子 —— 一旦允许 MULTI，"只读"保证就形同虚设
（`statement 1: SELECT; statement 2: DELETE`）。改用条件聚合手搓：

```
SELECT "id", sum(CASE WHEN "g" = 'a' THEN "v" END) AS "a", ...
FROM (...) AS __duckula_pv_src GROUP BY "id" ORDER BY "id"
```

代价是调用时要先跑一次 `SELECT DISTINCT g` 拿分组值（唯一一个建算子就
读数据的动词，eager/lazy 都跑），好处是列名可控、聚合函数可任意组合。
`on` 的 NULL 值默认不成组，`:keep-nulls` 才加一列 `NULL`。多值列输出名为
`<值列>_<分组值>`，按分组值外层循环生成（实测列序 `v_a, id_a, v_b, id_b`）。
`count` 用 `count(CASE WHEN ... THEN x END)`：只数 x 非空的行，缺组补 `0`
而不是 NULL —— 这是 SQL `count` 的语义，文档按此写明。

**`explode` 的空行**：DuckDB 的 `unnest(empty_list)` 与 `unnest(NULL)` 都**不
产生行**，但 pandas / Polars 的 `explode` 保留一行 NULL。默认把两者替换成
`[NULL]` 再展开以贴合 DataFrame 语义，`:!keep-empty` 切回 DuckDB 原生行为。
多列写在同一个 SELECT 列表里天然 zip（`LEFT JOIN unnest` 多列会变成笛卡尔积，
实测 x=2 项、y=2 项出 4 行，所以不能用 JOIN）。

**`sample` 的两种形态**：`:n` → `RESERVOIR (n ROWS)`，`:frac` →
`BERNOULLI (p PERCENT)`，两者恰给一个；`:seed` → `REPEATABLE (seed)`。
注意 `n ROWS REPEATABLE (42)` 会被 DuckDB parser 拒（"Bernoulli cannot be
used with a discrete sample count"），所以按行数抽样必须显式写 `RESERVOIR`。

**`describe`** 走 `SUMMARIZE`，每列一行、12 个固定列（含类型、分位数、
空值率）。它是「每列一行」而非 pandas 的「每个统计量一行」，信息量更大；
eager/lazy 的 schema 天然一致。

**`unpivot` 用原生语法**：DuckDB 把它分类为 SELECT，可以直接包成子查询。
`on` 与 `index` 不允许重叠（一列不能既展开又保留）；默认列名撞上已有列时
`private-name` 加下划线。

`:` 命名参数用标量（`:$index` / `:$values`）而非 `:@index` —— 这样 Polars
风格的 `:index<id>` 与 `:index(<id>)` / `:index(['id'])` 都能用；`flatten-args`
再统一归一。

回归 `t/19-reshape.rakutest`（52 项）；双后端各 782 项全绿。

### 8.18 read-arrow 解码缓存（v0.18.0）

`read-arrow` 的瓶颈不在 DuckDB，而在自己解 FlatBuffers + 逐 cell 解码
（几十万行/秒量级）。同一份文件反复导入时，这段纯计算没必要重做。

**缓存的是纯解码产物，不是表，也不是字节**：`%(names, types, cols)`。
判据是「什么能跨 session 共享」——

| 产物 | 能否缓存 | 原因 |
|---|---|---|
| `Buf` / `Bytes` / `Tbl` | ✗ | 字节窗口持有底层 Buf，等于把整个文件钉在内存 |
| `AField` / schema | ✗ | 只在解码期用（算类型、字典映射），产物是类型串就够 |
| 列名 / 类型串 / 列值 | ✓ | 纯 Raku 值，不引用连接、Buf 或进程外资源 |
| 临时表 / Frame | ✗ | TEMP 表属于连接，连接一关就没了 |

`decode-arrow($path)` 被抽成纯函数（只 slurp + 解析 + 解码），`read-arrow`
查缓存、未命中才调它；拿到产物后**每次都重新建表 + Appender 灌入**——
这部分依赖具体连接，无法共享，但也比解码便宜得多。跨 session 命中时只
省解码，各自建表，Frame 仍归属于读它的 session。

**指纹 = 绝对路径 + 字节数 + mtime**。不用内容哈希：那要先 slurp 整个
文件，而 slurp 正是缓存想省掉的一部分。size + mtime 足以识别「写完又读」
这类常见变化；测试实测改写文件后指纹变、重解、读到新内容。

进程级缓存上限 8 个文件，FIFO 淘汰（解码结果是全部行数据，不设上限就从
优化变成内存泄漏）。`Lock` 保护 hits/misses/entries 计数和读写。公开
`$session.arrow-cache-stats` / `$session.clear-arrow-cache` 供观测与手动释放。

回归 `t/20-arrow-cache.rakutest`（30 项）；双后端各 812 项全绿。

### 8.19 逻辑索引：显式行号列（v0.21.0）

旧文档说「Duckula 没有 index」——准确的说法是**没有隐式 Index**。DuckDB 的
关系没有自带行号；硬搬 pandas 的隐藏 Index，就要在 sort / filter / join 之后
决定「旧行号还算不算数」，那是一套贯穿所有算子的元数据传播，和 SQL-first 冲突。

v0.21.0 走 Polars `with_row_index` 的路：**把行号作为一列显式产出**。
行号是一份普通数据，跟着行走，派生 Frame 不需要传元数据，也不会走丢。

| API | 语义 |
|---|---|
| `with-row-index(:$name, :$offset)` | `row_number() OVER () - 1 AS "index"`；同名列先 `EXCLUDE` 再覆盖 |
| `index(:$name, :$offset)` | 取行号列；当前没有就临时生成一列，不改动原 Frame（v0.28 起无参形态改返回 IndexLabels，见 §8.28） |
| `iloc($rows, :$name)` | Int / Range / Positional；负数借 `count(*) OVER ()` 从末尾算；List 按给定顺序返回 |
| `loc($col, $value)` | 按列值定位，走 Expr 的参数绑定；多条件可链式收窄 |
| `Series.index` | 无参时是 IndexLabels（v0.28）；带 `:name`/`:offset` 仍是 raw ColumnView，可继续 `.sum` / `.mean` |

**两个 SQL 坑**：

1. DuckDB 的 `EXCLUDE` 要求列真的存在，不能无脑带上 —— 只有覆盖同名列时才拼
   `SELECT * EXCLUDE ("index"), ...`，否则是 `SELECT *, ...`。
2. `iloc([...])` 若只写 `WHERE index IN (...)`，结果按源表顺序返回；pandas 的
   `iloc[[2,0]]` 要按用户给的顺序。所以外层加 `ORDER BY CASE ... END`，
   空 List 时要连 CASE 一起省掉，不然 DuckDB 报 `syntax error at or near "END"`。

**语义边界**：行号锚定的是「当前扫描序」（和 `tail` / `reverse` 一样）。要稳定的
编号就先 `sort` 再 `with-row-index`；先编号再 `sort`，行号会跟着各自那一行走。
`iloc` 不传 `:$name` 时，会按当前扫描序临时补一列 —— 这不是找回旧身份，
只是给当下这次取值编号。跨 Frame 的 Series 运算依旧拒绝按位置对齐。

回归 `t/23-index.rakutest`（34 项）；双端各 938 项全绿。

### 8.20 声明式 key 与按 key 对齐（v0.22.0）

行号列解决「按位置取」，这一层解决「按身份对齐」。pandas `set_index` 的
key 是**用户声明的真实列**，不是隐藏序号 —— 所以 sort / filter 之后它还在，
不需要每次派生都重新算。

| API | 语义 |
|---|---|
| `set-index(*@cols, :$append)` | 记录 key 列清单；列本身留在数据里（不像 pandas 会移走）；`:append` 追加 level |
| `index-cols` | 查看当前 key 声明 |
| `reset-index(:$drop)` / `reset-index($level, :$drop)` | 清掉全部或一个 level 的声明；`:drop` 顺手删列 |
| `reindex(*@rows)` | 按 key 值列表过滤+重排，缺失 key 留一行 NULL（LEFT JOIN） |
| Series 二元运算 | 同 Frame 直接算；不同 Frame 有相同 key 时 FULL OUTER JOIN 对齐 |

**元数据传播**是这一版最容易出错的地方。Frame 内部原来有 21 处直接
`Duckula::Frame.new(...)`，现在统一收口到 `derived()` —— 所有算子经它派生，
key 清单自然跟着走。LazyFrame 同样收口到 `!derive()`，`collect()` 再把声明
贴回 Frame。`rename` 会把 key 改成新列名，`drop` 会摘掉被删的 key；否则
元数据就会指向一个已经不存在的列。

**对齐 SQL** 用 `FULL OUTER JOIN`：只在一边出现的 key 也保留，对侧列是 NULL，
所以 `s1.add(s2)` 在缺行处自然是 NULL，和 pandas 的 index 对齐一致。
key 重复时两边做笛卡尔积，也和 pandas 一致。没有 key、key 名不同、跨 session
三种情况都在 `series-binop` 里明确拒绝，绝不退化成按位置对齐。

`reindex` 用一张带 `__duckula_ord` 的 `VALUES` 键表保序，再 LEFT JOIN 原关系；
多列 key 也一样写，不用为每列拼一段 `ORDER BY CASE`。

回归 `t/24-index-align.rakutest`（35 项）；双端各 973 项全绿。

**为什么不在 key 上自动建物理索引**：`set-index` 只记录 key 清单，SQL 一字不改；
DuckDB 的 ART 索引也仅适用于持久化基表的等值/IN 点查。Duckula 的 Frame 全是
子查询，绝大多数数据来自 CSV/Parquet 扫描，没有可索引的基表；隐式建索引只会
拖慢首次读取、多占内存，而分析型扫描（聚合、范围过滤）本来就用不上它。
要用就由用户自己对基表 `CREATE INDEX`（见 COOKBOOK 4.6），Duckula 不隐式
改变存储层。

### 8.21 Series 访问器：`.str` / `.dt`（v0.23.0）

pandas 日常代码里 `.str` / `.dt` 是第二高频的命名空间。v0.20.0 只在 Series 上
挂了几个扁平方法（`upper` / `lower` / `contains` / ...），覆盖不到切分、正则、
补位、时间部件这一整族。

**为什么访问器单独成模块、且必须在 Series 之前加载**：`Duckula::Expr`
顶部已经记过一次坑——类方法体里引用文件后面才声明的类名，Raku 的 resolver
会内部崩掉，报的是 `Use of Nil in string context` 而不是正常的 undeclared。
访问器若反向引用 `Duckula::Series` 就会踩同一个坑。解法是`Duckula::Accessor`
**完全不提 Series 类型**：它只持有「列名」和一支 `Expr --> Series` 闭包，
Series 在自己的 `str` / `dt` 方法里构造闭包时捕获 self。返回类型标注也一并去掉。
变换仍走 `!apply-expr`，所以拿回的 Series 照旧是 raw ColumnView，能直接 `.sum`。

| 命名空间 | 覆盖 |
|---|---|
| `.str` | `upper/lower/length/reverse`、`strip/lstrip/rstrip`、`starts-with/ends-with/contains/matches`、`replace/replace-regex/extract`、`split/split-part/slice`、`pad/zfill/repeat` |
| `.dt` | `year/month/day/hour/minute/second/millisecond/microsecond/quarter/week/dayofyear/dayofweek`、`date/time`、`floor/strftime/epoch/last-day` |

**防注入**：分隔符、正则、格式串、补位字符全部走 `sql-literal` 变成 SQL 字面量；
函数名写死在方法里，`dt.floor` 的 unit 过白名单。Expr 渲染的是可嵌入任意 SQL
的片段，没有位置可绑，所以绝不能让用户文本当标识符拼进去。每个 Expr 仍带来源
列名，Frame 的白名单校验照常生效。

**对齐 pandas 语义的四处**：

1. `str.slice(start, stop)` 是 0 基、`stop` 不含；DuckDB `substring` 是 1 基且
   第二参是长度，转成 `substring(col, start+1, stop-start)`。
2. `dt.dayofweek` 用 `isodow(col) - 1` —— duckdb 的 `dayofweek` 是 Sunday=0，
   `isodow` 是 Monday=1，后者减一才等于 pandas 的 Monday=0。
3. DuckDB 的 `millisecond(t)` / `microsecond(t)` 返回「秒部+小数部」的累计值
   （`10:20:30.123` → `30123`），pandas 只要小数部件，所以对 1000 / 1000000 取模。
4. `str.strip()` 只去空格，和 pandas 默认一致；要按字符集去得走 `sql()`。

**两个 DuckDB 事实**：没有 `title()` 函数（所以访问器不提供）；`date_trunc`
的参数顺序和别的函数相反，是 `date_trunc(part, value)`，所以 `dt.floor` 自己拼
SQL 而不走通用的 `call()` helper。

回归 `t/25-accessors.rakutest`（63 项）；双端各 1036 项全绿。

### 8.22 分组糖：transform / apply / crosstab / pivot-table（v0.24.0）

v0.7.0 的 `group-by().agg()` 已覆盖「折叠成每组一行」，但 pandas 用户日常还会撞上
四种写法：把组内统计广播回每行、按组级条件筛行、逐组跑自定义逻辑、交叉表/透视表。

| API | 实现 | 代价 |
|---|---|---|
| `group-by.transform(*exprs)` | 聚合表达式加 `.over(keys)` → `with-columns` | 一次 SQL，行数行序不变 |
| `group-by.filter(pred)` | 谓词投影成临时列 → 外层 WHERE → 摘掉临时列 | 一次 SQL |
| `group-by.apply(&fn)` | DISTINCT 取组键 → 每组过滤出子 Frame 调函数 → concat | **N+1 次 SQL** |
| `crosstab` | 条件聚合 + 外层窗口做归一化 | 一次 SQL + 一次 DISTINCT |
| `pivot-table` | 条件聚合 + `coalesce` 填充 + `GROUPING SETS` 边距 | 一次 SQL + 一次 DISTINCT |

**`transform` 为什么必须要求聚合表达式**：它的语义是「组内聚合成一个值再广播」，
不是任意逐行函数。`Expr.over()` 会把 `is-aggregate` 翻成 False（已经是逐行窗口值），
所以接下来 `with-columns` 不会误补 `OVER ()`。链式写法
`group-by('dept').transform(col('v').mean.alias('m'))` 等价于手写
`with-column(col('v').mean.over('dept').alias('m'))`，只是 key 不必重复。

**`filter` 的 SQL 限制**：WHERE 里不允许窗口函数（DuckDB 报
`WHERE clause cannot contain window functions!`）。所以先把整条谓词投影成
`__duckula_gfilter` 临时列，外层再按它过滤；列名和已有列冲突时自动加后缀，
最后一定摘掉临时列，不能让它漏进结果 schema。

**`apply` 明确拒绝两类输入**：表达式键（`col('x').upper.alias('u')`）在原 Frame 里
没有同名列，取不到组值回去过滤；LazyFrame 则先 `collect` 再 apply。返回必须是
Frame，否则报清楚。这是唯一一个会跑 N+1 次查询的动词，文档和 API 注释都标了
「数据量大优先 transform + filter」。

**归一化与边距**：crosstab 的 `normalize` 在外层做——内层出计数表，外层再套
`sum(...) OVER ()`。写进内层会和 GROUP BY 的聚合混在一起。pivot-table 的
`margins` 用 `GROUPING SETS ((keys), ())` 一次出明细与合计，合计行的 key 是
NULL，用 `coalesce(CAST(key AS VARCHAR), 'All')` 补成 'All'（代价是 key 列
变成字符串）。排序要按**底层列**是否为 NULL 判断合计行并置底：`ORDER BY
"g"` 在这里绑定的是底层分组列而不是输出别名，写 `CASE WHEN "g" = 'All'`
不会生效，实测会把 'All' 排到最前；改成 `CASE WHEN "g" IS NULL` 才对。

另一个小坑：pandas 的默认 `aggfunc` 叫 `mean`，DuckDB 的聚合函数叫 `avg`；
`check-agg` 白名单里只有 `avg`，接入层要做一次别名映射。

回归 `t/26-group-sugar.rakutest`（47 项）；双端各 1083 项全绿。

### 8.23 统计函数与 top-n（v0.25.0）

补齐 pandas 覆盖矩阵第 4 块。DuckDB 原生提供 `corr` / `covar_samp` /
`covar_pop` / `skewness` / `kurtosis`，所以这层主要是语义对齐和 SQL 构件。

| API | 语义 |
|---|---|
| `Series.corr($other, :$method)` | pearson（默认）/ spearman；跨 Frame 要有相同 `set-index` key |
| `Series.cov($other, :$ddof)` | 样本协方差，`:ddof(0)` 为总体 |
| `Series.skew` / `.kurt` | 偏度 / 超额峰度（DuckDB 的 `kurtosis` 即 pandas `excess=True`） |
| `Series.nlargest/nsmallest($n, :$keep)` | 返回仍是 raw ColumnView 的 Series |
| `Frame.corr/cov(:$columns, :$method, :$ddof)` | N×N 矩阵，首列行标签并 `set-index` |
| `Frame.skew/kurt(:$columns)` | 单行 Frame，列名保持原样 |
| `Frame.nlargest/nsmallest($n, $columns, :$keep)` | 多列排序，全部原列保留 |

**相关矩阵为什么不用 N 段 `UNION ALL`**：LazyFrame 的 relation-sql 可能带 `?`
占位符，复制 N 遍就要重复绑 N 遍参数。改成 `CROSS JOIN` 一张标签表 +
`CASE WHEN 标签 THEN corr(...) END` 条件聚合，源 SQL 只出现一次，一次扫描出
整张矩阵。行标签若撞上原列名会自动加下划线，并用 `set-index` 声明为 key，
这样 `.reindex('a')` 能按标签取行。

**spearman 的两个坑**：

1. DuckDB 不接受 `corr(rank() OVER (...), ...)`（窗口函数不能直接嵌进聚合），
   必须先投影 rank 再聚合。
2. NULL 的「排位」不能参与 corr。实测 `(a=7,b=10),(a=5,b=20)` 两个有效点
   外加两行单侧 NULL 时，直接给 rank 会算出 0.6 而不是 -1。修法是
   `CASE WHEN col IS NULL THEN NULL ELSE rank() OVER (ORDER BY col) END` ——
   NULL 行的秩是 NULL，`corr` 自然按 pairwise 忽略，和 pandas 一致。

**top-n 的破平局**：先给每行编扫描序 `__duckula_scan`，再用
`row_number() OVER (ORDER BY by..., scan ASC/DESC)` 取前 n。`keep=first`
取同值中扫描序最前的，`last` 取最后的，`all` 换成 `rank()` 保留并列。
辅助列起完会 `EXCLUDE` 掉，并且会避让真实列名。

回归 `t/27-stats.rakutest`（61 项）；双端各 1144 项全绿。

### 8.24 读侧补齐：JSON / Excel / Parquet（v0.26.0）

读侧最后两块拼图。三者对外形态一致：`read-*` 返回 eager `Frame`，`scan-*`
返回只攒计划的 `LazyFrame`（Excel 是例外，见下）。SQL 构件集中在
`Duckula::IO`，纯函数、不碰连接。

| API | SQL 来源 | 备注 |
|---|---|---|
| `read-json` / `scan-json` | `read_json_auto(?)` | JSON 数组与 NDJSON 自动嗅探；可 `:format<array\|newline_delimited\|unstructured>` |
| `read-parquet` / `scan-parquet` | `read_parquet(?)` | v0.4.0 起就有；本版补惰性回归 |
| `read-excel` / `scan-excel` | `read_xlsx(?)` 或 Raku 解码 | 扩展优先，缺失时回退 |
| `describe-excel` | 只看 zip 里的 workbook.xml | 返回全部 sheet 名 + 行列数 |

**防注入**：路径在 eager 路径里是 `Session.sql('SELECT ... (?)', $path)` 的绑定
参数，在 lazy 路径里是 `plan-source(sql, $path)` 的参数，`relation-sql` 里
看到的是 `render-bindings` 事后固化的字面量。选项不能绑定，所以 `format`
限定在 `<auto newline_delimited array unstructured>`、`records` 限定在
`<auto true false>`，`maximum-depth` 必须正整数，sheet 名和格式串走
`sql-literal`。测试里用 `o'rders.json` 这类路径验证过。

**Excel 为什么要回退**：`read_xlsx` 来自 DuckDB 的 `excel` 扩展。Windows 上
DB::DuckDB 链的是 `windows_amd64_mingw` 构建，官方扩展仓库对这个平台没有
`excel` 包（`INSTALL excel` 直接 404）；Linux 上则能正常安装。所以
`Duckula::IO::excel-available` 先试 `LOAD`，再试 `INSTALL`+`LOAD`，都不行就
交给 `Duckula::ExcelRead`：

1. 从 xlsx 的 central directory 读 zip 条目；deflate 用 `Compress::Zlib::Raw`
   的 `inflateInit2(stream, -15)` 解 raw deflate（普通 `uncompress` 要 zlib
   头，不能直接用）；
2. 解 `xl/sharedStrings.xml` / `sheetN.xml` 里的 shared string、inline string、
   数字、布尔与公式结果，按 `r="B2"` 这种列号放列，不靠单元格出现顺序；
3. 按列推类型（全数字 → DOUBLE，与 `read_xlsx` 对齐），建连接级临时表，
   用 `Session.insert` 灌行，再返回指向那张表的 Frame。

这个回退和 `read-arrow`（§8.18）是同一种折中：**只有字节解码在 Raku 里做，
算还是交给 DuckDB**。代价是急切、连接私有，且不支持样式、日期格式与合并
单元格——日期按 Excel 内部的序号读出。需要完整语义时用带 `excel` 扩展的
DuckDB 构建，上层 API 不变。

`scan-excel` 因为要先有临时表，建计划前会做一次急切读取；这点与
`scan-csv` / `scan-json` 不同，已在方法文档里注明。

回归 `t/28-io.rakutest`（31 项）；xlsx 夹具 `t/fixtures/simple.xlsx` 是最小的
sharedStrings 工作簿（Python 标准库 zipfile 生成，不依赖 openpyxl）。

### 8.25 常用属性与函数式 API（v0.27.0）

`dtypes` 走 `DESCRIBE SELECT * FROM (...)`，只问 schema 不搬数据。`info`
把每列的 `count(col)` 塞进同一条 SELECT，一次拿齐非空计数，拼成 pandas 风格
的文字摘要后**返回 Str**（Raku 不替用户打印）。`size = rows × cols`，
`empty = 没有行或没有列`。

`where` / `mask` 是逐列的条件替换，默认填 NULL。三个细节值得记：

- 条件为 NULL 时按 pandas 的 NaN 语义当 False：`COALESCE(cond, false)`；
- 替换值用 `TRY_CAST(lit AS <列类型>)`：把字符串写进 INTEGER 列得到 NULL，
  而不是整条查询被 DuckDB 的 Conversion Error 打断；类型名来自 DESCRIBE
  但仍过 ASCII 白名单；
- 条件可以是同会话的布尔 Series。这种 Series 通常是本 Frame 的派生
  （那一列已变成 true/false），若直接拿它的 SQL 当源，数据列也会变成布尔。
  所以按扫描序 `LEFT JOIN` 回原 Frame：数据取原值、条件取派生值。

`query` 是 `filter(Str)` 的别名，`where` / `mask` 的字符串片段走
`check-fragment`，带 `?` 时由 `render-bindings` 绑定。

`map` / `apply` 是**唯一会把值搬进 Raku 再写回**的一组算子。写回 SQL
（`Duckula::FrameOps`）踩过的坑都固化在代码里：

1. `row_number() OVER ()` 从 1 开始，VALUES 的序号也必须从 1 开始；
2. 不用 `SELECT * EXCLUDE (col)`——同名列 JOIN 进来后会被一起排除；
   改成显式投影列，中层改名、外层按原名投影；
3. 中层与外层都按扫描序 `ORDER BY`，否则 DuckDB 会重排；
4. NaN / Inf 写 NULL，Num 字面量显式 `::DOUBLE`（否则被推断成 DECIMAL，
   驱动再解码成字符串）；
5. NULL 不经用户闭包，原样保留。

代价是 N 行数据过一遍 Raku，不是向量化路径；需要高性能时写
`with-column(col(...))` 表达式。

### 8.26 时间序列（v0.27.0）

`Expr.!window-agg` 是 `rolling` / `expanding` 的共用骨架。`Duckula::TimeSeries`
只提供白名单函数名归一（`mean→avg`、`std→stddev_samp`、`var→var_samp`）与
帧子句，不引用 Expr/Frame 类型，避免预编译循环。`min-periods > 1` 时用
**同一个窗口帧**的 `count(col)` 做门槛；外包 CASE 后仍保留 Expr 的
`window` 属性，Frame.with-column 据此锚定行序。`center` 帧把窗口对称铺在
当前行两侧，偶数窗口多的一行放前面。

`pct-change(n)` 是 `x / NULLIF(lag(x, n), 0) - 1`：DuckDB 的 `1/0` 是 Inf，
pandas 是 NaN，这里统一给 NULL。

`ewm` 在 Raku 侧递推后经 `map` 那条 VALUES 路径写回，因此是非向量化算子。
`adjust=True`（默认）维护分子/分母两个衰减累积量，逐步除以分母；
`adjust=False` 只维护上一个值。`:span` / `:alpha` / `:halflife` 必须给且只给
一个，`halflife` 按 `alpha = 1 - 0.5^(1/halflife)` 换算。

`resample(rule, :on<col>)` 先把时间列换成桶起点（`SELECT * REPLACE`），
再交给现成的 `group-by(...).agg(...)`，最后按时间升序：聚合语义、列名
白名单和自动命名都无需重写。子日规则（可带倍数，如 `15min`）下推到
`time_bucket(INTERVAL '15 minutes', col)`；日以上用 `date_trunc`。
与 pandas 的差异：`M/Q/Y` 落在周期**起点**（接近 Polars 的 `dt.truncate`），
日历单位不接受倍数。`Duckula::Resample` 不引用 Frame 类型，`agg` 由调用方
传入表达式。

### 8.27 导出侧：JSON / XLSX（v0.27.0）

`to-json` 走 `COPY (...) TO 'file' (FORMAT JSON, ARRAY true)` 或
`FORMAT NDJSON`；路径走 `sql-literal`，格式字符串白名单。

`to-excel` 曾尝试优先用 DuckDB 的 `COPY ... (FORMAT XLSX)`，实测在本机
v2.0 上导出的文件**没有表头行**，用 `read_xlsx` 读回会把第一行数据当表头、
少一行；Windows mingw 构建在官方扩展仓库里也没有 excel。于是改为一律用
纯 Raku 写最小 OOXML：ZIP 用 method 0（stored，不需要 zlib/adflate），
CRC32 自己算，字符串用 inlineStr，不写样式表。`Duckula::ExcelWrite` 里
两个 Raku 层面的坑已注明——双引号插值里 `$v</v>` 会被解析成关联下标
`$v{'/v'}`，必须写 `{$v}</v>`；`utf8` 是 `Buf[uint8]` 子类，
不能绑定到 `Buf:D` 参数。sheet 名限制 31 字符并拒绝 `[]:*?/\`。

`Frame.to-excel` 把已物化的 rows/names 交给 Write（ColumnView 解码路径），
比 `Result.arrays` 在 rakupp 上稳定；`LazyFrame.to-excel` 先 `collect`，
其余导出仍直接渲染 SQL，不额外取数。沙箱会话对所有写文件入口一律拒绝。

回归 `t/29-frame-api.rakutest`（33 项）、`t/30-timeseries.rakutest`（39 项）、
`t/31-write-more.rakutest`（26 项）。Windows 与 WSL MoarVM 均为 1273 项全绿；
rakupp 新增 98 项全过，全量仍有 HUGEINT / Arrow IPC / explode / `for |$s`
四处既有失败（与本次改动无关）。

### 8.28 真正的 Index / MultiIndex（v0.28.0）

v0.21 的显式行号与 v0.22 的 `index-cols` 元数据解决了「按位置取」和
「按身份对齐」，但还不是一个 Index 对象：没有 `names/nlevels`，多列 key
只在 `reindex`/对齐里体现，拿不到标签本身，也没有 `xs/swaplevel/sort_index`。

这一版新增 `Duckula::IndexLabels`（类名避开已有的 `Duckula::Index` SQL 构件模块）。
它只持有**来源（Frame 或 LazyFrame）+ level 列名**：有 key 时 level 就是那几列，
没有 key 时 level 是临时生成的 0 基行号。所有取值都延迟到 `to-list`/`rows`/
`contains`/`is-unique` 等方法被调用时才执行 SQL，底层仍是普通 DuckDB 列，
不改变 v0.21 以来「不藏隐藏索引列」的边界。

| API | 语义 |
|---|---|
| `Frame.index()` / `Series.index()` | 无参返回 `IndexLabels`；`:name`/`:offset` 仍返回旧的行号 Series |
| `IndexLabels.names/name/nlevels` | level 名 / 单 level 名 / 层数 |
| `IndexLabels.to-list/rows/elems` | 单 level 给标量列表，多 level 给标签元组列表 |
| `IndexLabels.is-unique/contains` | 用 `SELECT DISTINCT` 与 `EXISTS` 下推，标签走 `sql-literal` |
| `IndexLabels.get-level-values` | 取某一层，返回 raw Series |
| `Frame.loc(标签)` | 单 level 传标量、多 level 传完整元组，编译成 `Expr` 合取 |
| `Frame.xs(value, :level)` | 按层横切并摘掉该层 |
| `Frame.sort-index(:$desc)` | 所有 level 进 `ORDER BY` |
| `Frame.swaplevel` / `droplevel` | 纯元数据重排/删层，SQL 不动 |
| `set-index(:append)` / `reset-index(:level)` | 增删 level，列本身保留（`:drop` 才删列） |

`LazyFrame` 镜像同一套 API：`index()` 返回持有 lazy source 的 `IndexLabels`，
`loc/xs/sort-index/swaplevel/droplevel/reset-index` 只改 Plan 包装层与元数据，
`collect()` 再把 key 声明贴回 Frame。`loc` 的值经 `Expr` 的 `sql-literal`
写入，所以 `O'Brien` 这类标签与注入形状的字符串都只是值。

回归 `t/32-index-labels.rakutest`（84 项）。Windows 与 WSL MoarVM 均为
1357 项全绿；rakupp 新增 84 项全过。

### 8.29 SQL 库读写与时区/Period（v0.29.0）

**SQL 库读写。** 新模块 `Duckula::SqlDb` 把 pandas 的 `read_sql` / `to_sql`
落到 DuckDB 原生的 `ATTACH` 上——sqlite/postgres 那些要装扩展的在当前 mingw
构建里装不上（和 excel 一样），所以只支持 DuckDB 自己的 `.duckdb` 库文件。
外部库的表必须写 `<alias>.<table>` 限定名（DuckDB 不跨 catalog 搜裸名），
`read-sql-table` / `scan-sql-table` 帮你省掉前缀。防注入延续 §9：路径走
`sql-literal`（ATTACH 不接受绑定参数）、别名/表名/schema 走 `quote-ident`、
`if_exists` 走白名单、用户 SQL 照旧过 Guard 的只读判定。

`attach-db` 幂等：先查 `duckdb_databases()`，同路径同别名直接复用（DuckDB
不允许同一别名换 READ_ONLY/READ_WRITE 模式重挂），路径不同则报错。`to-sql`
的 `:if-exists` 三态对齐 pandas——`fail`（已存在报错）/ `replace`（默认，
重建）/ `append`（INSERT，返回本次插入行数而非表总行数）。写外部库要求非
沙箱会话；写当前库不受限，因为数据不出库。

`list-dbs` 把 `duckdb_databases()` 用 `string_agg` 拼成单个非 nullable 的
VARCHAR 再 Raku 侧 split——`path` 的 nullable bitmap 与 `readonly` 的 BOOLEAN
bitmap 都会踩 DB::DuckDB 在 rakupp 上的既有解码缺陷，单列纯字符串两端都稳。

**时区与 Period。** 加在 `Duckula::TimeSeries`（SQL 构造函数）与
`Duckula::DtAccessor` / `Duckula::Expr`（方法层）：

| API | SQL | 语义 |
|---|---|---|
| `dt.tz-localize($tz)` | `CAST(col AS TIMESTAMP) AT TIME ZONE 'tz'` | naive 墙钟钉到时区 → TIMESTAMPTZ |
| `dt.tz-convert($tz)` | `CAST(col AS TIMESTAMPTZ) AT TIME ZONE 'tz'` | 同一时刻换时区显示 → TIMESTAMP |
| `dt.tz-offset($tz)` | 两个 localize 的 `epoch` 差 / 3600 | 相对 UTC 的偏移小时数（8 / 5.5） |
| `dt.to-period($freq)` | `date_trunc(part, col)` | 周期起点 |
| `dt.period-end($freq)` | 起点 + 一步 − 1 秒 | 周期终点（最后一秒） |
| `dt.period-ordinal($freq)` | `year/quarter/month/...` | 周期内序号 |

时区名与频率都走校验 + `sql-literal`/白名单。偏移不用 `strftime('%z')`——
那个取的是**会话时区**，与目标时区无关；改用两个 `AT TIME ZONE` 的 epoch
差才与目标时区绑定。TIMESTAMPTZ 的显示也跟随会话时区，所以测 UTC 要再
`tz-convert('UTC')` 回墙钟比较，而不是读显示串。

回归 `t/33-sql-db.rakutest`（31 项）与 `t/34-tz-period.rakutest`（27 项）。
Windows 与 WSL MoarVM 均为 1415 项全绿；rakupp 新增 58 项全过，全量仍是
HUGEINT / Arrow IPC / explode / `for |$s` 四处既有失败。

### 8.30 dtype 系统：nullable 类型与 Categorical（v0.30.0）

新模块 `Duckula::Dtype` 把 pandas 的两层类型信息分开装：**物理类型**仍是
DuckDB 的 `DESCRIBE` 结果（`.dtypes` 保持原样），**逻辑 dtype** 是贴在列上的
元数据（`.schema` / `.dtype-of` / `Series.dtype` 返回 `Duckula::Dtype`）。
这样能补上 SQL 类型里没有的语义，又不碰执行路径 —— 所有计算照旧下推 DuckDB。

`dtype($spec)` 接受三类写法：pandas 扩展 dtype（`Int64` / `Float32` /
`boolean` / `string`，默认可空）、numpy 风格（`int64` / `float64` / `bool`，
默认非空）、带时区的 `datetime64[ns, Asia/Shanghai]`（时区名过
`check-tz`，物理类型 TIMESTAMPTZ）；没见过的字符串当原生 SQL 类型，
仍过 `Clean::check-type-name` 的形态白名单。非空 dtype 在 cast 前会跑
`SELECT count(*) FILTER (WHERE col IS NULL)` 真正检查，`:strict` 可让可空
dtype 也检查；因此 `astype('int64')` 遇到 NA 报错而 `astype('Int64')` 放行的
pandas 差异是实打实的，不是只改了个名字。

Categorical 物理存 VARCHAR：cast 时用 `CASE ... IN (字面量...)` 把未知值
变成 NULL（与 pandas `CategoricalDtype` 一致），类别顺序只存在 Dtype 元数据里。
`.cat.codes` 由 `CASE WHEN col = 'x' THEN i ...` 现算，不加隐藏列、不改源表；
类别没给时先 `SELECT DISTINCT CAST(col AS VARCHAR) ... ORDER BY 1` 推断。
列值用 `sql-literal` 转义，列名用 `quote-ident`，类型名过白名单，注入形状
挡在拼 SQL 之前。元数据通过 `Frame.derived` / `LazyFrame.!derive` 传播，
`LazyFrame.collect` 时贴回结果 Frame，所以两条路径的 `.cat` / `.schema` 一致。

顺带把 `Frame.info` 与非空检查里的 `count()` 包成 `CAST(... AS VARCHAR)`：
DuckDB 把 count 标成 nullable BIGINT，rakupp 上 DB::DuckDB 的 bitmap 解码会崩，
`deserialize → .Int` 回整数能绕开这个既有缺陷（与 §8.29 的 `list-dbs` 同因）。

`Frame` 与 `LazyFrame` 都有了 `astype` 别名；`Series.cast` / `.astype` 既接受
字符串也接受 Dtype 对象。回归 `t/35-dtype.rakutest`（58 项），全量 1473 项。

### 8.31 函数式与对齐长尾（v0.31.0）

**merge_asof。** 新模块 `Duckula::AsOf` 只生成 SQL 构件，不引用 Frame，
eager / lazy 共用同一套列名校验。backward / forward 直接下推 DuckDB 原生
`ASOF [LEFT] JOIN`（`:how<inner>` 换成不带 LEFT 的形式）；DuckDB 没有 nearest
模式，所以 nearest 走普通 LEFT JOIN + `QUALIFY row_number() OVER (PARTITION BY
左表行号 ORDER BY abs(左键 − 右键)) = 1`，代价更高但语义正确。`:by` 是等值
分组键，`:tolerance` 在时间类型上变成 `INTERVAL 'n seconds'`、其它类型走
数值字面量（DATE − DATE 在 DuckDB 里是天数，不能跟 INTERVAL 比）。
ASOF JOIN 不保证左表行序，SQL 末尾按 `on` 键（再按 `by` 键）排序，对齐 pandas。
惰性路径把右侧占位符用 `render-bindings` 固化、左侧参数留到 collect 再绑定。

**函数式。** `pipe` 加在 Frame / LazyFrame / Series / GroupBy 上：
`&fn(self, |@args, |%kw)`，链式复用不引入新语义。`applymap` 是
`apply(:axis(0))` 的 pandas 别名（逐元素走 Raku 闭包，再按扫描序写回）。

**对齐。** `combine-first` 按声明的 key 做 FULL OUTER JOIN，每列取
`coalesce(l.col, r.col)`；Series 同一来源时直接 coalesce 两列，不同来源
要求相同 key。Frame 版本会带上右侧独有列，右侧重复列不再多输出一遍。
`verify_integrity` 用 `GROUP BY key HAVING count(*) > 1 LIMIT 1` 检查重复标签，
有重复就报错（不解码 count 值，rakupp 上也稳）。`reindex(:fill)` 用
`coalesce(f.col, 字面量)` 给缺失行补值，但 key 列维持原有 LEFT JOIN 语义
（缺失仍是 NULL），所以 t/24 里固化的默认行为没变。

顺带修了 v0.30 留下的一个元数据漏洞：`set-index` / `reset-index` /
`swaplevel` / `droplevel` 以前直接 `Frame.new`，绕过了 `derived` 的 dtype
传播；现在统一走 `derived(:$index-cols)`。`derived` 因此新增 `:index-cols`
具名参数。回归 `t/36-longtail.rakutest`（34 项），全量 1507 项。

### 8.31.1 Arrow IPC 的 rakupp 指针归一化（v0.31.1）

rakupp 的 NativeCall 在索引 `CArray[Pointer]` 时给出的是 `CArray[int64]`
元素，而 MoarVM 给出 `Pointer`。此前 `DB::DuckDB::Arrow` 的 `Schema.column`
把该元素直接塞进 `has Pointer $.addr`，`Duckula::ArrowIPC::ArrayView.buffer`
也直接把它作为 `--> Pointer` 返回，于是 rakupp 下第一次 `write-ipc` 就在
类型检查处失败（测试里表现为文件空、chunk "没产出"——其实是 schema 传完了、
写消息前就崩了）。

修复分两层：`DB::DuckDB` 1.2.1 在 `Column.buffer/children`、`Chunk.column`、
`Schema.column` 和 import 出参处统一 `Pointer.new($raw.Int)`；Duckula 在
`ArrayView.buffer/children`、`array-at` 做同样的归一化，并把
`ArrowRead::Bytes` 的指针属性从 `Pointer[uint8]` 放宽成 `Pointer`
（rakupp 的 `nativecast(Pointer[uint8], Buf)` 返回未参数化 Pointer）。
顺手去掉 `DB::DuckDB` 源码里的 UTF-8 BOM——rakupp 不接受 BOM。

结果：rakupp 下 `t/14-arrow-ipc.rakutest` 38 项全过（此前 3 项失败），
`t/20-arrow-cache` 只剩嵌套容器渲染这一处既有失败；`t/17-arrow-read`
则推进到更后面的 Appender 列表写入差异。MoarVM 两端全量 1507 项仍全绿。

### 8.32 Arrow::IPC 拆包：驱动无关的 FlatBuffers 编解码（v0.32.0）

此前 `Duckula::ArrowIPC`（1008 行）与 `Duckula::ArrowRead`（1170 行）把三件
不同的事混在一个模块里：FlatBuffers 编解码、Arrow C Data Interface 的视图
适配、以及 DuckDB 类型映射 / 建表灌数据。结果是 Rakuish 或 DB::DuckDB 要用
Arrow IPC 就得依赖整个 Duckula。

v0.32.0 把前两件抽成独立发行包 **`Arrow::IPC` 0.1.0**（`C:/Users/Admin/Arrow-IPC`）：

| 独立包模块 | 内容 | 依赖 |
|---|---|---|
| `Arrow::IPC::FlatBuf` | 小端 FlatBuffers 构造器（table/vector/string/对齐） | `NativeCall` |
| `Arrow::IPC::Format` | Arrow format 串 <-> Type union 标签 | 无 |
| `Arrow::IPC::CData` | ArrowArray/ArrowSchema 的 CStruct + 鸭子视图 + 指针归一化 | `NativeCall` |
| `Arrow::IPC::Write` | schema/record/dictionary batch + footer + `emit-ipc` | 上面三个 |
| `Arrow::IPC::Read` | `Bytes`/`Tbl`/`AField` + 嵌套列解码 + `decode-ipc` | Format |

独立包**不 use DB::DuckDB / Duckula**：写侧靠鸭子接口
（`.schema` / `.chunks(&code)` / `.column($i)` / `.buffer($j)`），读侧输出
Arrow format 串而非 DuckDB 类型串。CStruct 声明是 Arrow 标准布局，不属于
任何驱动，所以可以安全地放在独立包里——rakupp 的 `CArray[Pointer]` 归一化
也随 `CData` / `Bytes` 一起搬过去，行为不变。

Duckula 侧只剩两层薄适配（合计 337 行，原 2178 行）：

- `Duckula::ArrowIPC`（17 行）：`write-ipc` / `ipc-buf` / `parse-format` 转发；
- `Duckula::ArrowRead`（320 行）：`duck-type`（Arrow format -> DuckDB 类型，
  含 list/struct/map 递归）、`render`/`cell`（DuckDB 容器字面量）、
  `read-arrow`（CREATE TEMP TABLE + Appender）、解码缓存。

`Session` / `Frame` / `Arrow` 的公开 API 完全不变。回归
`t/01-ipc.rakutest`（29 项，只 use `Arrow::IPC`）、
`t/02-write.rakutest`（12 项，用真实 C-data 视图），
Duckula 全量 1507 项保持全绿——包括 pyarrow 互操作。

### 8.33 Expr helpers：让 SQL 片段也带白名单与窗口锚定（v0.33.0）

从 ibis 迁移到 Duckula 时发现一类反复出现的样板：`CASE WHEN` / `least` /
`greatest` / `IN (SELECT ...)` 这些 DuckDB 原生写法，调用方只能自己
`Duckula::Expr.new(sql => ...)`，然后很容易漏掉两件事：

1. **列名白名单**（`$.columns`）——漏了以后 `with-column` 的 `check-columns`
   形同虚设，拼错列名要到 DuckDB 运行时才报；
2. **窗口锚定**（`$.window`）——手写 `lag(...) OVER (...)` 只放进 `sql` 而不
   设置 `window`，`with-column` 会当普通投影处理，DuckDB 报
   `Window functions are not supported here`。

v0.33.0 在 `Duckula::Expr` 增加 7 个导出 helper，把这两项信息随 Expr 一起构造出来：

| helper | 对应 ibis / SQL | 关键点 |
|---|---|---|
| `sql-expr($sql, *@cols, :$window, :$label)` | 任意受信任片段 | 列名进白名单；含窗口函数时必须传 `:window`，且 `OVER (...)` 仍要写进 `$sql` |
| `case-when($cond, $val, ..., :$else)` | `ibis.cases(...)` | 支持扁平 cond/value 对或单个分支数组；分支顺序保留 |
| `least(*@v)` / `greatest(*@v)` | `ibis.least` / `ibis.greatest` | 参数可为 Expr 或字面量，列集合取并集 |
| `coalesce(*@v)` | SQL `COALESCE` | 适合嵌在别的表达式里，比 `Frame.fill-nulls` 少一层投影 |
| `isin-subquery($v, $sql)` | `series.isin(另一表列)` | 子查询过 `check-fragment`（单语句 / 占位符），左侧列仍进白名单 |
| `lag-default($v, $n, *@by, :$order-by, :$default)` | `col.lag(n, default)` | 直接生成 `coalesce(lag(...) OVER (...), default)`，并保留 `window` 属性 |

设计上仍坚持「Duckula 是翻译层」：这些 helper 只拼字符串，不取数、不执行。
与已内置的 `.cum-sum` 配合，可以把 ibis 的 `w(key, order)` 窗口完整搬过来——
`cum-sum` 用 `ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`（与 ibis
`preceding=None, following=0` 一致），而 `.sum.over(:order-by)` 用的是 SQL 默认
`RANGE` 帧，遇到重复排序键会并组，**不能**代替累计和。

回归：`t/37-expr-helpers.rakutest` 21 项（渲染、真实执行、白名单与窗口锚定、
参数校验），eager/lazy 同语义。

### 8.34 to-excel 的 CRC32 瓶颈（v0.33.1）

`Duckula::ExcelWrite` 用 ZIP stored（method 0）生成最小 OOXML 包，每个条目都要算
CRC32。原先是纯 Raku 逐字节循环：9.5MB 的 sheet XML 实测 **34.6 秒**，占
`to-excel` 总时间的绝大部分。换成 zlib 的原生 `crc32`（`nativecast` 把 `Buf`
当 `CArray[int8]` 指针传入，零拷贝）后降到 **0.036 秒**，快 1000 倍。

要点：
- `is native` 必须是编译期常量，不能用运行时函数返回值；按 `$*VM.config<dll>`
  在编译期选库名（Windows 用 zef 模块自带的 `zlib1.dll`，Linux/macOS 用系统库）。
- **不要 `use Compress::Zlib::Raw`**：它的 `Distribution::Resource.Str` 在 precomp
  序列化时会报 `Missing serialize REPR function for REPR VMException`，连带整个
  Duckula 加载失败。直接 NativeCall 声明 `crc32` 即可。
- 原生返回 signed int，`+& 0xFFFFFFFF` 归一化后与纯 Raku 版一致；初始化时探测
  一次，失败则退回纯 Raku 实现。
- 列字母 `col-letter($i)` 改为每行只算一次（原先是 rows×cols 次）。

效果：836k 行 Excel → SQL → 18.5k 行 Excel 全流程从 56.5 秒降到 31.4 秒
（参考表也预转成 CSV 走 DuckDB 原生读取），与 ibis 版 44.5 秒相比更快，且
结果逐字段零差异。

### 8.35 read-excel 的 sheet XML 内存/时间炸弹（v0.34.0）

`Duckula::ExcelRead` 原先走纯 Raku 解 OOXML：正则 `:g` 一次性为整张 sheet
生成 Match 对象，85 万行的 sheet XML 解压后约 905MB，实测 3.7GB 内存 /
4 分钟仍跑不完。v0.34.0 分两层处理：

1. **兜底路径也改流式**：`shared-strings()` 与 `each-row()` 用手写 `index`
   扫描替代正则 `:g`，逐行回调灌入临时表；`:all-varchar` 且带表头时只扫描
   一遍，默认模式为类型推断扫描两遍，但不再把整张表驻留在 Raku 数组里。
2. **大文件快路径**：探测带 `excel` 扩展的 Python duckdb，把 xlsx 先转 UTF-8
   CSV，再由 DuckDB `read_csv` 建临时表。Windows mingw 版 DuckDB 没有 excel
   扩展且官方仓库 404，但 Python wheel 自带；实测 142MB 输入转换 14.5 秒，
   9.5MB / 18,525 行结果文件读取 1.89 秒。

要点：
- 解释器按 `DUCKULA_PYTHON` → `python` → `python3` → 本地已知路径探测，
  probe 只做一次；`DUCKULA_XLSX_PY_DISABLE=1` 可完全关闭，回纯 Raku。
- 阈值默认 5MB，`DUCKULA_XLSX_PY_MIN=0` 可强制走快路径便于测试。
- 路径和 sheet 名通过 `sys.argv` 传入 Python，SQL 字面量在脚本内转义，
  不把用户数据拼进 Python 源码；临时 CSV 在进程结束时清理。
- `:all-varchar` 时 Python 侧也用 `read_xlsx(all_varchar=true)`，避免
  `100` 变成 `100.0`；默认模式保留 DuckDB 推断，数值列与兜底同为 DOUBLE。
- `our $LAST-READER` 记录最后一次是 `python-csv` 还是 `raku`，方便排障。

回归：`t/28-io.rakutest` 新增 4 项强制快路径比对；Windows MoarVM 39 文件
1537 项全绿，WSL MoarVM / rakupp 上 Python 不可用时自动跳过并仍全绿。

### 8.36 Excel 读写全面原生化（v0.35.0）

v0.34.0 走 Python duckdb 快路径，根因是当时 `Alien::Libduckdb` 在 Windows
回退到 MinGW 源码构建（`windows_amd64_mingw`），官方扩展仓库没有对应的
`excel` 扩展包（404）。升级 `Alien::Libduckdb` 1.2.1 后 Windows 默认使用
官方 `windows_amd64` 预编译 DLL，`DB::DuckDB` 1.2.2 原生 `read_xlsx` /
`COPY ... (FORMAT XLSX)` 全部可用，外部 Python 依赖不再需要。

读侧：`Session.read-excel` 本来就已优先原生，实测 9.5MB / 18,525 行约
1.1 秒。`Duckula::ExcelRead` 的 Python CSV 快路径降级为显式 opt-in，必须
`DUCKULA_XLSX_PY=1` 才启用；默认即使设了 `DUCKULA_XLSX_PY_MIN=0` 也不触发，
彻底消除"读大 Excel 要装 Python duckdb"的隐含要求。纯 Raku 流式兜底仍保留，
供没有 excel 扩展的连接使用。

写侧原先是真瓶颈：`Frame.to-excel` 无条件 `self.rows` 把整张结果集物化成
Raku 的 Array-of-Array，86 万行会吃掉十几 GB。v0.35.0 改为：

| 条件 | 路径 | 数据是否进 Raku |
|---|---|---|
| 默认 sheet + 有 excel 扩展 | `COPY (<sql>) TO <path> (FORMAT XLSX, HEADER true)` | 否，DuckDB 直写 |
| 自定义 sheet 名 / 无扩展 | 纯 Raku OOXML 兜底 | 是，惰性物化 |

要点：
- 旧注释"COPY 出来的文件没有表头"是 mingw/旧构建行为；官方 2.0.0 的
  `HEADER true` 实测带表头且可读回，数值列仍按 DOUBLE 与兜底一致。
- `rows` / `names` 参数在 `Write::write-excel` 里接受 thunk，原生路径根本
  不求值；`LazyFrame.to-excel` 连 `collect` 都推迟到兜底时才做一次。
- 自定义 sheet 名 DuckDB COPY 不支持，仍走兜底以保证 sheet 名/行序一致。

实测：18,525 行 14 列读 → 写 → 读回全流程 **1.76 秒**，行数/列数一致。
回归：`t/28-io.rakutest` 39 项、`t/31-write-more` 26 项、`t/38-excel-crc` 5 项全绿。

### 8.37 ipc-buf 对 timestamptz 产出非法 FlatBuffers（v0.35.1，issue IKXKJW）

现象：读入含 `TIMESTAMP WITH TIME ZONE` 的 Arrow 后，`$frame.ipc-buf`
产出的 stream 字节 pyarrow `open_stream` 报 `Invalid flatbuffers message`，
`Arrow::IPC::decode-ipc` 直接段错误；无时区 timestamp 正常。

根因在 `Arrow::IPC::Write::build-type` 的 Timestamp 分支：Arrow fbs 里
`table Timestamp { unit: TimeUnit; timezone: string; }`，`timezone` 是 string
字段，FlatBuffers 要求 table 槽位放一个 **uoffset 引用**（指向先写好的字符串
对象）。原实现直接 `prepend-string($tz); slot(1)`，把字符串的 int32 长度前缀
（`"Asia/Shanghai"` 是 13）当成字段值；reader 解引用时跳到缓冲区外，整个
metadata 在 flatbuffers 层就不可解析。对照正常字段（`build-field` 里的
`name`）一直是「先 `prepend-string` 拿 offset，再 `prepend-uoffset`」两步。

修复（`Arrow::IPC` 0.1.1）：
- timezone 改为「写字符串 → 记 offset → table 里 `prepend-uoffset`」。
- 顺带按官方 `Schema.fbs` 校正 `unit`：`Timestamp.unit` / `Interval.unit`
  **无默认值必须写**（原来 `!= 0` 会漏掉 SECOND）；`Time.unit` /
  `Duration.unit` 默认 MILLISECOND(1)（原来 `!= 0` 会在 SECOND 时省略导致
  读回 1，在 MILLISECOND 时多写）。

Duckula 侧把依赖提到 `Arrow::IPC:ver<0.1.1+>`，新增
`t/39-ipc-timestamptz.rakutest`：SQL timestamptz → `ipc-buf` → pyarrow
`open_stream`，验证行数、时区名保留。Arrow::IPC 侧新增
`t/03-timestamp-tz.rakutest` 验证包自身写出→解码不崩。两包 Windows / WSL
MoarVM / rakupp 三端全绿。

### 8.38 `$df.elems` 为了一个行数把整张表搬进 Raku（v0.35.3）

现象：`$df.elems` / `$df.shape` / `$df.empty` / `$df.size` 这些「只要一个数字」
的入口，内部都是 `self!materialize; @!rows.elems` —— 为了数行数先把**全部行**
经 ColumnView 解码成 Raku Array-of-Array。86 万行 × 36 列的表就是十几 GB，
而这条路径只该回答一个整数。

这是 §8.35 / §8.36 同一类坑的第三个入口：`rows` 要数据（该物化）、`gist` 只是
排版预览（后来在 §8.40 也改成 `LIMIT` 了），而 `elems` 只要计数 ——
**计数是聚合，不是取数**。

修复（`Frame.elems`）：

```raku
method elems(--> Int) {
    return @!rows.elems if $!materialized;          # 已物化：数内存里的行
    my Str $q = 'SELECT CAST(count(*) AS VARCHAR) AS "__duckula_n"'
              ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_count';
    $!session.conn.query($q).value.Int;
}
```

几点设计取舍：

- **不缓存**。Frame 是「一条 SELECT」，重复 `elems` 就重复数一次；缓存行数会
  和 `names` 缓存语义不一致（`names` 是 schema，数据变了也不变；行数会变）。
  实测 100 万行 `count(*)` 在 DuckDB 里 2~55 ms，不值得为它引入陈旧状态。
- **`CAST(... AS VARCHAR)`**：`count()` 是 nullable BIGINT，rakupp 上
  DB::DuckDB 的 bitmap 解码对 nullable BIGINT 有既有缺陷（§8.29），转字符串
  再 `.Int` 两端都稳 —— 与 `info` 里同一套写法。
- **已物化走内存**：`rows` 之后 `elems` 不该再多查一次。

代价：`elems` 之后调 `rows` 会重新执行一次 SELECT（此前 `elems` 顺手把行缓存
下来了）。这是正确的方向 —— 惰性入口不该有「顺手物化」这种副作用。

顺带加了个诊断计数器 `$Duckula::Frame::MATERIALIZATIONS`（`!materialize` 的
调用数）。这类坑从外面看不出来：结果对、异常无、只是内存和耗时炸了；有了它
测试可以直接断言「`elems` 不物化」，排查时也能定位是哪一步偷偷搬了整张表。

实测（100 万行 × 4 列）：旧路径 `rows.elems` 12.29 s / 物化计数 +1，
新路径 `elems` 0.055 s / 物化计数 +0。

顺带掀出一笔旧账：`Write::count-rows`（`to-parquet` / `to-csv` / `to-table`
的返回值）用的是裸 `count(*)` + `.value`。rakupp 上 nullable BIGINT 的 bitmap
解码本来就不可靠（§8.29），只是查询序列恰好没踩中 —— `elems` 少了一次物化查询、
会话里的语句序列一变，`t/15` 的「第二次写 parquet 还是 4 行」当场变成 0。
改成与 `elems` / `info` 同一套 `CAST(count(*) AS VARCHAR)` + `.value.Int` 后
两端稳定。教训：**内部计数一律走 VARCHAR 中转**，别赌 nullable BIGINT 的位图。

回归：`t/41-elems-count.rakutest`（30 项）覆盖 values / range(20 万) /
filter / group-by / join / 空表 / 全 NULL 列 / 物化后再问，逐个断言物化计数不增。

### 8.39 `empty` 要的是「存在性」，不是那个数字（v0.35.4）

`shape` / `size` / `empty` 本来是 `elems` 的薄包装，§8.38 之后一起变便宜：

| 入口 | 实际计算 | 数据搬运 |
|---|---|---|
| `shape` | `(elems, names.elems)` | 无（`names` 走 `LIMIT 0` 或 schema 缓存） |
| `size` | `elems × 列数` | 无 |
| `empty` | v0.35.3：`elems == 0` | 无，但要数完整个关系 |
| `empty` | v0.35.4：`SELECT 1 … LIMIT 1` | 无，只探一行 |

`count(*)` 在 Parquet 上是元数据（只看 footer），在 CSV 上却要扫完 —— 而
`empty` 只需要知道「有没有第一行」。所以把它从 `elems` 里拆出来：

```raku
method empty(--> Bool) {
    return True if self.names.elems == 0;        # 没有列也是空（pandas 语义）
    return @!rows.elems == 0 if $!materialized;  # 已物化就看内存
    my Str $q = 'SELECT 1 AS "__duckula_one"'
              ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_probe LIMIT 1';
    $!session.conn.query($q).arrays.elems == 0;
}
```

Parquet 只读一个 row group、CSV 只扫第一个 chunk；亿级关系上这是「探一行」
和「数完」的区别。`info` 不受影响 —— 它要每列 non-null 数，必须真扫一遍，本来
就是 count 查询、从不物化。

### 8.40 `gist` 预览不该搬整张表（v0.35.5）

`gist` 是 `say $df` 的入口，此前同样是 `self!materialize` + 全量排版 —— 与 §8.38
同源，但后果更外露：86 万行 × 36 列的表，REPL 里随手敲一个变量名就把十几 GB
解码进 Raku 再刷屏。

改法：`LIMIT` 推到 SQL，只解码要显示的那几行。

```raku
method gist(Int $rows? --> Str) {
    my Int $head   = $rows // 5;
    my Int $exempt = $rows.defined ?? $head !! 60;   # pandas 的 display.max_rows
    my Int $limit  = ($head max $exempt) + 1;        # 多取一行判断「还有没有」
    ...
}
```

规则对齐 pandas 的 `_repr_`：

| 行数 | 显示 |
|---|---|
| ≤ 60（`display.max_rows`） | 全显示 |
| > 60 | 前 5 行 + `… N more rows`，末尾 `[N rows x M columns]` |
| `gist(20)` | 精确 20 行（显式行数不做小表豁免） |

`N` 只在真被截断时才多跑一次 `count(*)`；小表直接用取到的行数，不必多查。

**为什么不做 pandas 的「前 5 + 后 5」**：SQL 关系没有行序，取末尾 5 行得靠
`row_number() OVER ()` 或 `OFFSET count(*)-n`，都是二次全扫（`tail` 已经为
这个付过一次代价）。预览不值得。

实测（100 万行 × 4 列）：旧 `gist` 10.49 s / 物化 +1；新 0.025 s / 物化 +0。

回归：`t/42-gist-truncate.rakutest`（33 项）——小表全显、60/61 行阈值两侧、
`gist(0)` / `gist(2)` / `gist(3)`、负数报错、NULL 原样显示、物化后走内存、
filter 派生 Frame。

至此 `Frame` 里会真正把行搬进 Raku 的入口只剩「本来就要数据」的
`rows` / `to-list` / `arrow`。

### 8.41 read-arrow 的解码该由 DuckDB 做（v0.36.0）

§8.18 的缓存解决的是「同一文件别解两遍」，但没解决「一遍都不该由 Raku 解」。
`read-arrow` 的产物本来就要灌进 DuckDB，而 DuckDB 自己就会读 Arrow IPC ——
我们等于先把字节解成 Raku 值、再让 DuckDB 反向装回去。5 万行 × 3 列实测：
纯 Raku 解码 2.75 s，DuckDB 一条 CTAS **8 ms**，差 340 倍。

改法（`Duckula::ArrowRead::read-arrow`）：

```raku
if $native && !raku-engine-forced() && native-available($session) {
    $session.conn.execute(
        'CREATE OR REPLACE TEMP TABLE ' ~ quote-ident($table)
        ~ ' AS SELECT * FROM read_arrow(?)', $path);
    return Duckula::Frame.new(:$session, relation-sql => 'SELECT * FROM ' ~ quote-ident($table));
}
# 落不到这里：纯 Raku 解码 + Appender（§8.18）
```

三个要点：

1. **`arrow-available` 就是开关**。它顺手 `LOAD nanoarrow`（不联网），返回
   False 说明扩展没有 —— 这时走 §8.18 的兜底，离线机器照常工作。
2. **失败也落回兜底，不直接抛**。已知一种：零 record batch 的合法空文件，
   DuckDB 报 `Expected continuation token (0xFFFFFFFF) but got 16`，而 pyarrow
   认为文件没问题。这类输入按空表读出来才对。
3. **缓存统计只反映兜底路径**。native 路没有 Raku 解码可缓存，`arrow-cache-stats`
   不动；`DUCKULA_ARROW_RAKU=1` / `:native(False)` 可以强制走兜底来观测它。

顺带的两个变化：嵌套列从「文本再 cast」变成 DuckDB 直接落 `STRUCT` / `MAP` /
`T[]`；`FixedSizeList` 从「明确报错」变成能读（落成 `ARRAY`，`INTEGER[2]`）。

回归：`t/17-arrow-read.rakutest` 42 项（两条路都跑）、`t/20-arrow-cache.rakutest`
30 项（强制兜底，专测缓存）；全套 43 文件 / 1616 项（prove6）。

### 8.42 一个进程里只能有一份 zlib（v0.36.1）

`zef install .` 在测试阶段挂在 `t/28-io.rakutest` 第 81 行：

```
xlsx: cannot inflate a ZIP entry (zlib rc=-3)
```

同一份 `t/fixtures/simple.xlsx`（1918 字节，`zipfile.testzip()` 返回 None），
同一段解压代码，`use Duckula::ExcelRead` 单独跑没问题，`use Duckula` 就必挂
—— 100% 复现，不是偶发。

定位过程按「拿到手的字节对不对」逐层排除：

| 怀疑点 | 实测 |
|---|---|
| 夹具被 CRLF / 传输破坏 | md5 与 Windows 一致，EOCD 位置正确，`slurp(:bin)` 与 `open(:bin)` 逐字节相同 |
| EOCD / 中央目录解析错位 | 6 个条目 csize/usize 全对，第一个条目 `ad 52 …` 是合法 deflate |
| `Buf[uint8]` vs `Buf` | 两种类型的 `subbuf` 都 inflate 成功 |
| 裸指针被 GC 回收 | 输入输出都在作用域内 |

真正的分界点是**加载了哪个模块**：

```
use Compress::Zlib::Raw          → rc=1  成功
use DB::DuckDB / Alien::Libduckdb → rc=1  成功
use Duckula                      → rc=-3 失败
```

二分到 `Duckula::ExcelWrite`。它在原生 `crc32` 上做了这件事：

```raku
sub zlib-crc32(...) is native($ZLIB) is symbol<crc32> { * }
# Linux 分支曾经是：$ZLIB = 'libz.so.1'
```

`Compress::Zlib::Raw` 2.0 把 zlib **打包进了自己的 resources**，
`inflateInit2_` / `inflate` 全部 `is native(&find-lib)` 指向那份。于是进程里
同时有了两个 zlib 实例：

```
Compress::Zlib::Raw::zlibVersion() → 1.4     (bundled)
系统 /usr/lib/x86_64-linux-gnu/libz.so.1 → 1.3.1
```

`z_stream` 的 state 由其中一份创建、被另一份解释，`inflate` 一个字节都写不出来
（`out=0`）就直接 `Z_DATA_ERROR`。**crc32 本身是无状态纯函数，用哪份都算得对；
问题只出在两份共存。**

修法：**不要自己声明 native，直接用 `Compress::Zlib::Raw` 导出的 `crc32`**。
它和 `inflate` 共享同一个 `find-lib`，天然同源，也不用关心装的是哪个版本、
资源目录叫什么名字：

```raku
use Compress::Zlib::Raw ();   # 空括号＝只加载模块，不把 deflate/inflate 导进来
Compress::Zlib::Raw::crc32(0, nativecast(CArray[int8], $buf), $buf.elems)
```

早先试过「自己拼路径去找 bundled 那份库」：按 `$*KERNEL.name` /
`$*KERNEL.hardware` 拼 `lib/<platform>-<arch>/libz.so.1`，再在 `zef store` 与
`rakubrew/versions/*/share/perl6/site/resources` 两处扫，还得绕开
`IO.dir(:recurse)`（实测不真递归：`~/.zef/store` 只回 113 项）。其实全是多余的
—— 版本号锁不住路径（`<dist>/<sha1>` 那段是哈希），而 1.x 用系统 zlib、
2.0 用 bundled，直接调模块自己的 `crc32` 两种情况都天然正确。

为什么以前没炸：旧版 `Compress::Zlib::Raw` 用系统 zlib，两边**本来就是同一份**；
升级到打包版之后才变成两份。这也解释了为什么 Windows 一直正常 —— 它原本就是
在 `Compress-Zlib-Raw` 目录里找 `zlib1.dll`，两边同源。

回归：`t/43-excel-zlib.rakutest`（8 项）—— 第一行就 `use Duckula`（把
ExcelWrite 带进来），再走纯 Raku 解压，最后做写→读往返（ZIP 的 CRC32 不对
也一样会失败，一条测试同时盯住两件事）。

### 8.43 取一列不等于算整张表（v0.36.2）

`Frame.column($name)` 曾经的实现是「跑一遍 `relation-sql`，再按索引挑一列」：

```raku
my $res = $!session.conn.query($!relation-sql);   # ← SELECT *
my $idx = $res.names.first($name, :k);
Duckula::Series.new(view => $res.column-views[$idx], ...);
```

`ColumnView` 本身是零拷贝（值不 box），但 `SELECT *` 意味着 DuckDB 要为**所有列**
物化结果集 —— 36 列的表取一列，白算 35 列。20 万行 × 36 列实测：

| 做法 | 耗时 | 峰值内存 |
|---|---|---|
| `SELECT *` 后按索引取列（旧） | 0.485 s | 592 MB |
| `SELECT "c0" FROM (rel)`（新） | 0.317 s | 486 MB |
| 直接 `SELECT c0` 的裸查询（下限） | 0.284 s | 454 MB |

改法就是收窄那条 SELECT：

```raku
my Str $sql = 'SELECT ' ~ quote-ident($name)
            ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_col';
```

列存 + 投影下推之后，DuckDB 只读这一列的 segment：其它列既不解压也不参与计算。
表越宽收益越大，而宽表正是数仓场景的常态。

两个实现细节值得记下来：

1. **错误信息要自己补**：DuckDB 的 binder 只说
   `Binder Error: Referenced column "x" not found`，不告诉用户有哪些列。
   所以在 CATCH 里补查一次 schema（`ensure-names`）再抛自己的 `X::Frame`；
   正常路径不进 CATCH，不多花一次查询。
2. **CATCH 会吃掉返回值**：Raku 里 `CATCH` 块本身的值是 `Nil`，把它放在方法
   末尾会让整个方法返回 `Nil` —— 症状是 `$df.column('a').add(...)` 静默变成
   `Nil` 而不是报错。必须显式 `return` 那个 Series；CATCH 是块级绑定，
   写在方法哪儿都生效，不需要挪到开头。

一个已知差异（不是本次引入）：DECIMAL 列走 ColumnView 时是十进制**字符串**
（DB::DuckDB 的解码行为），而 `rows` 路径会把字符串还原成 `Rat`
（`!decode-column`）。`t/44` 最后一项锁住现状，等 Series 统一类型还原时再改。

回归：`t/44-column-projection.rakutest`（15 项）—— 值与 `rows` 同列一致、
取列不触发物化、`quote-ident` 挡住注入列名（空格 / 双引号 / 括号）、
36 列宽表取中间列、filter 之后取列。

---

### 8.44 128 位负数补码扩展 + Series 类型还原（v0.36.3）

#### 问题来源：DB::DuckDB 的 ColumnView.int64 拼 128 位时高字没做符号扩展

DECIMAL / HUGEINT 在 DuckDB 内部由两个 64 位字拼成，低字权重两者相同（2⁰–2⁶³），
**高字不同**：UHUGEINT 是无符号 2⁶⁴–2¹²⁷，HUGEINT / DECIMAL 是**有符号**
（高字 bit 63 是符号位，负数要先做补码扩展才能正确还原）。

旧实现把高字直接当 `uint64` 读，于是负数全变成天文数字：

```raku
(-0.0001)::DECIMAL(20,4)  →  34028236692093846346337460743176821.1455   （应为 -0.0001）
(-1)::HUGEINT             →  340282366920938463463374607431768211455    （应为 -1）
```

只有 ColumnView 物化路径踩这个坑 —— DuckDB 自己的文本转换（`Result.row` /
`Result.hashes`）一直是对的。而 Duckula 的 `Frame.rows` 正是走 ColumnView
物化（`!rows-from-views`），所以**只有 Duckula 会把负数搞错**。

#### 修法在上游，Duckula 侧只需提依赖

DB::DuckDB 1.3.1 的 commit `a5939ab`（2026-11-24）做了两件事：

1. 高字先 `if ($high >= 2**63) { $high -= 2**64 }` 做补码扩展；
2. `UHUGEINT` 保留无符号读法（不走补码）。

Duckula 自身不需要改一行代码 —— 但 `META6.json` 的依赖版本必须升到
`DB::DuckDB:ver<1.3.1+>`，否则装了 1.3.0 或更早版本的用户仍会静默拿到
天文数字，而且测试也测不出来（因为我们只对比 DuckDB 文本转换对不对，
文本转换本来就是对的）。

#### 顺带解决：Series.to-list 的 DECIMAL / HUGEINT 类型还原

ARCHITECTURE §8.43 末尾写着"DECIMAL 列走 ColumnView 时是十进制字符串，等
Series 统一类型还原时再改" —— 这个差异**在 DB::DuckDB 1.3.1 里一起被修了**。

DB::DuckDB 的 `ColumnView.to-list` 现在对 DECIMAL / HUGEINT 直接返回 Rat / Int，
不再返回十进制字符串。所以 Duckula 的 Series.to-list 也自动跟着正确了。
`Frame.rakumod` 里的 `!decode-column` 方法现在有两个调用者（Frame 和 Series），
但它其实对 Series 路径已经变成了"多余的安全网"（值已经是 Rat/Int，
`$x ~~ Str` 分支不会命中）。保留无妨 —— 万一以后有别的驱动把 DECIMAL
编码回字符串，这层兜底还能救。

#### 测试锁定

`t/45-decimal-128.rakutest`（10 项）覆盖：

| # | 场景 | 验证 |
|---|---|---|
| 1-2 | Frame.rows 基本 | DECIMAL(20,4) / HUGEINT / UHUGEINT / DECIMAL(38,2) 一行 |
| 3-5 | 文本真值（CAST AS VARCHAR） | DuckDB 权威值，绕过任何编码歧义 |
| 6-7 | Series.to-list 两条路径 | DECIMAL→Rat / HUGEINT→Int，**与 rows 同值** |
| 8-10 | 大负数 + 大正数 + NULL | -999999999999999999999999999 / +999999999999999999999999999 / NULL 混合 |

#### 经验教训

1. **DuckDB 本身的 SQL 文本转换一直正确** —— 只有 ColumnView 这条裸内存路径
   才会踩 128 位拼接的坑。Duckula 直接调 ColumnView，所以**上游改 ColumnView
   时 Duckula 必须跟进版本**，不能指望"我只是透传"。
2. **Series 的类型还原原来在 DB::DuckDB 里** —— 之前以为是 Duckula 的事
   （`!decode-column`），实际上 ColumnView 已经在把类型还原成正确的 Raku 对象。
   `!decode-column` 现在是冗余但安全的兜底，等确认 DB::DuckDB 这个行为稳定了
   再考虑要不要去掉。
3. **依赖版本号不是摆设** —— 不加 `1.3.1+`，zef 会装到旧版本，旧版本的
   ColumnView 会给天文数字，而这个 bug 在文本转换路径上测不出来（所以老测试
   全绿）。

> **订正（v0.48.2）**：本节"Series.to-list 的类型还原已在上游修复"这一段
> 只对当时装着的 DB::DuckDB 1.3.1 成立。本机在 DB::DuckDB 1.4.1 上复验，
> HUGEINT / DECIMAL 的 `ColumnView.at` / `to-list` **又回到十进制字符串**，
> 因此 `!decode-column`（以及 0.39.0 起的 `Duckula::Decode`）是必需的，
> 不是"冗余安全网"。详见 §8.55。

---

### 8.45 嵌套类型：要真值，不要 DuckDB 的文本形式（v0.38.0）

`ColumnView` 的默认 `to-list` / `at` 对嵌套类型给的是 DuckDB 的 **VARCHAR 渲染**：

```raku
LIST<INT>     →  "[1, 2, 3]"        （Str）
STRUCT<a INT> →  "{'a': 1}"         （Str）
MAP<VARCHAR, INT> → "{k=1}"         （Str）
```

对 Duckula 来说这是类型系统在边界上的失真：`explode` 拿到字符串、`rows` 返回
字符串、任何"把列当真值用"的下游代码都得自己解析 DuckDB 的文本格式 —— 而那个
格式是**人看的**，不是接口（转义规则、嵌套引号都没有承诺）。

DB::DuckDB 1.4.0 给 `ColumnView.to-list(:typed)` 加了真值解码：LIST / ARRAY →
`List`，STRUCT / MAP → `Hash`。但默认的 `to-list` 必须保持文本（不破坏既有
调用方），所以 Duckula 要自己按类型分流：

```raku
my Str $t = ($v.type // '').Str.uc;
if $t.starts-with('LIST') || $t.starts-with('ARRAY')
   || $t.starts-with('STRUCT') || $t.starts-with('MAP')
   || $t.starts-with('UNION') || $t.starts-with('ENUM') {
    return $v.to-list(:typed).List;
}
```

三个连带改动：

1. **`RowsView` 的嵌套列不能逐格解码** —— `at($i)` 只会给文本（或者更糟，
   半个 JSON）。所以嵌套列标成 kind=3，在 `!materialize-typed` 里**整列**调
   `to-list(:typed)` 缓存到 `@!typed-cols`；单行 `row-at` 遇到 kind=3 时按需
   触发一次全列解码。
2. **`Frame.columns-typed`** —— 每列一个完整数组，值已经是真值。这是给
   Rakuish 的 `table-from-frame` 用的列式接口，省掉"先 `rows` 再转置"的中间
   步骤（那一步对嵌套列等于把真值再编码成文本再解析回来）。
3. **`!ensure-views`** 抽成统一入口 —— `rows` / `!materialize` 都要拿
   column-views，缓存只能有一处。

回归：`t/19-reshape` 的 explode 断言从文本改成 `List` 真值；`t/20-arrow-cache`
的嵌套 LIST 断言同步。教训：**库边界上的类型必须是真的 Raku 类型**，文本渲染
只能出现在 `gist` / `to-csv` 这种"人要看"的出口。

---

### 8.46 一份解码器：`Duckula::Decode`（v0.39.0）

到 0.38.0 为止，类型还原逻辑有三份，而且互相不一致：

| 位置 | 行为 |
|---|---|
| `Frame.!decode-column` | DECIMAL→Rat、HUGEINT→Int、嵌套→真值 |
| `RowsView.!decode-val` | 同上，但按列预扫描 kind，逐元素转换 |
| `Series.to-list` | **直接透传** `ColumnView.to-list` —— DECIMAL 出来是字符串 |

于是同一个 `$f.column('d').to-list` 和 `$f.rows` 对同一列给出不同类型。这类
"三份实现慢慢漂移"的病只有一个治法：抽公共模块，三处都调它。

```raku
sub type-decode-kind(Str $t --> Int) is export  # 0=原样 1=Int 2=Rat 3=嵌套
sub val-decode($raw, Int $kind) is export       # 单值还原
sub column-decode($view --> List) is export     # 整列批量
```

两个实现细节值得记：

- **`column-decode` 不要多调一次 `.List`**：DB::DuckDB 的 `ColumnView.to-list`
  已经返回 `List`，再 `.List` 会得到 `Seq.List`，`.raku` 输出带 `$`，和原始
  `Series.to-list` 的返回形状不一致（测试会以"看起来一样但 raku 不同"的方式挂）。
- **`val-decode` 只对 `Str` 下手**：BIGINT 的 `at()` 本来就返回 `Int`，对
  原生值做 `.Int` 是白开销；用正则确认是合法十进制再转，避免把 `"abc"` 变成 0。

回归：`t/21-series-api`（`round(1)` / `abs` 从字符串改 Rat）、`t/25-accessors`
（`str.split` 的 LIST 列）、`t/30-timeseries`（`rolling-sum` / `expanding-sum`
从字符串改 Int）、`t/44-column-projection`（DECIMAL 的 `Series.to-list` 改 Rat）。

教训：**修类型 bug 时顺手删掉重复路径**，否则修好的只是其中一条。

> 订正：§8.44 末尾说"DB::DuckDB 1.3.1 起 `ColumnView.to-list` 直接返回
> Rat/Int，`!decode-column` 已变成冗余安全网"—— 这个结论在本机（DB::DuckDB
> 1.4.1）**不成立**，实测仍是字符串，见 §8.55。

---

### 8.47 入口只该执行一次（v0.40.0）

`Session.sql()` 的语义是"执行一条 SQL 并包成 Frame"：它 `query` 一次
`relation-sql`，把 `Result` 存进 `Frame.$!result`，后续操作都该复用它。
但 0.37.0 给 `rows()` 做惰性化时，作者在方法里硬写了一段新的 query：

```raku
if @!views.elems == 0 {
    my $res = $!session.conn.query($!relation-sql);   # ← 第二次执行
    $!result = $res;
    @!names = $res.names.List;
    @!views = $res.column-views.List;
}
```

`!ensure-views` 早就在做同一件事。后果是 `.sql('SELECT * FROM t').rows`
把整条查询跑两遍 —— 对 1 GB CSV（`read_csv` 的扫描）或亿级 Parquet，这是
几十秒级的白跑，而且**不报错、不体现在任何计数里**。

修法是把"拿 views"收敛到唯一入口，按依赖顺序拆成三层：

```raku
method !ensure-result() { ... }   # 最底层：$!result 没有才 query
method !ensure-names()  { ... }   # 元数据（names），不消耗 Result
method !ensure-views()  { ... }   # Result 的第一个 reader，消耗一次后缓存
```

`rows()` 改成先 `!ensure-names` 再 `!ensure-views`；`column()` 不再总是发
单列查询，而是**优先从已缓存的整表 views 按列名索引取**：

```raku
self!ensure-names;
my Int $idx = @!names.first(* eq $name, :k);
if $idx.defined && !$!materialized {
    self!ensure-views;
    return Duckula::Series.new(view => @!views[$idx], ...);
}
```

只有物化过（`$!result` 已经 `Nil`）或 views 不可用时才退回
`SELECT "name" FROM (rel)`。

效果：`.sql(...).rows`、`.column('x')`、`.column('x').rows` 三条常见路径
都只执行一次 `relation-sql`。

教训：**缓存层要有唯一入口**。惰性化/性能改造最容易犯的错就是"在需要的地方
再查一次"，而不是"把已有的结果接过来"。改完要能回答"这条 SQL 执行了几次"。

---

### 8.48 LIMIT / OFFSET 也是计划屏障（v0.41.0）

`LazyFrame` 的 `Query` 把子句存成扁平结构（`from / where / group / select /
order / limit / offset`），渲染时按 SQL 的固定顺序拼。这个设计靠 `locked()`
判断"这一层还能不能再塞 WHERE"：

```raku
method locked(--> Bool) {
    @($!select).elems > 0 || @($!group).elems > 0
}
```

问题：SQL 的执行顺序是 `FROM → WHERE → GROUP BY → ORDER BY → LIMIT`，
**LIMIT 之后的 WHERE 会被拼到 LIMIT 同一层，语义就变成"先筛全表再取 N 行"**。
表现：

```raku
$d.lazy.read-csv($p).head(5).filter('v > 0')
```

| 路径 | 生成的 SQL | 结果 |
|---|---|---|
| eager `head(5).filter` | `SELECT * FROM (… LIMIT 5) WHERE v > 0` | 前 5 行里的 3 行 ✅ |
| lazy（修前） | `SELECT * FROM (…) WHERE v > 0 LIMIT 5` | 全表筛完取 5 行 ❌ |

修法只有一处：把 `limit` / `offset` 加进 `locked()`。所有 `plan-query`
子函数都只看 `locked`，自动受益；`Aggregate` 里原来手写的
`$q.limit.defined || $q.offset.defined` 判断随之删掉（它已经是 `locked`
的一部分，留着反而是两套真相）。

教训：**扁平化计划器的屏障集合必须完备**。"排序 / 截断之后不能塞 WHERE"
这件事不是某个节点的局部知识，而是 SQL 语义的全局约束 —— 让每个节点各自
判断，早晚漏一个（这里漏的正是 Filter / Project）。

---

### 8.49 跨关系的 Series 条件：行号只在同一关系里有意义（v0.42.0）

`where($cond)` / `mask($cond)` 接受一个布尔 `Series` 时，实现是：

```sql
SELECT self.* FROM (self) AS s
JOIN (SELECT row_number() OVER () AS rn, cond FROM (cf)) AS c ON s.rn = c.rn
```

`row_number() OVER ()` 没有 `ORDER BY` —— 它的值只对**同一个关系、同一次扫描**
有意义。而 `$cf` 往往由 `self` 派生（`$df{'v'}.gt(15)`）。只要派生过程保持
行数不变（`with-column`），两边的扫描序一致，JOIN 就能对上。

但 `filter` / `group-by` / `head` / `tail` 会改变行数：

| self 行号 | self 的值 | cf 行号（filter 后） | cf 的值 | JOIN 结果 |
|---|---|---|---|---|
| 1 | 10 | 1 | 原第 1 行 | 正确 |
| 2 | 20 | 2 | 原第 3 行 | **静默错位** |
| 3 | 30 | — | — | 无 |

修法是在 Series 分支加一条前置检查：

```raku
die Duckula::X::Frame.new(
    reason => 'condition Series must have the same row count as this Frame …'
) unless $cf.elems == self.elems;
```

行数相同不等于扫描序相同（理论上 `ORDER BY` 后的关系也能同数不同序），但对
`with-column` 这类纯列添加的派生，两者都成立。真正需要跨关系筛选时，正确做法
是把条件写成 `Expr` 或 SQL 字符串，让两边合并进同一条 SQL —— 而不是靠
`row_number` 猜。

教训：**位置对齐是有前提的，前提要写成运行时检查**。这类 bug 不崩、不报错，
只是结果悄悄错位，比崩溃危险得多。

---

### 8.50 聚合下推：做过，又撤了（v0.43.0 → v0.45.0）

> 现状（v0.53.0）：这条取舍**已被推翻**，五个聚合又下推回 SQL —— 撤它的
> 前提"ColumnView 聚合类型正确"是错的，见 §8.62。本节保留作历史记录。

0.43.0 把 `Series.sum / min / max / mean / count` 改成走 SQL：

```raku
method sum(--> Mu) { self!scalar('SUM(' ~ col($!name).render ~ ')') }
# !scalar → SELECT agg(col) FROM (relation)  ← 一行一列
```

动机很直接：`ColumnView.sum` 要求**先把整列解码进 Raku 内存**再逐值遍历，
而 DuckDB 是矢量化 + 并行的。20 万行 × 36 列实测：取整列 0.317 s / 486 MB，
DuckDB 内部算 0.05 s / 2 MB。

0.45.0 又撤回了这五个方法，提交说明给的理由是"**类型正确 + 不触发物化**比那点
延迟更重要"。具体地：

- `ColumnView.sum` / `mean` / `count` 返回的是驱动已经还原好的 Raku 类型
  （整数列 `Int`、浮点列 `Num`、DECIMAL 列 `Rat`），而且 `count` 的 NULL
  语义直接由驱动保证；
- `!scalar` 走的是 `Frame.rows` → `RowsView` 那条路，**会重新发一条查询**
  并经过 Raku 侧解码，类型要再还原一次；DECIMAL 的 `SUM`、空结果集的
  `sum`（`Any` vs 0）、全 NULL 的 `count` 这些边角都得逐个对齐；
- `Series.elems` 本来就是 `ColumnView.elems`（元数据，零成本），不能为了
  统一风格把它也拖进 SQL。

保留现状：`sum / min / max / mean / count` 走 `ColumnView`；`median / std /
skew / kurt / quantile / nunique / product / mode / any / all` 走 `!scalar`
—— 后者 ColumnView 压根没有对应方法，走 SQL 是唯一选择。

这是一次**明确的取舍，不是回退 bug**。判断规则：下推的前提是"不搬数据 +
返回类型语义完全一致"；只要有一条不满足，宁可留在类型更可信的原生路径上。
教训：**性能对比不能只掐表，还要比对返回值的类型、空值、精度**。

---

### 8.51 每列一次，而不是每格一次（v0.44.0）

`RowsView.Array` / `.List` 需要全量解码。此前的实现是逐格 `at()`：

```raku
gather for ^$!n -> $i { take self!decode-val($v.at($i), $kind) }
```

每格一次 NativeCall 边界跨越 + 边界检查 + 指针计算。20 万行 × 36 列 =
**720 万次** `at()`，REPL 里一按就是 10 秒级。5 万行 × 5 列 `rows.Array`
实测 3.2 s。

但标量列根本不需要逐格取 —— `ColumnView.to-list` 一次就给整列：

```raku
my $raw = column-decode($v);              # 整列一次
$raw.map({ val-decode($_, $kind) }).List; # Raku 侧 map 还原类型
```

`column-decode` 内部已按 kind 分流（0 原样、1/2 逐值还原、3 嵌套 `:typed`），
所以这里可以统一调用，不用再在 `RowsView` 里重复类型判断。

惰性路径不受影响：`rows[12345]` 仍然只解那一行（1000 次 0.13 s）。全量
`Array` 期间列缓存与行数组同时存在，峰值内存高于逐格路径 —— 这是"一次性
物化"本来就该付的代价，且只发生在用户显式要整个 `Array` 时。

教训：**FFI 的代价在"次数"，不在"字节数"**。能整列拿就别逐格拿；
`ColumnView` 提供的批量接口就是为这个存在的。

---

### 8.52 安全网关要每个入口都过一遍；临时视图要知道谁还在用（v0.46.0）

一次评审收出两类问题，都是"主路径做了、旁路径漏了"。

#### 安全网关的对称性

| 入口 | 修前 | 修后 |
|---|---|---|
| `read-excel` | 有沙箱检查 | — |
| `read-arrow` / `describe-arrow` | **没有** | 补 `$!sandboxed` 检查 |
| `create-table(Str)` / `to-sql(Str)` | **原样拼 SQL** | 过 `check-sql(:params(0), :strict(False))` |
| `create-table(Frame/LazyFrame)` | 自家渲染 | 仍然信任 |

Str 源是外部 SQL 字符串的注入口（比如用户上传的 `.sql` 文件）；Frame /
LazyFrame 源来自 Duckula 自己的渲染，再过网关只是浪费。`:strict(False)` 因为
`create-table` 语义就是写，但**单语句 + 参数绑定校验仍然有效**。

#### 临时视图的生命周期

`LazyFrame.sql` 会把 `self` 替换成 `__duckula_view_N` 临时视图，Frame 的
`relation-sql` 里就留着这个引用。`Session.drop-views` 原来无条件 DROP 所有
自己建过的视图 —— 如果还有活 Frame 引用着，DROP 之后它再 `rows()` /
`column()` 就报 `Table does not exist`。

修法是让 Frame 自己申报引用并在 Session 登记：

```raku
# Frame.BUILD
@!view-refs = $!relation-sql.match(/"__duckula_view_" \d+/, :global)
                            .map({ .Str }).unique.List;
$!session.register-frame(self);
# Frame.DESTROY
$!session.unregister-frame(self);
# Session.drop-views
my Set $protected = $force ?? Set.new() !! @!frames.map({ |.view-refs }).Set;
next if $v ∈ $protected;
```

默认安全（跳过被引用的），`:force` 才是"我确定全清"。`t/04-sql-entry` 里
"清空全部临时视图"那条断言相应改成 `drop-views(:force)`。

教训：**安全与生命周期都没有"主路径"**。每加一个能碰文件 / 拼 SQL 的入口，
就要问一句"这条路径过网关了吗"；每加一个能 DROP 的资源，就要问"谁还在用它"。

---

### 8.53 Arrow IPC 交给 C++ 出（v0.47.0）

Raku 侧 `Duckula::ArrowIPC` 是自写 FlatBuffers 编码器（0.11.0 起），正确但慢：
5 万行 × 3 列 0.075 s，全在 Raku 循环里。DB::DuckDB 的 `to-arrow-ipc($view)`
是 C++ 侧直接产出 IPC 字节，同样数据 0.009 s —— **8×**，且类型由 DuckDB 自己
保证（不会因为 Raku 侧类型映射漏掉某个类型而写出坏文件）。

所以 `write-ipc` / `ipc-buf` 改成"能力探测 + 原生优先"：

```raku
if $format eq 'stream' && $!session.conn.arrow-available {
    my $viewname = "__duckula_ipc_$vn";
    $!session.conn.execute("CREATE TEMP VIEW $viewname AS ($!relation-sql)");
    try { $buf = $!session.conn.to-arrow-ipc($viewname) }
    $!session.conn.execute("DROP VIEW IF EXISTS $viewname");
    return $buf if $buf.defined;
}
# 兜底：Raku 编码路径
```

三个注意点：

1. **`arrow-available` 是能力探测，不是版本探测** —— libduckdb 可以不带
   `arrow` 扩展编出来。本机 0.49 时是 `False`，后来探测时 DuckDB 自动
   `INSTALL`+`LOAD` 才变 `True`；兜底路径必须留着、且必须继续测。
2. **VIEW 名要消毒**：DuckDB 标识符只允许 `[A-Za-z0-9_]`，用 Session 的
   `WHICH` 取字母数字再截断，避免会话对象内部表示带特殊字符。
3. **`format` 参数在原生路径只支持 stream**（v0.59.1 起）：`to-arrow-ipc`
   返回的是 stream 形式的字节，file 形式必须走 Raku 编码器
   （`write-ipc()` 默认仍写 file）。

**订正（v0.59.1）**：0.47.0 到 0.59.0 这段，原生路径其实**从未生效过**。
`to-arrow-ipc` 返回的是 `Blob`，`write-ipc` 里写的是 `$buf.io.spurt($tmp)`
（`Blob` 没有 `.io`，必抛），`ipc-buf` 里写的是 `my Buf $result`（`Blob` 赋给
`Buf` 类型检查必失败），两处都被 `catch { }` 吞掉，于是**一直静默回退**到
Raku 编码器 —— 功能正确、性能没拿到，而且 0.47.0 的"已验证"是假的。
0.59.1 的修法：两处都加 `$format eq 'stream'` 条件，`write-ipc` 用
`$tmp.IO.spurt($buf)`，`ipc-buf` 内部存 `my Blob $result` 再
`return $result.Buf`（`Buf ~~ Blob`，`Buf` 的方法调用仍可用）。
20 万行 × 2 列实测：stream 1,625,384 字节、0.014 s；file（Raku）1,646,522
字节、0.248 s。

教训：**可选的原生加速要放在能力开关后面，并且保留一条默认被测试的退路**。
快路径不能变成唯一路径；更要命的是 `catch { }` 会把这个"没生效"藏上十几个
版本 —— 加速路径至少要有一个断言"它真的走过了"。

---

### 8.54 一次 Appender 灌完（v0.48.0 / v0.48.1）

`read-arrow` 把 IPC 解码成列数组之后，要灌进 DuckDB 临时表。原来按 4096 行
一批调 `Session.insert`：

```raku
for 0, $chunk ...^ $rows -> $start {
    $session.insert($table, @slice);
}
```

但 `@cols` 本来就已经全部常驻内存（来自解码缓存），分 chunk 没有任何流式收益，
只多出：每批一个事务、每批开关一次 Appender handle、每批一次 Raku → C++ 的
行数组转换。改成一次灌完：

```raku
my $ap = $session.conn.appender($table);
LEAVE try { $ap.free };      # free 时 flush + commit，整批原子
$ap.append-rows(@all-rows);
```

0.48.0 先写成 `DB::DuckDB::Appender.open($session.conn, $table)`，并
`use DB::DuckDB::Appender` —— 在 `Session.conn` 的返回类型收窄成
`DB::DuckDB` 之后，这样拿到的 native handle 类型不对，0.48.1 改回
`conn.appender($table)`（由驱动自己开 handle），并去掉直接 `use`。

教训：**收窄返回类型时要复查每一处原生句柄的获取方式**。构造器
（`Appender.open`）和驱动方法（`conn.appender`）不是可以互换的两个入口，
它们的参数校验和 handle 类型由驱动实现决定。

---

### 8.55 文档欠账，以及 §8.44 的一条错结论（v0.48.2）

0.38.0 到 0.48.1 共 11 个版本，每次都同步了 `META6.json` 与
`Duckula.rakumod` 的版本号，**但 README「状态」段和 ARCHITECTURE §8.x
一次都没写**。后果是接手的人（或下一轮会话）能看到的最近记录停在
0.37.0 / §8.46 之前，中间 11 个决策只能去翻 commit message —— 而
message 里的实测数字、被否决的方案、踩过的坑，本来就是这些文档存在的理由。

补齐的办法是逐版本 `git show` 读 diff，还原"当时为什么这么改"，实测数字
沿用 commit 里记录的，不重新编造。这次补的是 §8.45–§8.54。

补齐过程中发现 §8.44 末尾有一条**错误结论**：

> DB::DuckDB 1.3.1 的 `ColumnView.to-list` 现在对 DECIMAL / HUGEINT 直接返回
> Rat / Int，`!decode-column` 已变成"多余的安全网"。

本机实测（DB::DuckDB 1.4.1，Duckula 0.48.1）：

```
col0 type=HUGEINT  at0="-1"       to-list0="-1"
col1 type=DECIMAL  at0="-0.0001"  to-list0="-0.0001"
col2 type=BIGINT   at0=42         to-list0=42
```

128 位整数列与 DECIMAL 列**仍然返回十进制字符串**，只有普通 BIGINT 返回 `Int`。
所以 `Duckula::Decode` 不是冗余兜底 —— 删掉它，`rows` 与 `Series.to-list`
立刻退回字符串。§8.44 的结论作废，以本节为准。

顺带修的文档债：

- README「依赖」段还写着 `DB::DuckDB >= 1.0.1` / `Alien::Libduckdb >= 1.1.0`，
  和 `META6.json`（`1.3.1+` / `1.2.1+`）对不上，已补齐 `Arrow::IPC` /
  `Compress::Zlib::Raw` / `DB` 并说明 arrow 扩展是可选的；
- README 末尾"`LazyFrame` 与写入仍待实现"是 0.9.0 之前的话，删掉；
- `HANDOFF.md` 按 0.48.x 的现状重写（原文档停在 0.36.2）。

教训：**版本号 + 文档条目是一次提交的两半**。只升版本不写小节，等于把
"为什么"丢在 commit message 里；而 commit message 不会出现在读者的默认视角。
另外，**"上游已经修好了"这种结论必须现场复验** —— 驱动版本一升，行为可能
又变回去，而基于旧结论删掉的解码层会立刻变成生产事故。

---

### 8.56 P0 隐患：十组"不报错但结果错"（v0.49.0）

一次系统性排查（三路代码审查 + 逐条写脚本复现）找出 26 个问题，其中 10 组会
静默产生错误数据。这里记录根因与修法；回归在 `t/46-p0-hardening`（28 项）。

#### 1. 共享连接的两个 Session 会互相覆盖临时视图

`!view-name` 原来用**会话级**计数器 `$!view-seq`。`Session.new(:conn($c))`
允许两个会话共用一条连接，而临时视图是**连接级**的：两边都建
`__duckula_view_1`，后者 `CREATE OR REPLACE` 直接覆盖前者，先建视图的会话
之后派生出的 Frame 读到的是另一个会话的数据（实测 A 的 `head(1)` 返回 2）。

改成进程级 `state $seq`：同一进程内的会话不可能撞名；跨进程更不可能共用
连接。视图名格式不变，`Frame.view-refs` 的正则与既有测试都不用动。

#### 2. Project 叠在 Sort 之上不能物化 = 排序键被换掉

SQL 里裸列引用的 `ORDER BY` **优先绑定 SELECT 的输出别名**。`Query.locked`
只把 select / group / limit / offset 当屏障，`plan-query(Project)` 于是把
`ORDER BY "v"` 和"改名/改值"的投影留在同一层：

```raku
$e.lazy.sort-values('v').cast('v' => 'VARCHAR')
# 原来: SELECT ..., CAST("v" AS VARCHAR) AS "v" FROM (...) ORDER BY "v"  ← 按字符串排
# 现在: SELECT ... FROM (SELECT ... ORDER BY "v") ...                    ← 按数值排
```

修法与 `Aggregate` 对齐：`materialize if $q.locked || @($q.order).elems`。
**不能**把 order 塞进 `locked()` —— Filter 合到 Sort 层是安全的，塞进去会
把本来能合并的一层拆开。

#### 3. Expr 组合构造丢了 `window` / `is-aggregate`

`+` 传播了 `is-aggregate` 却没传播 `window`；`cast` / `not` / `coalesce`
/ `case-when` / `isin-subquery` 则两个都丢。后果：

- `with-column((rank(:desc) + 0))` 不被识别成窗口表达式 → 没有 `__duckula_ord`
  锚点 → DuckDB 按窗口顺序重排整表（实测行序 1,2,3 变成 2,3,1，
  **eager 与 lazy 一起错，所以两条路径对账抓不到**）；
- `agg(sum(v).cast('DOUBLE'))` 因 `is-aggregate` 丢失被当成"非聚合"拒绝。

三处构造（一元、二元、多参函数）统一传播：`window` 取任一操作数的窗口子句
（只关心 defined），`is-aggregate` 取 OR，`bare-agg` 一律保持 False（复合
表达式不能直接补 `OVER ()`）。

#### 4. Raku 的 `Rat.Str` 只有 6 位小数

`my $rate = $a / $b` 在 Raku 里得到的是 `Rat`，而 `(1/3).Str` 是
`"0.333333"`。`sql-literal(Numeric)` 直接 `.Str`，于是 `3 * (1/3)` 在 SQL 里
是 `3 * 0.333333 = 0.999999`，**eager / lazy 完全一致，测试对账同样抓不到**。

`sql-literal(Rat)` 现在分两种：分母只含 2/5 因子时按精确十进制渲染
（`1/10 → 0.1`），否则渲染成 `(n.0 / d)` 交给 DuckDB 做浮点除（与 `Num`
语义一致）。阈值 `filter(col('x') > 2/3)` 这类用法一并修正。顺带补了
`Date` / `DateTime` 字面量（原先落到 `unsupported SQL literal`）。

#### 5. `Session.sql` 先执行、后渲染

```raku
my $res = $!conn.query($text, |@args);          # ← 写操作已提交
my Str $relation = @args.elems ?? render-bindings($text, @args) !! $text;  # ← 这里抛
```

`render-bindings` 遇到不支持的参数类型会 die，但那时 INSERT 已经落库：调用方
收到异常、重试就变成重复写入。现在先渲染出 `relation-sql`，再执行。配合第 4
条的 `Date` 支持，`insert ... values (?)` 带日期也能正常走通。

#### 6. `close` 之后的使用会静默重开空库

`Session.close` 只关了自有连接，没有状态；`DB::DuckDB` 的 `conn` 访问器下次
会**懒重开一个空内存库**。于是 `close` 之后的查询要么静默成功（空库），要么
报 `Table ... does not exist` —— 用户会以为数据丢了。

新增 `$!closed` 与 `closed()`；`close` 置位、清空 `@!views`/`@!frames`；
`conn` 在 closed 时抛 `Duckula::X::Frame`。Session 内部所有 `$!conn` 取值改走
`self.conn`，Frame 等外部路径自然被同一道门挡住。重复 `close` 幂等。

#### 7. `ARRAY` 列变文本、`UNION` 列变 NULL

DB::DuckDB 的 `%NAME` 映射里没有 `ARRAY(33)` / `UNION(28)`，`ColumnView.type`
对两者都返回 `'UNKNOWN'`。`Decode` 按类型名前缀判断，于是：

| 类型 | 修前 | 修后 |
|---|---|---|
| `INTEGER[3]` | `"[1, 2, 3]"`（文本） | `(1, 2, 3)`（`to-list(:typed)`） |
| `UNION` | 整列 `Any`（静默 NULL） | 明确 die，提示先 cast 成 VARCHAR/JSON |

`type-decode-kind` 增加 `:$tid` 参数（ARRAY → kind 3，UNION → kind 4），
调用方传 `$view.tid`。UNION 在 ColumnView 层**确实拿不到值**（`at()` 与
`to-list(:typed)` 都是 `Any`），所以只能拒绝 —— 静默给一列 NULL 比报错危险得多。

#### 8. Excel 兜底读：大整数与 NULL

两个独立缺陷：

- `9007199254740993` 被推成 DOUBLE，读回 `9007199254740992`（身份证 / 订单号
  级别）。类型推断记录"是否全整数 + 最大绝对值"：超过 2^53 用 BIGINT，
  超过 int64 用 HUGEINT；**普通整数列仍保持 DOUBLE**，因为 `t/28` 有"兜底读
  与原生 `read_xlsx` 类型一致"的契约，不能整列改类型。
- 空白单元格返回 `''`：NULL 变成空串，并把整列从数值降级成 VARCHAR。现在
  `<c/>`（没有 `<v>`）返回 `Any`，推断时跳过空值，灌库时落 NULL。

#### 9. Excel 写出：XML 非法字符会产出读不回来的文件

控制字符（`U+0000–U+0008` 等）在 XML 1.0 里非法。修前 `to-excel` 会"成功"
返回，但产出的文件 DuckDB / ElementTree / Excel 全部拒收：

- **兜底写**：`xml-escape` 前先扫一遍，遇到非法字符当场 die，并指出是哪个
  单元格、哪个码位；
- **原生 `COPY ... (FORMAT XLSX)`**：DuckDB 的写出同样不过滤。改为先写
  `$path.tmp-<pid>`，用 `Duckula::ExcelRead::xlsx-illegal-char` 解压自检，
  没问题再改名到目标路径。**失败时临时文件删掉、原文件不动** —— 顺带解决
  "写一半把旧文件毁了"的问题。

#### 10. 可空 BOOLEAN 的 IPC 写出：true 全变 false（上游 bug）

`write-ipc` 的 Raku 兜底路径会把 `(true, false, NULL)` 写成
`(false, false, NULL)`。DuckDB 给的缓冲区是对的（实测 validity `0x7F`、data
`0xFF`），问题在 `Arrow::IPC::Write::BodyAcc.clear-bits`：

```raku
$!data[$b] = $!data[$b] +& ~(1 +< ($i % 8));   # ← Raku 的 ~ 是字符串化！
```

Raku 里 `~` 是**字符串化**，`~(1 +< 7)` 得到 `128` 而不是 `-129`。于是
"清掉第 7 位"实际等于"只保留第 7 位"，其余位全被清零。没有 NULL 的布尔列
不触发这段归一化，所以问题只在可空列上出现。

修复在 **Arrow::IPC 0.1.3**（同机另一个仓库）：改成
`0xFF +^ (1 +< $i)`，新增可空布尔往返回归，并用修复后的写侧重生成
`t/fixtures` —— 原夹具本身就是坏字节，上游 `01-ipc` 里
`[False, False, Any]` 的断言把错误行为固化成了"预期"。Duckula 侧依赖提到
`Arrow::IPC:ver<0.1.3+>`。

#### 教训

1. **"不报错"比"报错"危险**。这十组里有八组测试全绿、调用方也看不出问题，
   只有拿真实值逐条对账才暴露。性能/语义改造后要问"这个值还对吗"，不能只问
   "跑通了吗"。
2. **元数据是跨函数契约**。`Expr` 的 `window` / `is-aggregate` 只要有一个
   构造器忘了传，下游行为就静默退化；新增构造器时统一走传播 helper。
3. **上游 bug 要在上游修，但要先证实是哪一侧**。IPC 布尔这条用 pyarrow
   独立读了一遍才确定是"写坏"而不是"读坏"（`decode-ipc` 自己读自己永远是
   自洽的）。修完上游后，Duckula 侧只需要提依赖版本。
4. **别让兜底路径与原生路径的类型契约悄悄分叉**。Excel 大整数改 BIGINT 时
   `t/28` 立刻用"与 read_xlsx 一致"的断言挡住；最终选择只在 DOUBLE 会丢精度
   的区间（>2^53）才偏离原生。

---

### 8.57 P1 生命周期：不持有 Frame，也要保护视图（v0.50.0）

#### 1. 强引用注册表 = 内存泄漏 + O(n²)

0.46.0 为了不让 `drop-views` 删掉活 Frame 依赖的临时视图，让 `Session` 用
`@!frames` 强引用每个 Frame，`drop-views` 再从它们的 `relation-sql` 里收集
"还被引用"的视图名。两个问题：

- **从活的 Session 出发永远可达** —— 这不是普通循环引用（那种 GC 能收），
  而是"根对象持有全部历史 Frame"，Frame 又各自持有 `DB::DuckDB::Result`
  与物化出来的行数组；
- `register-frame` 用 `grep` 去重，注册是 O(n)，建 n 个 Frame 就是 O(n²)：
  实测 5000 个派生 Frame **14.2 s**、再 5000 个 **52.4 s**（4 倍）。

还连带一个功能性 bug：历史 Frame 永远"活着"，`drop-views` 会把所有视图都
当成"还有人用" —— 实测建 101 个视图后调用 `drop-views`，一个都删不掉。

#### 2. 改成"按视图名记引用计数"

Session 只存 `%!view-refs`（视图名 → 计数）：

```raku
method retain-views(@names) { %!view-refs{$_}++ for @names }
method release-views(@names) { ... 减到 0 就 delete ... }
```

- `Frame` 在 BUILD 里从 `relation-sql` 提取 `__duckula_view_N` 并 retain，
  DESTROY 里 release；**没有视图引用的 Frame 什么都不登记**（所以建普通
  Frame 是 O(1)）；
- `LazyFrame.sql` 的引用放在**计划树**的 `Plan::Source.view-holder`
  （`Duckula::ViewRef`）。派生 LazyFrame 共享同一份计划，只要还有任何一个
  活着，计数就不为零；`LazyFrame.discard-view` 负责"建了视图、校验没过"
  时的清理。
- `drop-views` 只跳过计数非零的视图；`:force` 无条件清。

实测 3000 个派生 Frame **0.12 s**（原来 5 s+），Session 的 `@!frames`
属性消失，Frame 可回收。

#### 3. 放弃的方案：GC 驱动的确定性清理

`ViewRef` / `Frame` 的 `DESTROY` 释放计数，但 **Rakudo 的 DESTROY 时机由
GC 决定**：普通对象常常到进程退出才触发（实测 `class C { method DESTROY
{...} }` 的对象在 2000 万次分配后仍未被回收；只有引用环会触发运行期
finalization）。也就是说：

- "活着的一定被保护"是成立的（计数只会偏高，不会偏低）；
- "死了的立刻释放"不成立 —— 长会话里 `drop-views` 可能一直认为视图有人在用。

两条路都试过：

1. **弱引用**：Raku 没有 `is weak` 属性（`Can't use unknown trait 'is' ->
   'weak'`），也没有可用的 `nqp::forcegc`；
2. **按需重建视图**（`drop-views` 删物理视图、保留定义，Frame 查询前自动
   `CREATE OR REPLACE`）：设计上更干净，但需要把 `relation-sql` 的每个执行
   入口（rows / elems / names / column / write-* / pivot / dtypes / info …）
   都接上"确保视图存在"，漏一个就是难查的 Binder Error，改动面远大于收益。

最终保留"计数偏高"的语义，并在文档与测试里写清楚：**默认保护，`:force`
才能确定性清理**。这不是妥协到旧行为 —— 旧行为是"活对象被删、之后报
`Table does not exist`"，现在是"活对象一定安全，历史计数可能延迟释放"。

#### 4. 沙箱：写路径不能漏

`:sandbox` 的 `enable_external_access=false` 只约束 DuckDB，管不到 Raku 的
`spurt`。`to-csv` / `to-excel` 早就检查了，`write-ipc` 漏了 —— 实测沙箱
会话能写出 434 字节的 `.arrow`。现在：

- `Frame.write-ipc` 在碰文件前调 `Session.require-file-access`；
- `Duckula::Arrow` 记住来源 session，`Arrow.write-ipc`（不经过 Frame 的
  快捷路径）同样检查；
- `ipc-buf` 不落盘，不查。

另外 `:sandbox` 不再接受借用的 `:conn`：`enable_external_access=false` 在
数据库运行期**不可逆**（DuckDB 拒绝再打开），对调用方传入的连接做这种
永久降权太危险。要隔离就 `Session.new(:sandbox)` 让它自己开连接。

#### 5. `join(:suffix(''))` 撞名死循环

`unique-name` 的实现是 `$cand ~= $suffix while %taken{$cand}`。后缀为空串
时 `$cand` 永远不变，撞名就直接挂死（实测 15 s 无输出）。现在检测到
"空后缀 + 撞名"当场 die，并提示改后缀或改名。

#### 6. `write-ipc` 非法 format 毁文件

底层 `Arrow::IPC::Write::write-ipc` 是"先 `open(:w)` 截断目标文件、再校验
format"，传 `:format<feather>` 会把已有文件清成 0 字节。Duckula 侧现在：

1. 先白名单校验 `format ∈ {file, stream}`；
2. Raku 兜底写走临时文件 + 改名（`Duckula::ArrowIPC::write-ipc`），原生
   `to-arrow-ipc` 路径同样先写临时文件再改名 —— 编码中途失败不留半截文件，
   也不毁旧文件。

#### 7. 排查中发现的上游行为（未修，记录备查）

`DB::DuckDB` 会**按 SQL 文本缓存 Result**：`drop-views` 之后再执行同一条
`select * from __duckula_view_1`，仍会命中旧结果；换一条没跑过的 SQL 才会
报 `Table ... does not exist`。这解释了"视图明明掉了、查询还成功"的现象，
也意味着**测试里不能用同一条 SQL 验证"视图已删"**（`t/47` 的 `:force`
用例特意换了一条 SQL）。这属于 DB::DuckDB 的行为，是否算 bug 需要上游确认
（缓存键只有 SQL、不含 schema 版本）。

#### 教训

1. **"谁还在用"要靠显式登记，不要靠 GC**。Rakudo 的 finalizer 时机不适合
   做资源回收；对象生命周期与资源生命周期要分开设计。
2. **删除类 API 必须有两个档位**：默认保守（保护活对象）、显式危险
   （`:force`），并把"延迟释放"写进文档，而不是假装它是精确的。
3. **沙箱要逐个写入口检查**。`enable_external_access` 管不到 Raku 侧文件
   IO，凡是 `spurt` / `open(:w)` / `write` 都要过 `require-file-access`。
4. **测试也会被缓存骗**。验证"资源已不存在"时，换一条没执行过的 SQL 或
   直接查系统表，别复用同一条语句。

---

### 8.58 P2 边界：排序合并、辅助列名、空集聚合、Excel 解析（v0.51.0）

#### 1. 叠两次 sort 应该是"多键稳定排序"

`plan-query(Sort)` 原来的注释是"外层排序直接覆盖内层：同一层只能有一个
ORDER BY"。但 SQL 只能有一个 ORDER BY 不等于要丢掉内层键 ——
`sort(g).sort(v)` 的语义是**主键 v、次键 g**：

| 路径 | 修前 | 修后 |
|---|---|---|
| lazy | `ORDER BY "v"`（只按 v） | `ORDER BY "v", "g"` |
| eager | 两层嵌套，主键 v、次键 g | 同左 |

修法：同层（`!locked`）时把内层键接在外层后面。被投影/分组隔开时必须物化
（内层列名在外层可能已经不存在）；LIMIT/OFFSET 仍然无条件物化（否则排序
作用在截断前的全表）。

`t/11` 原来那条 "外层覆盖内层，不多一层子查询" 的断言锁的是错误行为，
已改成多键断言。

#### 2. 辅助列名要逐个避让，不是避让一个

`tail` 里 `$rn = '__duckula_rn'` 做了避让，但 `$cnt = $rn ~ '_n'` 没有；
`iloc-sql` 干脆把 `__duckula_n` 写死。用户列恰好叫这些名字时：

- `tail(1)` 生成 `EXCLUDE("__duckula_rn", "__duckula_rn_n")`，把自己算行数
  用的 count 列和用户列一起排除，结果为空；
- `iloc` 的 `count(*) OVER () AS "__duckula_n"` 覆盖用户列，`EXCLUDE` 再把它
  摘掉 —— 用户数据静默消失，列数还对不上。

现在 `$cnt` 也循环避让，`iloc-sql` 增加 `@names` 参数（调用方传 `self.names`）。
这类"隐藏辅助列"的惯用法：**先拿全部已知列名，再循环加后缀直到不冲突**。

#### 3. `transform()` 只接裸聚合

`transform` 的实现是"给聚合补 `.over(keys)` 再写回同名列"。`OVER` 只能跟在
**一个函数调用**后面，而 `(sum(v) / count(*))` 是复合表达式：

```sql
(sum("v") / count(*)) OVER (PARTITION BY "g")   -- Parser Error
```

修前校验只看 `is-aggregate`（复合表达式也是 True），于是把语法错误甩给
DuckDB。现在额外要求 `bare-agg`，并提示正确写法：

```
put .over() on each aggregate and combine the window expressions instead,
e.g. (col('v').sum.over(...) / len().over(...))
```

#### 4. 空集 `SUM` = 0（单位元），其余聚合保持 NULL

SQL 的 `SUM` 在零行时返回 NULL；pandas/polars 返回 0（`sum` 的单位元）。
`count` 本来就是 0，`mean`/`min`/`max` 返回 NULL/NaN 也可接受 —— 只有 sum
这一格不一致。

修法：`Expr` 记录裸聚合的函数名（`$.agg-fn`），`GroupBy.spec` 在生成投影时
对 `bare-agg && agg-fn eq 'sum'` 包一层 `coalesce(..., 0)`。这样：

- 零行全表聚合 → `0`；
- 全 NULL 的分组 → `0`（与 polars 的 sum 语义一致）；
- `mean`/`min`/`max` 不动。

只包**裸 sum**，复合表达式（`sum/count` 之类）不改写，避免改变用户显式写出的
语义。

#### 5. Excel：自闭合标签与 zip bomb

两个手写解析器的边界：

- `<row r="2"/>` 没有 `</row>`，原实现会去找**下一个** `</row>`，把后面一整行
  当成自己的 body 吞掉（行数少一、之后整体上移）。现在看到标签以 `/>` 结尾
  就按空行处理；
- `<si/>`（空的共享字符串项）原来只匹配 `<si>`，这种项被跳过，导致它之后
  所有共享字符串索引错位（文本整体串一位）。现在 `<si` 后判断是否自闭合，
  是就 push 空串；
- ZIP 条目的 `usize` 完全由文件决定，`Buf.allocate($usize)` 之前没有任何上限，
  一个声明 4 GB 的条目就能吃光内存。现在单条目上限 256 MB、总解压上限 1 GB，
  超了直接 `Duckula::X::Frame` 报错。

#### 6. 依赖取舍：Arrow::IPC 为什么保留

问题：既然 DuckDB 自己就能 `to-arrow-ipc` / `read_arrow`，独立维护一个
纯 Raku 的 Arrow IPC 包还有必要吗？

事实（2026-11-26 核对）：

| 项 | 结论 |
|---|---|
| 本机 `conn.arrow-available` | **True**（2026-11-26：`arrow-available` 会 `INSTALL`+`LOAD`，扩展装好后即可用；离线/无扩展构建仍是 False） |
| 有扩展时写 `.arrow` | DuckDB 原生 `to-arrow-ipc`（C++，0.47.0 起优先走这条） |
| 没扩展时写 `.arrow` | 只能走 `Arrow::IPC::Write` 的 Raku 编码 |
| 没扩展时读 `.arrow` | 只能走 `Arrow::IPC::Read` 的 Raku 解码 |
| 谁依赖它 | Duckula、Rakuish（`Rakuish::Data::Arrow`，独立依赖，不经过 Duckula） |
| 它自身的依赖 | **零**（只 `use NativeCall`） |
| 代码量 | 6 个模块、约 1900 行（FlatBuffers 读写 + IPC 格式 + C data） |

两条路径都实测过（2026-11-26）：原生 `to-arrow-ipc` 写出的文件，DuckDB 原生
`read_arrow` 与 `Arrow::IPC` 的纯 Raku 解码器读出来逐值一致（含可空 BOOLEAN
与 `LIST<INT>`），同数据下原生与 Raku 编码的 IPC 字节数一致。所以它不是
Duckula 的私有实现细节，而是**两个项目的公共底层**：Rakuish 的 `.arrow`
快照/数据交换也直接用；离线或没有 arrow 扩展的平台上，它是唯一能读写的路径。
`t/48` 在 `arrow-available` 为真时锁住原生路径，为假时 skip。

代价是维护面（0.1.3 刚修了可空布尔写出的 bug），收益是平台无关 + 可被复用。
判断：**保留**。真要考虑收敛，也应该是"把 FlatBuffers 编解码抽成更底层的
包"，而不是把 IPC 并回 Duckula —— 那只会让 Rakuish 反向依赖 Duckula。

#### 教训

1. **"只能有一个 ORDER BY" 是语法限制，不是语义限制**。合并键比覆盖键更接近
   稳定排序的定义。
2. **辅助列名是注入面的一种**：固定名字迟早撞上用户列，必须按已知列名避让。
3. **聚合的单位元要逐个对**：sum/count 有单位元，mean/min/max 没有；统一处理
   反而会错。
4. **手写 XML/ZIP 解析器要按"标签"而不是按"固定字符串"匹配**，自闭合形式是
   合法且常见的；解压前必须有大小上限。

---

### 8.59 IPC 临时视图命名、xlsx 数值边界，以及一条订正（v0.51.2）

#### 1. 原生 IPC 路径的临时视图名要按"调用"而不是按"会话"

`Frame.write-ipc` / `Frame.ipc-buf` 的原生路径要先把 `relation-sql` 包成
`CREATE TEMP VIEW`，再把视图名交给 `to-arrow-ipc`。旧实现用
`$!session.WHICH` 的字母数字前缀拼名字，于是**同一个 Session 的每次调用
都得到同一个视图名**：

- 并发调用（两个 `start` 任务同时写）会撞 `CREATE TEMP VIEW`；
- 上一次若在 `CREATE` 与 `DROP` 之间异常终止，残留视图会让下一次直接失败；
- 共用 `:conn` 的两个 Session 名字前缀不同，但同进程内仍可能重复。

改为**进程级自增序号** `__duckula_ipc_<n>`（Frame.rakumod 的
`$IPC-VIEW-SEQ`）。视图是连接级的临时对象、用完即 `DROP`，名字只在本方法
内可见，所以全局序号不泄露状态，也天然覆盖共用连接的情形。`t/48` 增 3 项：
调用前后 `duckdb_views()` 里都没有 `__duckula_ipc_%` 残留，连续两次
`ipc-buf` 都成功。

#### 2. xlsx 的两条固有边界（不是写入 bug，写进文档而不是"修"）

2026-11-26 实测（原生 / Raku 两条写入路径表现一致）：

| 输入 | 写出后再读回 | 说明 |
|---|---|---|
| `9007199254740993::BIGINT` | `9007199254740992e0`（DOUBLE） | xlsx 数值单元格是 IEEE double，超过 2^53 的整数**在文件格式里就存不下**；Excel 自己也会这样舍入。要原样保留只能写文本（列类型随之变 VARCHAR），当前不做 |
| 尾部全 NULL 行 | 行数少 1，全 NULL 行消失 | xlsx 以"没有非空单元格"作为数据结束；两种写入与两种读取都如此，属格式语义 |

这两条都是"格式限制"而非实现缺陷；要知道就查这一节，不要当成精度 bug 再修
一遍。

#### 3. 订正：DB::DuckDB 并不按 SQL 文本缓存 Result

0.50 的排查笔记里写过"DuckDB 按 SQL 缓存结果，drop 视图后同一条 SQL 仍返回
旧结果"。2026-11-26 用 `Session.sql` 逐项复验，**不成立**：

- 同一张表，`insert` 前后执行同一条 `select count(*)`，得到 0 → 1；
- 同一条 `select i from v order by i`，视图定义被 `CREATE OR REPLACE` 改成
  另一个过滤条件后，立刻返回新结果；
- `DROP VIEW` 后同一条 SQL 报 `Catalog Error: Table with name v does not exist`。

`Session.sql` 每次都 `prepare` + 执行，没有 Result 缓存。之前看到的"旧结果"
来自仍然持活的 `Frame` / `DB::DuckDB::Result` 对象（它们本来就绑着当时的
计划），不是驱动缓存。以后遇到"读旧数据"先查是不是对象被留住了。

---

### 8.60 输入临时表按指纹命名与复用（v0.51.3）

`read-arrow` / `Duckula::ExcelRead::read-excel` 都要先把文件内容落到一张临时
表（§8.18 的 Arrow 解码路径、§8.24 的 Excel 读入）。旧实现用"进程级自增序号"
命名（`__duckula_arrow_<n>`、`__duckula_xlsx_<pid>_<n>`），于是**同一个文件读
N 次就攒 N 张表**：临时表只能随连接关闭消失，`drop-views` 也不认识它们，长
会话里会稳定增长。

0.51.3 起表名由「输入指纹」派生：

| 入口 | 键 | 表名前缀 |
|---|---|---|
| `read-arrow` | `arrow:<engine>:<绝对路径\|大小\|mtime>` | `__duckula_arrow_` |
| `read-excel` | `excel:<reader>:<绝对路径\|大小\|mtime>\|sheet\|header\|all-varchar` | `__duckula_xlsx_` |

- `engine` 是 `native` / `raku`：原生 `read_arrow` 与纯 Raku 解码器的类型映射
  并不完全一样（例如 INTERVAL：native 侧是原生类型，兜底侧落成 VARCHAR）；
  两张表混用会让 `t/17` 的"native vs 兜底逐行对比"变成同一张表和自己比。
- `reader` 是 `python`（大文件 CSV 快路径）/ `raku`（纯 Raku 解析）：两条路的
  类型推断规则不同，同样不能共用表。
- 指纹 -> 名字的映射放在模块级 `%INPUT-TABLE-NAMES`（两个模块各一份），同一
  指纹复用同一个名字；第二次读对同名表做 `CREATE OR REPLACE TEMP TABLE`。
- 文件被改写（size/mtime 变）则指纹变、换一张新表；旧 `Frame` 的 SQL 已经生
  成，仍指向旧表、读到旧内容（这是想要的语义：Frame 是快照）。
- `:name` 显式命名保持原样，不登记进映射。

不"命中就跳过建表"的原因：解码缓存（§8.18）和临时表是两层，跳过建表会让
`arrow-cache-stats` 的命中计数失真；重写同名表的代价很小，而"名字不增长"
已经消掉了会话内累积。映射是进程级的，共用 `:conn` 的两个 Session 读到同一
文件会共用同一个表名 —— 内容由同一份文件决定，语义上等价。

测试：`t/49-input-tables.rakutest` 8 项（同文件复用、行数据一致、表数量不累
积、文件改写换表、旧 Frame 仍读旧内容、xlsx 复用）。`t/17` / `t/20` 里原
"每读一次换一张表"的断言相应改为"同一文件复用同一张表"。

#### 测试脚本与 CI

`tools/run-tests.raku`：逐文件跑 `t/*.rakutest`（可传文件列表），按
`ok ` / `not ok` 统计，崩溃时打 stderr 尾部，有失败退出码 1。Windows 与 WSL
用同一条命令：

    raku tools/run-tests.raku

仓库根的 `.github/workflows/ci.yml` 是镜像用的流水线（Rakudo + 依赖 +
`tools/run-tests.raku`）。Gitee 侧的流水线要在 Gitee Go 界面里接，读的是
`.workflow/` 目录，当前**没有**提交 Gitee Go 配置，接的时候照 `.github` 那份
改路径。

---

### 8.61 v0.52.0 加固：把"静默出错"改成当场报错（v0.52.0）

这一版没有新算子，只有一批"以前会悄悄给错结果"的口子。共同的原则是：
**能算对就算对，算不对就 die**，不留"看起来成功、其实是另一种语义"的路径。

#### 1. `iloc` 不再把同名数据列当成行号

`With-row-index` 产出的行号列，与用户数据列在名字上无法区分 —— 以前
`iloc` 只按名字判断，于是 `select 1 as id, 9 as index` 这种表 `iloc(0)`
会把真实列 `index` 当行号 EXCLUDE 掉、并另造一列行号。现在：

- 只有 `with-row-index` **标记过**的列（`Frame` / `LazyFrame` 新增
  `$!row-index-col`，`derived` / `collect` 沿计划树传递）才当稳定行号；
- 名字撞上普通数据列时，改用临时列 `__duckula_iloc_rn`（`private-name`
  逐次加下划线避让），`Index.iloc-sql` 新增 `:$drop`，把临时列与行号列一起
  写进最终 `SELECT * EXCLUDE (...)`，**不泄漏到输出**，也不改写调用者的
  `row-index-col` 元数据；
- `:name` 指向未被标记的同名列同样按"数据列"处理，元数据只由
  `with-row-index` / `index` 设置。

三分支实现见 `lib/Duckula/Frame.rakumod` 的 `iloc` 与
`lib/Duckula/LazyFrame.rakumod` 的同名方法（新列 / 复用标记列 / 同名数据列）。

#### 2. `unpivot` 默认保留 NULL 行

旧写法 `UNPIVOT (rel) ON a, b INTO NAME n VALUE v` 有两个问题：在 DuckDB
2.0.0 里直接报 `Parser Error: syntax error at or near "ON"`，而且它的语义是
**静默丢 NULL 行** —— 与 pandas `melt` 不一致。现在 `Reshape.unpivot-sql`
改成标准表因子写法：

    SELECT * FROM (rel)
    UNPIVOT [INCLUDE NULLS] (value FOR variable IN (a, b)) AS __duckula_up

`Frame` / `LazyFrame` 的 `unpivot` 新增 `Bool :$keep-nulls = True`，`:!keep-nulls`
才回到旧行为。注意列名仍走 `private-name` 避让，撞名不会覆盖。

#### 3. `merge-asof` 的时间键按毫秒算距离

`:tolerance` 以前拼 `INTERVAL n seconds`，再套 `abs(...)` 算距离。DuckDB
2.0.0 拒绝 `abs(INTERVAL)`：

    Binder Error: No function matches the given name and argument types 'abs(INTERVAL)'

于是时间键 + `:tolerance` 的组合必然报错。现在 `AsOf.asof-tolerance-sql`
对时间类型写 `sql-literal($tolerance * 1000)`（毫秒整数），
`asof-layout` 的距离表达式改成
`abs(epoch_ms(l.key) - epoch_ms(r.key))`；非时间键仍是 `abs(l - r)`。
`asof-tolerance-sql` 的 `$dtype` 参数决定走哪条。

#### 4. `sql-literal(DateTime)` 保留微秒

以前只格式化到整秒，`.123456` 被截成 `.000000`：`filter(col('t') == $dt)`
得到 0 行，而走 `?` 绑定的同一条条件却能命中 —— 同一个条件两种结果。现在
按 `whole-second` + `Rat` 小数部分拼出 6 位小数（`.500000` 也补齐 6 位，
整秒不写小数点）。已知取舍：`.9999995` 以上的四舍五入会被 clamp 到
`.999999`，不跨秒进位（差值 < 1µs，DuckDB 的 TIMESTAMP 也存不下）。

#### 5. `read-arrow` 显式 `:name` 不再静默覆盖

`read-arrow($path, :name<raw>)` 以前无条件 `CREATE OR REPLACE`，把用户
同名的表/视图覆盖掉。现在先用 `duckdb_tables()` / `duckdb_views()` 查名
（`ArrowRead.object-exists`），撞上就 die `Duckula::X::Frame`：

    read-arrow: object 'raw' already exists in this connection;
    choose a different :name (read-arrow no longer silently replaces it)

自动派生的表名不受影响（指纹命名，见 §8.60）。

#### 6. Arrow 缓存指纹加 ctime

`file-fingerprint` 以前是「绝对路径 + 大小 + mtime」。`rsync -t` / `cp -p` /
`Copy-Item` 这类保留 mtime 的覆盖会让"新内容 + 旧 mtime"命中旧缓存，读到
上一版数据。现在把 `$io.changed`（ctime）也编进键：POSIX 上写内容必然刷新
ctime，mtime 被还原也不影响。

注意：Windows 上 `.changed` 与 `.modified` 同步刷新（`spurt` / `.copy` 都会
同时改两者），所以"同大小同 mtime 不同内容"的回归用例在 Windows 上造不出
来；`t/20` 用"改写后指纹变、重解"覆盖主路径，ctime 部分靠代码审查。

#### 7. `read-excel` 原生失败时退回纯 Raku

原生 `read_xlsx` 的类型推断在"首格空、后续是字符串"的表上会报
`Could not convert string ... to DOUBLE`，整次读取失败。`Session.read-excel`
现在先 `try` 原生路径，拿不到 `Frame` 就退回 `Duckula::ExcelRead::read-excel`
（纯 Raku 解析，类型按字符串判断）。

#### 8. 未知命名参数不再被 `*@` 静默吞掉

Raku 的 method 签名只收 `*@` 时，多余的命名参数会被 slurpy **静默丢弃**：
`$df.select('a', :bogus<1>)` 以前照常返回。`Clean.reject-named` 收口后，
公开算子统一 `*@..., *%extra --> 返回类型`，首行调
`reject-named(%extra, '方法名')`，报：

    select: unknown named argument(s): bogus

覆盖 `Frame` / `LazyFrame` 的 `set-index`、`select`、`filter`、`with-columns`、
`group-by`、`agg`、`concat`、`unique`、`rename`、`drop`、`drop-nulls`、
`fill-nulls`、`cast`、`astype`、`explode`、`unpivot`、`where`、`mask`、`query`，
`GroupBy` 的 `spec` / `agg` / `transform`，以及 `Series` 的 `where` / `mask` /
`isin`。Raku 的返回类型必须留在参数表末尾（`*%extra --> Duckula::Frame`），
写成 `--> T, *%extra` 会报 `Malformed return value` —— 批量改签名时要盯住。

#### 9. v0.52.1：补齐剩余 `*@` 入口，并给 Excel 兜底补回归

v0.52.0 的 `reject-named` 只覆盖了算子层，收 `*@` slurpy 的入口还剩一批漏网的：
`Session.sql` / `Session.execute`、`LazyFrame.sql`、`Duckula::Resample.agg`，
以及 `Duckula::Expr` 的 `over` / `cum-sum` / `cum-max` / `cum-min` /
`cum-count` / `shift` / `diff` / `rank` / `rolling-sum` / `rolling-mean`（都收
`*@by`）。Raku 的 **method** 对未知命名参数是**静默丢弃**（`sub` 才报
"Unexpected named argument"），所以 `col('v').sum.over(:bogus<1>)` 以前会
一声不响地返回一个根本不带 `bogus` 的窗口表达式 —— 和"算子层漏参数"是同一
类坑，只是入口更偏门。这批入口现在同样收 `*%extra` + `reject-named`；
`Duckula::TimeSeries` 为此新增 `use Duckula::Clean;`（`use Duckula::Frame`
只把 Frame 的导出符号拉进来，不会把 Clean 的 `reject-named` 传递过来）。

`read-excel` 的原生兜底路径（`try { self.sql(excel-source-sql(...)) }` 失败后
退回 `Duckula::ExcelRead::read-excel`）原先没有回归测试，原因是"能让
`read_xlsx` 类型推断翻车"的 xlsx 不好造。现在用
`Duckula::ExcelWrite::write-xlsx` 现场写一张：`code` 列前三行是数字、第五行
蹦出字符串 `oops`，`read_xlsx` 把该列推断成 DOUBLE，读 A5 时抛
`Invalid Input Error: read_xlsx: Failed to parse cell 'A5':
Could not convert string 'oops' to DOUBLE`。`read-excel` 捕获后退回纯 Raku
解析，返回 4 行、`code` 整列成 VARCHAR（`"1"` / `"2"` / `"3"` / `"oops"`）——
兜底路径本来就更宽松，不该让整次读取失败。测试里先用 `dies-with`（匹配任意
异常，而非只匹配 `Duckula::X::Frame` 的 `dies-frame`）确认夹具真的能让原生
路径失败，再断言兜底结果，这样夹具与兜底行为各自都有锁。

测试：`t/50-v0520-hardening.rakutest` 40 项（unpivot 5 + asof 4 +
sql-literal 5 + read-arrow 4 + reject-named 18 + read-excel 4），全套 51 文件
**1769 项**。

### 8.62 Series 聚合回到 SQL，并修掉 ColumnView 的三个聚合 bug（v0.53.0）

#### 1. 为什么又下推：§8.50 的取舍有前提是错的

§8.50 记录 0.43.0 把 `Series.sum/min/max/mean/count` 下推、0.45.0 又撤回，
理由是"类型正确 + 不触发物化"。复核这条取舍时量了 1,000,000 行的一列：

| 列类型 | ColumnView 路径 | SQL 路径（下推后） |
|---|---|---|
| BIGINT | 0.80 s | 0.061 s |
| HUGEINT | 2.22 s，**值错** | 0.006 s，值对 |
| DECIMAL(18,3) | 2.06 s，Num 有浮点误差 | 0.006 s，Rat 精确 |
| DOUBLE | 5.37 s（1M 行含 NULL） | 0.006 s |

"不触发物化"只对**整列取值**成立；聚合只返回一行，不会搬数据。真正的问题
是"类型正确"那一半 —— ColumnView 的聚合本身有 bug，而且不是偶发。

#### 2. DB::DuckDB 侧：`ColumnView.!agg` 的三个缺陷（1.4.3 修）

`lib/DB/DuckDB/ColumnView.rakumod` 的 `!agg` 以前：

1. **128 位类型读错字。** HUGEINT / UHUGEINT / DECIMAL(>18 位) 的元素是
   两个 64 位字，`nativecast(CArray[uint64])` 之后 `$ca[$k]` 只拿到低字，
   于是求和把"低字/高字"混在一起：0..9 的 HUGEINT 列 `sum()` 得 **10**
   （真值 45），×1000 得 10000；负值高字全 1，`sum()` 能给出
   **147573952589676412914**（1.4e20 的越界垃圾）。`at()` / `int64()` 是对的
   （按 `2*off`、`2*off+1` 读并对高字做符号扩展），只有 `!agg` 走错了。
2. **非 raw 列直接返回 Any。** VARCHAR / DATE / TIMESTAMP 列不是 raw，
   `!agg` 第一行 `return Any unless $!raw` 就把它们全挡掉了：文本列的
   `.min` / `.max` 永远是 Any（SQL 明明给得出 `"a"` / `"2024-01-01"`）。
3. **DECIMAL 走浮点累加器。** `$is-int = !is-float && tid != DECIMAL` 把
   DECIMAL 排除在整数累加之外，累加器从 `0e0` 起步，精度在缩放前就丢了；
   `mean` 还会把 Any 除进数字上下文，打一行 "Use of uninitialized value"。

修法：128 位按字对还原（与 `int64` 同一套符号扩展）；非 raw 列改走
`!agg-decoded`，用 `cmp` 比较（注意 Raku 的 `<=` / `>=` 对 Str 会 numify 成
Failure，`max` 因此以前会返回最小值）；DECIMAL 用 Int 累加、最后一次性缩放；
`mean` 在 `sum` 未定义时返回 Any。`t/06-column-view.rakutest` 加了一节
（61 项里的 43–61），把 128 位求和、文本/时间 min/max、可空列、全 NULL 列
都钉住。

#### 3. Duckula 侧：五个聚合下推，语义对齐 pandas

`lib/Duckula/Series.rakumod` 新增三个私有方法：

- `!sql-type`：`$!frame.dtypes{$!name}`（裸 Series 给空串）；
- `!agg-sql($fn, :$zero-if-null)`：拼 `fn(col)`，浮点列追加
  `FILTER (WHERE NOT isnan(col))`，`COALESCE(expr, 0)` 可选，最后走
  `!scalar`；
- `!require-numeric($agg)`：非数值列 `die Duckula::X::Series`，消息带
  `cast it to a numeric type first (cast('x' => 'DOUBLE'))`。

`count` / `sum` / `min` / `max` / `mean` 全部改成走 SQL（裸 Series 保留
ColumnView 退路）。几个刻意的语义选择：

- **NaN 当缺失值**（pandas 的 skipna）：DuckDB 把 NaN 当作可排序的值，
  无过滤时 `SUM` 传播 NaN、`MAX` 返回 NaN；`FILTER (WHERE NOT isnan(...))`
  让 `[1.5, NaN, NULL]` 的五个聚合都给 `1.5`，`count` 给 1。
- **空集/全 NULL 的 `sum` 给 0**（pandas 的单位元），`min` / `mean` 给 Any。
  以前空表 sum 给 Any，全 NULL 给 0，两条路径不一致。
- **`count` 也下推**：pandas 的 `count` 不计 NaN，而 `ColumnView.count` 只
  看 NULL 位，NaN 会被算进去。
- **`mean` 对 BOOLEAN 用 `avg(CAST(col AS BIGINT))`**：DuckDB 没有
  `avg(BOOLEAN)`，而 pandas 的 bool 列平均是 True 的比例。

类型契约（与 `GroupBy.agg` 走同一条 `column-decode`）：

| 列类型 | sum | min / max | mean |
|---|---|---|---|
| 整数 / HUGEINT | Int | Int | Num |
| DECIMAL | Rat（精确） | Rat | Num |
| FLOAT / DOUBLE | Num | Num | Num |
| VARCHAR / DATE / TIMESTAMP | 报错（`Duckula::X::Series`） | Str | 报错 |
| BOOLEAN | Int（True 的个数） | Bool | Num（比例） |
| 全 NULL / 空集 | 0 | Any | Any |

`!scalar` 也改了：不再造派生 Frame 走 `Frame.rows`，而是直接
`$f.session.conn.query($sql)` 再用 `column-decode` 解码。原因有两条 ——
聚合结果只有一行，走 rows 会触发 `Frame.materialize` 计数器（`t/44`
守着"取列不物化"），而且白建一个 Frame。

#### 4. Arrow::IPC 的边界：维持现状，写进约定

结论是**保留独立包**（`Arrow::IPC` 仍是硬依赖），理由与 §8.58 第 6 节一致：

1. 无 arrow 扩展时它是唯一的读写路径（`arrow-available` 为 False 的机器
   只能靠 Raku 编解码），依赖方向不能反过来；
2. `Rakuish` 等下游直接 `use Arrow::IPC`，把它并回 Duckula 会让这些包拖着
   整个 Duckula + DB::DuckDB + libduckdb；
3. 零依赖（只有 FlatBuffers + IPC + C data 六模块），和 DuckDB 驱动没有耦合。

要补的只是文档约定（不是代码）：`Arrow::IPC` 的 `Result` 不能与 Duckula 的
`Frame` 共享（`Frame` 必须拥有独立 `Result`，见踩坑清单）；原生
`to-arrow-ipc` 与纯 Raku 编码器产出的字节不保证相等，只保证互相可读 ——
测试只断言"能读回同样的值"，不断言字节相等（`t/48` §11/§12、`t/11`、
`t/39`、`t/40` 都是这个口径）。

测试：`t/51-v0530-aggregates.rakutest` 42 项，`t/06-column-view.rakutest`
61 项（DB-DuckDB 仓库），全套 52 文件 **1811 项**。

### 8.63 Rakuish ⟷ Duckula 边界的五件契约（v0.54.0）

ADR-0069（Rakuish 侧）把两个库的分工写成一句话：**关系代数归 Duckula，
值的表示与显示归 Rakuish**。Rakuish 的 `Table` 只是"一列类型 + 一批 Hash
行"的容器，不补 group-by / having / 窗口函数 —— 需要时 `$t.sql(...)` 交给
我们。两边唯一的出口是 `Rakuish::Data::Duck.table-from-frame`，它永远返回
Table，不漏 Frame；Duckula 侧不 `use Rakuish`，依赖方向是干净的。

ADR 第 8 节列了五件"待上游决定"的契约。这一节记录 Duckula 侧的处置：**四件
本来就已经是对的，只是没人测、没人写；一件（`append-arrow`）是新开的**。

#### 1. `columns-typed` 转正成公共 API

`Frame.columns-typed` 从 v0.36 起就在，但一直是"为 Rakuish 写的内部方法"：
没有测试、README 里只有一句带过。它的契约现在写进 docstring 并在 v0.54.0
起冻结：

- 返回 `List`，长度等于 `names.elems`（**每个名字一列**，不是每行一个）；
- 每列是 `List`，长度等于 `elems`（列被拉齐，不会有的长有的短）；
- SQL NULL 在位时是 `Any`（不是 `Str` 的 `''`、也不是 `0`）；
- 结果等于 `rows` 的转置；
- 嵌套类型按原结构返回：LIST → tuple，MAP / STRUCT → Hash。

`t/52` 第 1–9 项把这五条全钉住了（含 `INTEGER[]` / `MAP(INTEGER, INTEGER)` /
`STRUCT(a INTEGER)` 三种嵌套）。

#### 2. `ipc-buf` 的 TIMESTAMPTZ 已经是好的

ADR 里那句"0.33.1 的 ipc-buf 在 timestamp/date 上产出读不了的字节流"是
历史问题。v0.54.0 实测（pyarrow 26.0.1、DuckDB v2.0.0）：

| 产物 | pyarrow 读到的类型 | 值 |
|---|---|---|
| `write-ipc(:format<file>)` | `timestamp[us, tz=Asia/Shanghai]` | `2024-01-01 01:00:00Z` |
| `write-ipc(:format<stream>)` | 同上 | 同上 |
| `ipc-buf`（stream） | 同上（`pa.ipc.open_stream`） | 同上 |
| DuckDB `read-arrow` 读回 | `TIMESTAMP WITH TIME ZONE` | 显示 `+08` |

DATE 是 `date32[day]`，TIMESTAMP 的微秒 `.123456` 完整保留。纯 Raku 解码
（`DUCKULA_ARROW_RAKU=1` / `:native(False)`）给出 `2024-01-01 01:00:00+00`
——同一时刻，只是把偏移归一化成 UTC 文本，不是 bug。所以这条**不改代码**，
只补 `t/52` §2 的三路互认（native / 纯 Raku / DuckDB 回读）。

#### 3. `head(n)` 本来就是惰性的

`LazyFrame.head` 直接 `self!derive(plan-limit($!plan, $n))`：返回的还是
LazyFrame，`explain` 里能看到 `LIMIT`，`collect` 时才发 SQL。`limit(n)` 走
同一条路径，`tail(0)` 退化成 `head(0)`。`Frame.head(n)` 则把 `LIMIT n` 写进
SQL（`SELECT * FROM (...) AS __duckula_head LIMIT n`），同样不搬数据。
这条也是补测试与文档（`t/52` §3 共 6 项，含 `head(3).head(1)` 与 `head(0)`）。

#### 4. 类型映射表

Rakuish 判断"这个值该怎么显示"要经过 `dtype-from-sql`。以前这张表只存在
于代码里，现在写进 README 的 dtype 段，并由 `t/52` 断言关键行：

| SQL 类型 | `dtype.name` | Arrow IPC 格式（实测） |
|---|---|---|
| `BIGINT` | `Int64` | `int64` |
| `HUGEINT` | `HUGEINT` | `decimal128(38, 0)` |
| `DECIMAL(p,s)` | `DECIMAL(p,s)`（保留精度） | `decimal128(p, s)` |
| `VARCHAR` | `string` | `string` |
| `BOOLEAN` | `boolean` | `bool` |
| `DATE` | `date` | `date32[day]` |
| `TIMESTAMP` | `datetime64[ns]` | `timestamp[us]` |
| `TIMESTAMPTZ` | `TIMESTAMP WITH TIME ZONE` | `timestamp[us, tz=<Zone>]` |

注意 HUGEINT 在 Arrow 里不是 128 位整数（Arrow 没有 int128），DuckDB 写出来
是 `decimal128(38, 0)`；而 Duckula 的 dtype 名保持 `HUGEINT`，因为那是
DuckDB 的类型名，`Series` 的类型契约（§8.62）按它分派。

#### 5. `append-arrow`：按列名并批，先比列集合再插入

`Session.append-arrow(Str:D $table, Str:D $path, Bool :$native = True --> Int)`
把一批 Arrow 文件并进已有表，返回追加的行数。实现顺序是刻意的：

1. sandbox 会话直接拒（文件系统被整体切断）；
2. 先按 `duckdb_columns()` 查目标表，**表不存在就报错**——不先去解一个几百
   MB 的批；
3. 读进 `__duckula_append_N` 临时表（名字自增，`LEAVE` 里 `DROP TABLE
   IF EXISTS`）；
4. **严格比较列名集合**，不等就 die（消息带 `missing in file:` / `not in
   table:`）；
5. `INSERT INTO <目标> BY NAME SELECT * FROM <临时表>`。

第 4 步不能省：DuckDB 的 `INSERT ... BY NAME` 对**缺失列是静默填 NULL** 的
（实测 `insert into t by name select 1 as a` 得到 `(1, None)`）。一晚上跑一
百批，错的那批会变成一堆 NULL 混进表里，还查不出来源。

`LEAVE` 里比较表名的临时变量必须是"先声明空串、再赋值"的写法，并且守卫要
先 `.defined` 再 `.chars`——Rakudo 的 LEAVE 在方法退出时就会跑，死在"表不
存在"这一步时变量还是 Str 类型对象，直接 `.chars` 会打
`Use of uninitialized value`。

`read-arrow` 的签名（`Str:D $path, Str :$name, Bool :$native = True -->
Frame`）也一并冻结：不加新的位置参数，新能力走命名参数。

测试：`t/52-rakuish-boundary.rakutest` 44 项，全套 53 文件 **1860 项**（含 0.54.1 的 `version()`）。

---

### 8.64 Duckula::version()：下游做版本门槛的契约（v0.54.1，v1.0.1 收回命名空间）

问题：Rakuish 想知道"用户装的 Duckula 够不够新"，却没有一个能问的入口。
`Duckula.^ver` 返回 `Mu`——模块 HOW 不带 versioning；`Duckula::<$VERSION>` 能
读出当前版本号，但那是 WHO 查找，不是 API 契约，随时可能因为重构消失。于是
下游只能在代码里写死字符串，报错也只能说"需要 Duckula"，说不出"已装 X"。

做法：`unit module Duckula` 里加一个 sub，**不导出**。

```raku
our sub version(--> Version) { Version.new($VERSION) }
```

三条性质都是刻意的：

| 性质 | 为什么 |
|---|---|
| 返回 `Version` 而不是 `Str` | 下游可以直接 `>=` 比较，不用自己拆字符串（`Duckula::version() >= v0.54.0`） |
| 与 `$VERSION` 同源 | 只有一个版本事实，不会出现"函数说 A、META 说 B" |
| 不 `is export` | `version` 太通用；`use Duckula` 后注入裸 `version()` 会和 REPL / rakuish 的同名函数相互遮蔽（v1.0.1 修正） |

调用形态只有一种：`Duckula::version()`（完全限定）。**不能写 `Duckula.version`**
——那是方法调用，而 `unit module` 是包不是类，没有方法挂上去（实测
`No such method 'version' for invocant of type 'Duckula'`）。

`t/00-load.rakutest` 从 2 项扩到 7 项，其中最后一项直接把 `META6.json` 里声明的
版本与 `$VERSION` 对比——**两个版本文件漏改一个是本项目的经典事故**
（"装的还是老版本"）。这条断言让 drift 在测试阶段就暴露，而不是等用户来报。

测试：`t/00-load.rakutest` 7 项，全套 53 文件 **1860 项**。v1.0.1 去掉 `is export`
后又补了一条断言：`Duckula::EXPORT::DEFAULT` 里不能出现 `version`（现在 8 项）。

## 8.65 输入文件只扫一次：read-* 落临时表（v0.55.0，issue IKYJSY）

### 8.65.1 问题：Frame 的真相是 `relation-sql`，而它是"重新执行"的

`Session.read-csv` / `read-parquet` / `read-json` / `read-excel`（原生路径）返回的
Frame，`relation-sql` 里是一条**自包含的读文件语句**：

```sql
SELECT * FROM read_csv_auto('/data/orders.csv')
```

`rows` / `head` 之所以能出数，是因为 `Session.sql` 在构造时 `conn.query` 执行过它
一次。但那只是"看过一眼"——Frame 保存的不是数据，是 SQL 文本。于是：
`to-table`、`filter`、`with-column`、`GroupBy.agg` 任何 **派生查询**再执行
`relation-sql` 时，DuckDB 会把**文件从头再扫一遍**。

issue IKYJSY 量到的代价：148 MB / 83.7 万行 xlsx，`read-excel` 12.5 s，
紧接着 `.with-column(...).to-table(...)` 又 12.7 s；而先 `CREATE TABLE AS SELECT`
物化一次，后面的 cast + to-table 只要 0.2 s。**真正致命的是语义不一致**：

```raku
my $df = $d.read-csv('orders.csv');   # 读过一次，rows 可用
'orders.csv'.IO.rename('orders-old.csv');
$df.to-table('t');                    # IO Error: No files found that match the pattern
```

数据明明已经在内存里（`$df.rows` 还是 100 万行），派生查询却报文件不存在。

### 8.65.2 修法：读进来就落一张连接级 TEMP TABLE

选的是 issue 里的**方案①**：read-* 第一次执行时 `CREATE TEMP TABLE … AS <读文件 SQL>`，
返回的 Frame 指向**那张表**而不是文件。

```raku
# Session.rakumod
my Int $INPUT-SEQ = 0;
my %INPUT-NAMES;

sub input-fingerprint(Str:D $path --> Str) {
    my $io = $path.IO;
    $io.absolute ~ "\0" ~ $io.s ~ "\0" ~ $io.modified.Str;
}

sub input-table-name(Str:D $key --> Str) {
    %INPUT-NAMES{$key} //= ('__duckula_input_' ~ (++$INPUT-SEQ));
}

method !read-file(Str:D $key, Str:D $source-sql --> Duckula::Frame) {
    my Str $table = input-table-name($key);
    my $res = self.conn.query(
        'SELECT count(*) FROM duckdb_tables() WHERE table_name = ?', $table);
    my Int $exists = $res.arrays[0][0].Int;
    self.execute('CREATE TEMP TABLE ' ~ quote-ident($table) ~ ' AS ' ~ $source-sql)
        unless $exists;
    self.sql('SELECT * FROM ' ~ quote-ident($table));
}
```

读文件的 SQL 本身没变（还是绑定参数 + `render-bindings` 固化成自包含文本），
只是从"每次派生都执行它"变成"只执行一次，结果进表"。

| 选择 | 为什么 |
|---|---|
| 连接级 `TEMP TABLE`，不是 `TABLE` | 会话结束自动消失，不污染用户库；同名重读要复用，所以必须活到会话结束 |
| 指纹 = 绝对路径 + 字节数 + mtime | 同一文件重复读要复用到同一张表，否则临时表会随读的次数无限膨胀 |
| 表名按指纹派生并记在 `%INPUT-NAMES` | 表名固定便于排查（`__duckula_input_3`）；`//=` 保证同一指纹只分配一次 |
| `CREATE TABLE IF NOT EXISTS` 不用，改查 `duckdb_tables()` | DuckDB 的 `IF NOT EXISTS` 在"表存在但列不同"时仍然报错，显式查更可控 |

### 8.65.3 由此确定的行为（都是可观察的）

- `read-csv(...).relation-sql` 现在是 `SELECT * FROM "__duckula_input_1"`，
  **不含** `read_csv_auto`，也不含输入路径。
- 同一路径 + 同字节数 + 同 mtime 的第二次 `read-csv` → **同一张表**，临时表数不变。
- 文件被改写（size/mtime 变）→ 指纹变 → 新表；**旧 Frame 仍读到旧内容**，
  这正是"物化的快照语义"，和 `scan-*` 的"每次执行都读当前文件"形成对照。
- 文件被改名/删除后，已读到的 Frame 照常 `filter` / `to-table`——不再有
  `IO Error: No files found that match the pattern`。
- `scan-csv` / `scan-parquet` / `scan-json` / `scan-excel` **完全不变**：仍是惰性
  计划，`explain` 里仍能看到 `read_csv_auto`，一行不读、一张表不建。

代价写在明处：读进来的数据在**内存里多住一份**（临时表 + DuckDB 缓冲）。这正是
`scan-*` 存在的理由——只做一次转换（`scan-csv(...).collect.to-table(...)`）时，
惰性路径与物化路径都只扫一次，但惰性路径不会把数据留在内存。超大文件或内存紧时，
用 `scan-*` 或直接把库放在磁盘上（`$df.to-sql('t', :db<file.duckdb>)`）。

`read-excel` 的两条路径语义现在一致了：纯 Raku 兜底（`Duckula::ExcelRead`）
本来就先建临时表，原生路径这次也补齐（issue 里点出的"语义不一致"已消除）。

### 8.65.4 回归测试

`t/53-input-scan.rakutest`（18 项）覆盖：落表而非文件、重复读复用、
文件移走后 `to-table` 与 `filter` 仍成功、文件改写后新旧快照并存、
`read-parquet` / `read-json` 同路径、`scan-csv` 仍惰性且不建表。
另改了三处既有契约断言：`t/05`（relation-sql 形态 + 复用）、
`t/28`（JSON 同理）、`t/12`（`scan-csv` 与 `read-csv` 的对比改成按城市排序后比较——
分组行序本来就不保证，物化前后更不该依赖它）。

测试：`t/53-input-scan.rakutest` 18 项，全套 54 文件 **1880 项**。

---

## 8.66 边界与入口一致性（v0.56.0）

0.52.0 收的是"会算错数"的静默问题；这一版收的是"API 面缺一块或多吞一个参数"
的边角。共同原则没变：**能保语义就保，保不了就当场报错**，不留给用户一个
看起来成功、实际没生效的结果。

### 8.66.1 Expr 补常用方法

新增 `median`（聚合）、`abs`、`round(digits)`、`is-null`、`is-not-null`。
`abs` / `round` 继续传播 `is-aggregate` 与 `window`（`sum(x).abs` 仍是聚合，
`rank().round` 仍是窗口）；`is-null` / `is-not-null` 是行级谓词，只带列依赖。

一个 Raku 坑值得记：`%AGG-SUFFIX` 少了 `median` 键时，`$base_%AGG-SUFFIX{$fn}`
在**字符串插值**里拿到 `Nil`，表现不是 "undeclared"，而是
`Use of Nil in string context` 警告 + 结果仍然正确——很容易漏掉。新增聚合时必须
同时补 `%AGG-SUFFIX`。

### 8.66.2 LazyFrame 的"先 collect 再 lazy"桥

`elems` / `size` / `shape` / `dtypes` / `column` / `where` / `mask` / `map` /
`apply` / `applymap` 在 `LazyFrame` 上一律实现为 `self.collect.<op>.lazy`。
原因：计划树里只有 SQL 文本，没有物理类型；`where` 要按列类型决定
`TRY_CAST`，`map` 要逐值过 Raku，都必须先物化。注释与 ARCH 都把它标成
**物化点**，与纯计划算子（`filter` / `select` / `head`）区分开。

`column` 的返回类型**不能**写 `--> Duckula::Series`：`LazyFrame` 刻意不
`use Duckula::Series`（前向引用），写了会让 resolver 在编译期崩成
`Cannot unbox a type object (Nil) to a str`，而不是正常的 "undeclared"。

### 8.66.3 Series.ewm 接受 Rat

`ewm` 的 `:alpha` / `:halflife` 从 `Num` 改成 `Real`：`ewm(:alpha(1/2))` 的
`0.5` 是 Rat，`Num` 签名会报 `Type check failed ... expected Num but got Rat`。
内部仍归一成 `Num` 递推。

### 8.66.4 入口拒绝未知命名参数

Raku 的 **method 会静默忽略未知命名参数**——即使签名里没有 `*@` slurpy，
`$df.select('a', :bogus(1))` 也照样成功（sub 才会报 `Unexpected named
argument`）。所以 0.52.0 之后新加的入口必须显式 `*%extra` + `reject-named`：
0.56.0 补齐了 `read-csv` / `read-parquet` / `read-json` / `scan-json` /
`read-excel` / `scan-excel` / `describe-excel` / `read-arrow` /
`describe-arrow` / `scan-csv` / `scan-parquet` / `read-sql`，以及
`LazyFrame` 的 `where` / `mask` / `map` / `apply` / `applymap`。
`reject-named` 在 `Duckula::Clean` 里，消息形如
`read-excel: unknown named argument(s): bogus`，且在**文件访问之前**触发。

### 8.66.5 投影保列序

`fill-nulls` 与 `with-column` 以前都用 `SELECT * EXCLUDE (cols), expr`：
被处理的列会被补到末尾，`(a,b,c)` 填 `b` 得到 `(a,c,b)`，之后再按位置取列
就全错。现在改成按 `self.names` 逐列拼显式投影，被覆盖/被填的列留在原位。
窗口表达式仍在末尾追加私有行号列、外层再 `EXCLUDE` 掉。

### 8.66.6 iloc：重复下标与越界

- 重复下标：谓词写法 `q = 2 OR q = 2` 天然去重，所以检测到重复时改走
  `VALUES (i, pos)` 位置表 JOIN `row_number()`。注意位置是 **0 基**而
  `row_number()` 是 **1 基**：`rn = CASE WHEN i < 0 THEN n + i + 1 ELSE i + 1 END`。
  第一版漏了 `+1`，`iloc([2,2])` 取到的是第 2 行（下标 1），回归测试当场抓住。
- 越界：`Frame.iloc` / `LazyFrame.iloc` 先按总行数校验并 die
  `iloc: position N is out of bounds for M rows`。两个例外：
  - 空表保持旧契约返回空（`t/23` 明确断言 `head(0).iloc(-1)` 为空）；
  - 复用已标记的行号列（`with-row-index` 之后 `filter`，再 `iloc(3, name=>'rn')`）
    时 `:name` 选的是**行号值**，不是位置，不做位置校验——否则 `filter` 后
    按原行号取回会误报越界。

### 8.66.7 统计只收数值列

`cov` / `corr` / `skew` / `kurt` 以前把 VARCHAR 列直接塞进
`covar_samp/corr/skewness/kurtosis`，DuckDB 抛一长串
`Binder Error: No function matches ...`，看不出哪一列的问题。现在
`Stats.require-numeric` 先按 `Frame.dtypes` / `LazyFrame.schema` 校验，
报 `covar_samp needs numeric columns, got 'name' (VARCHAR); pass :columns to
pick the numeric ones`。`require-numeric` 同时接受类型名字符串与
`Duckula::Dtype`。

### 8.66.8 sql-literal 的类型收口

`Instant` / `Duration` / `Blob` 显式 die，并给替代方案：

- `Instant.Str` 是 `Instant:1700000037`，拼进 SQL 是非法记号 → 先转 `DateTime`
  或用数值 epoch；
- `Duration` 会被当裸数字，单位只有调用方知道；
- `Blob` 落进 Positional 分支变成 `[1, 2, 3]`（LIST），不是 BLOB → 用十六进制
  字符串或 VARCHAR 参数。

### 8.66.9 duckula() 默认会话

`duckula()` 以前只做 `$default //= Session.new`，`close` 之后仍返回已关闭对象
（之后所有查询报 `session is closed`）。现在 `!$default.defined || $default.closed`
就重建。

### 8.66.10 记录但不修

- `to-json` 写 0 行得到 `[\n\t\n]`，`read-json` 回读列名是 `("json",)`——
  JSON 空文件没有 schema，无法无损恢复，属格式限制（写侧没有可写的列信息）。
- `LazyFrame` 的 `where` / `mask` 等以物化换正确性：需要纯计划路径时用
  `filter`。

### 8.66.11 回归测试

`t/54-v0560-hardening.rakutest` 35 项：Expr 五个方法、ewm Rat、
LazyFrame 十个方法与未知命名拒绝、`read-excel` 拒绝未知命名、
fill-nulls / with-column 列序、iloc 重复与越界、空表契约、cov/corr 报错与
`:columns`、sql-literal 三类拒绝、`duckula()` 重建。全套 55 文件 **1915 项**。

---


## 8.67 字符串裁剪、拼接与主键助手（v0.57.0）

用 Duckula 复刻一个真实医保结算脚本时，统计与窗口算子都够用，卡住的全是"字符串
上的小动作"：去空格、按分隔符拼 key、给每行一个主键。这些在 pandas/Polars 里是
一行，在 Duckula 里当时只能退回 `sql-expr`，等于把列白名单与标志传播自己重做一遍。
0.57.0 把它们收进 Expr 与 helpers。

### 8.67.1 trim 家族

`trim` / `ltrim` / `rtrim` 都走私有 `!str-trim(Str:D $fn, *@chars)`：

```raku
method trim(*@chars --> Duckula::Expr) { self!str-trim('trim',  |@chars) }
method ltrim(*@chars --> Duckula::Expr) { self!str-trim('ltrim', |@chars) }
method rtrim(*@chars --> Duckula::Expr) { self!str-trim('rtrim', |@chars) }
```

语义对齐 DuckDB：`trim(x)` 只去**空格**（Tab / 换行保留，与 `$s.str.strip` 的
Unicode 空白不同）；`trim(x, '_ ')` 按字符集去。字符集参数收成**一个**字面量：

```raku
my Str $chars = @flat.map(*.Str).join;
my Str $extra = $chars.chars ?? ', ' ~ sql-literal($chars) !! '';
```

所以 `trim('_', ' ')` 与 `trim('_ ')` 等价，都是 `trim("code", '_ ')`；空字符集
不生成第二参数（`trim('')` 就是 `trim(x)`），避免 DuckDB 报空字符集错误。
单个 Positional 会先展平，`trim(('_', '.'))` 也能用。

### 8.67.2 为什么不叫 `cat`

需求里写的是"字符串连接运算符（或 cat 算子）"，但 `Series.cat` 已经是 Categorical
访问器（`$s.cat.codes` 那套）。同名会给 `col('a').cat(...)` 与 `$s.cat` 制造
"同名不同物"，读者没法从名字判断拿不拿得到 Frame。因此：

- 方法形态 `Expr.str-cat(*@others, :$sep)`；
- 函数形态 `concat-str(*@parts, :$sep)`，与 DuckDB 的 `concat` 同名同义。

两者互相转发（`str-cat` 就是 `concat-str(self, ...)`），语义完全一致。

### 8.67.3 concat-str 的 NULL 语义

直接落到 DuckDB 原生函数，不自己造 `IS NULL` 规则：

| 参数 | SQL | `('a', NULL, 'b')` |
|---|---|---|
| 无分隔符 | `concat(...)` | `'ab'` |
| 有分隔符 | `concat_ws(<sep>, ...)` | `'a/b'` |

`concat_ws` 只在**非 NULL 段之间**插分隔符，所以 `concat-str('a', NULL, 'b', :sep('/'))`
不会出现 `a//b` 或 `a/` 这种尾巴。要保留 NULL 语义的自己 `case-when`。

零参数直接 die（`concat-str() needs at least one argument`），不静默返回 `''`。

### 8.67.4 列依赖与标志传播

`concat-str` 逐个 `coerce` 参数（非 Expr 变 `lit`），把每段的 `columns` 并起来，
`is-aggregate` / `window` 用 `||` 合并——这样 `agg(concat-str(col('city').max))`
仍被认成聚合，`with-column(concat-str(col('v').rank...))` 仍会锚行序。列白名单也
照旧生效：拼一个不存在的列会在建算子时就 die，而不是等 DuckDB 报错。

`uuid` / `uuid-v7` 是纯函数节点（`sql => 'uuid()'` / `'uuidv7()'`，label 都是
`uuid`，无列依赖）。**它们是 volatile 的**：DuckDB 每次执行都重新生成，所以
`with-column(uuid())` 的结果不物化就不能多次读。文档里写明"要多次读同一批主键
就先 `to-table`"。

### 8.67.5 is-null / is-not-null 的标志传播

0.56.0 加这两个方法时只带了 `columns`，漏了 `is-aggregate` 与 `window`。
后果是 `agg(col('v').sum.is-null)` 被 `agg` 当成非聚合拒掉，`with-column` 里
`col('v').rank.is-not-null` 也不锚行序（报"窗口表达式需要锚定"）。0.57.0 改成
透传两个标志位，与 `abs` / `round` 的做法一致。`round(digits)` 本身在 0.56.0
已有，这一版没有改它。

### 8.67.6 回归测试

`t/55-v0570-string-helpers.rakutest` 30 项：trim 三兄弟的值与渲染、字符集/列表/
空集/Tab 语义、concat-str 的 NULL 与两种渲染、位置化列表、零参 die、str-cat 等价、
uuid 唯一性与重生成、v4/v7 形态、is-null 两个标志、列白名单、`Duckula::version()` 门槛。
全套 56 文件 **1945 项**全绿。

COOKBOOK 的 §10.5 补了 trim，新增 §10.7 讲拼接与主键；`tools/check-cookbook.raku`
从 87 块涨到 88 块，全绿。

## 8.68 Raku 原生集合算子：SetOps（v0.58.0 / v0.59.0）

### 8.68.1 为什么是独立可选层

核心 API 面向 pandas / Polars 用户，不该被 Raku 特有的符号绑架。`Duckula::SetOps`
只在 `use Duckula::SetOps` 时导出 `∈` / `∉` / `∪` / `⊎` / `∩` / `∖` / `⊍`，不
`use` 就完全不存在。模块本身不 `use` 进 `Duckula`，也不改任何现有方法签名。

### 8.68.2 表达式层：`∈` / `∉`

`col('a') ∈ (1, 3)` 编译成 SQL，不经过 Raku 侧集合运算：

```sql
coalesce(("a") IN (1, 3), false)
```

RHS 摊平规则：`Range` / `List` / `Array` / `Seq` 取元素，`Set` / `SetHash` /
`Bag` / `BagHash` / `Mix` / `MixHash` 取 `keys`，其他标量包成单元素列表；值一律走
`sql-literal`（字符串转义、日期字面量、NULL 处理都在那里）。

NULL 语义按 pandas `isin`，不是 SQL 的 `IN`：

| 写法 | SQL | 说明 |
|---|---|---|
| `∈ (1, 3)` | `coalesce(x IN (1,3), false)` | 列里的 NULL 得 false |
| `∈ (1, NULL)` | `... OR x IS NULL` | RHS 有 NULL 时，列的 NULL 也算命中 |
| `∈ ()` | `false` | 空集合恒 false |
| `∉ ...` | `NOT (<上面的表达式>)` | 完全取反：NULL 行不会因三值逻辑被吞 |

`∉` 不能直接生成 `NOT IN`：`x NOT IN (1, NULL)` 对任何非 1 的行都是 NULL，会把
整行静默过滤掉。

RHS 是 `Series` 时走子查询：

```sql
("a" IS NULL AND EXISTS (SELECT 1 FROM (<rel>) AS __duckula_set_null WHERE "a" IS NULL))
OR coalesce("a" IN (SELECT "a" FROM (<rel>) AS __duckula_set), false)
```

这样"外层 NULL、子查询也有 NULL"算命中，"子查询没有 NULL"时外层 NULL 算不在——
与列表 RHS 的规则一致。

**为什么按 RHS 的具体类拆成十几个 `multi`**：Rakudo 的 multi 派发不认为 role 之间
更具体（`Positional` 与 `Iterable` 会被判为同等具体），只写 `(Expr, Positional)`
会在 `col('x') ∈ (1..3)` 上抛 `X::Multi::Ambiguous`（核心 `∈` 已有
`(Any, Iterable)` / `(Any, QuantHash)` 等候选）。所以每个 RHS 具体类
（`Range` / `List` / `Array` / `Seq` / `Set` / `SetHash` / `Bag` / `BagHash` /
`Mix` / `MixHash` / `Map` / `Series`）各一个 `multi`，再留一个 `Any` 兜底。
自定义 `Iterable` 子类仍可能与核心候选撞车，这属于已知边界。

优先级也要注意：Raku 里 `∈` 与 `==` 的绑定关系不直观（`2 ∈ (1,2) == True`
不会按"先算 ∈ 再比较"理解），混写时**必须加括号**。

### 8.68.3 表层：`∪` / `⊎` / `∩` / `∖` / `⊍`

四个算子先做两项检查：同一个 `Session`、列名**集合**一致（顺序不要求一致，
结果按左表顺序投影）。然后各自拼：

```sql
SELECT <左表列> FROM (<左 relation>) AS __duckula_set
UNION | UNION ALL | INTERSECT | EXCEPT
SELECT <左表列> FROM (<右 relation>) AS __duckula_set
```

| 算子 | SQL | 语义 |
|---|---|---|
| `∪` | `UNION` | Set union：去重 |
| `⊎` | `UNION ALL` | Bag union：保留重复（等价 `concat`） |
| `∩` | `INTERSECT` | 交集 |
| `∖` | `EXCEPT` | 差集（左减右） |
| `⊍` | `(A ∖ B) ∪ (B ∖ A)` | 对称差 |

这些是**集合语义**：去重、不保证行序（SQL 不保证）、index 不参与；列类型交给
DuckDB 隐式转换，不静默改名或改顺序。要保输入顺序和重复请显式用 `⊎` 再自己排序。

### 8.68.4 回归测试

`t/56-setops.rakutest` 40 项（v0.59.0 起）：列表 / Range / Set / 字符串 / Series RHS、NULL 的
四种组合、空集合、链式过滤、`∈` 生成的 SQL 形态、`∪` / `⊎` / `∩` / `∖` / `⊍`
的行与去重、列序、空表、列名不一致与跨会话报错、以及 `⊆` / `⊂` / `⊇` / `⊃` /
`⊄` / `⊅` 的包含判断。

### 8.68.5 表级包含判断：`⊆` / `⊂` / `⊇` / `⊃` / `⊄` / `⊅`（v0.59.0）

前五个表算子的返回值是 Frame，包含判断的返回值是 **Bool**（Raku 的集合包含本身
就是布尔判断，没有"结果 Frame"可言）。实现仍然是 SQL 集合运算，不在 Raku 侧
物化：

```sql
-- A ⊆ B：A 减 B 为空
SELECT NOT EXISTS (
    SELECT 1 FROM (SELECT <左表列> FROM (<A>) EXCEPT SELECT <左表列> FROM (<B>))
) AS ok

-- A ⊂ B：A ⊆ B 且 B 减 A 非空（真包含 = 包含且不相等）
SELECT (NOT EXISTS (... A EXCEPT B ...)) AND (EXISTS (... B EXCEPT A ...)) AS ok
```

`⊇` / `⊃` 是交换左右后的 `⊆` / `⊂`；`⊄` / `⊅` 分别是 `⊆` / `⊇` 的取反。
六者都复用 8.68.3 的两项检查（同一个 Session、列名集合一致），报错信息与表算子
一致。

语义上完全是集合语义，与 `∩` / `∖` 同源：

| 情形 | `⊆` | `⊂` |
|---|---|---|
| 相等集合 | 真 | 假 |
| 左空表 | 真 | 右非空时真 |
| 右空表、左非空 | 假 | 假 |
| 重复行 | 不影响（先去重） | 不影响 |
| NULL 行 | 与 NULL 相等（`EXCEPT` 的语义） | 同左 |

代价：一次判断执行一条 `SELECT ... AS ok`，`EXISTS` 拿到第一行就短路，不会把
差集整体物化；但这个查询仍然经过 `Session.sql` 建 Frame 再取首格，所以结果
会被求值一次（与 `Frame.elems` 同性质）。

注意 `.⊆(...)` 这种**方法调用写法不合法**（`Malformed postfix call`），必须用
中缀或 `&infix:<⊆>($a, $b)` 形式。核心的 `⊆` 实际是 `<=` 的别名（候选很多），
Frame 版本因为两个参数都更具体而胜出；不要给 `Duckula::Frame` 实现 `Iterable`
之类的 role，否则会重新引入多候选歧义（同 8.68.2）。

## 8.69 with-columns 合并投影（v0.59.1）

`with-columns` 的 API 语义是"按顺序加列，后一个表达式能看到前一个刚加的列"。
0.52 之前的实现是惰性循环：`$f = $f.with-column($e)`，每列套一层 Project
（eager）或一层计划节点（lazy），渲染出的 SQL 是**嵌套**的：

```sql
SELECT a, v, __e1 AS b, __e2 AS w
FROM (SELECT a, v, (a + 1) AS __e1, (v * 2) AS __e2 FROM ...)
```

代价是平方级：每层子查询都要重算内层所有表达式。实测 eager N=120 列时
build **5.659 s**、SQL 56054 字符、**120 个 SELECT**；N=800 直接挂（>5 分钟）。
lazy 同样：N=120 build 2.728 s。

修法：把**互不依赖**的表达式合成一层。判断放在批次累加处（eager/lazy 各一份）：

```raku
my Bool $safe = @batch.elems == 0
    || ($cols ⊆ $visible
        && ($cols ∩ $added).elems == 0
        && ($cols ∩ $overwritten).elems == 0
        && $n ∉ $added
        && $n ∉ $overwritten);
```

- `$cols ⊆ $visible`：表达式只引用批开始前就存在的列；
- `$cols ∩ $added`：不引用本批刚新增的列；
- `$cols ∩ $overwritten`：不引用本批刚覆盖的列（覆盖后的值才是语义上的值）；
- `$n ∉ $added/$overwritten`：本批内不重复定义同一个别名（否则语义是"后者覆盖
  前者"，合并会撞别名）。

不安全就 flush 一批（`!merge-with-columns($f, @batch)`）重开。所以
`(v*2).alias(w), (w+1).alias(x)` 仍是两层，而 `(a+1).alias(b), (v*2).alias(w)`
是一层 —— **语义不变，层数才变**。

合并后的 SELECT（eager）：按 `names` 顺序生成显式投影，覆盖列留在原位
（这与 `with-column` 单列覆盖一致，不能退化成 `* EXCLUDE`）；有窗口表达式时
末尾加 `__duckula_ord` 再外层 `EXCLUDE` + `ORDER BY`。lazy 则生成一个
`plan-project`：无窗口用 `('* EXCLUDE (...)', |@items)`，有窗口用
`anchored => True` + `anchor => $rn`。

效果：eager N=120 build **0.017 s**、SQL 2615 字符、**1 个 SELECT**，执行
0.051 s；lazy N=120 build 0.013 s、collect 0.1 s。N=800 不再挂。

没做成 `:together` 开关：默认就要快，而"语义可能变慢"的用户用的是
`with-column` 逐列写；同一个 `with-columns` 上再分快慢两套语义，只会让
文档和测试都翻倍。

回归：`t/57-with-columns.rakutest` 12 项（独立表达式/依赖断开/覆盖后引用/
覆盖保序/裸聚合/窗口行序/lazy 一致/两个错误路径）。

## 8.70 多键透视与 melt 别名（v0.60.0）

`pivot` / `pivot-table` 原先把 `:on` / `:columns` 限死成单列（签名是 `Str:D`），
pandas 的 `pivot_table(index=..., columns=[...], values=...)` 这种多键透视只能先
手工拼一个复合键列。0.60.0 把键放宽成列表，命名规则固定下来：

- 键值拼平：多键的每个键值按 `_` 连接，如 `quarter=q1, city=BJ` → `q1_BJ`；
- 值列在前：有多个值列时 `<值列>_<拼平的键>`，如 `amount_q1_BJ`；只有一个值列
  时省略值列前缀（保持旧行为 `<键>` / `<值列>_<键>`）；
- NULL 键打成字面 `NULL`（只有 `:keep-nulls` 时才出现），谓词用 `IS NULL`；
- 拼平后撞名（`('q1','a_b')` 与 `('q1_a','b')` 都成 `q1_a_b`）由 `add-name`
  加 `_2` 后缀，与原有重名规则一致。

实现上把「取键」抽成 `pivot-key-tuples`（返回 List of Array），旧的单键
`pivot-keys` 变成它的一层包装（`crosstab` 与单键 `pivot` 继续用它）。
`pivot-sql` / `pivot-table-sql` 的 `@on` 改收列表，谓词由每一对（键列、键值）
拼成 `"k1" = 'a' AND "k2" IS NULL`，再交给 `pivot-item`。

`melt` 是 `unpivot` 的 pandas 命名别名：位置参数 `@on` 等价 `:value-vars`，
`:id-vars` 等价 `:index`，另有 `:var-name` / `:value-name`；`melt` 默认
`keep-nulls => True`（pandas 行为），与 `unpivot` 共用同一份 `unpivot-sql`。
两份实现都在 `Frame` 与 `LazyFrame` 上各一套，语义一致。

回归：`t/58-pivot-melt.rakutest` 21 项（melt 两种命名/NULL、单键回归、双键
单值与多值、NULL 键、拼平撞名、pivot-table 多键多值 + fill-value、lazy 一致、
三个错误路径）。

#### 0.60.1：两处入口毛刺（发正式版前的收口）

- 缺文件的 `read-csv` / `read-parquet` / `read-json` 以前会在
  `input-fingerprint` 里碰 `.s`，抛 Raku 内部错
  `Failed to find ... while trying to do '.s'`；现在先判 `$io.f`，
  报 `no such file '<path>'`（`Duckula::X::Frame`）。
- `to-excel(:sheet<...>)` 超过 31 字符以前静默截断，随后用原名
  `read-excel` 反而报 `no sheet named`；现在写入前直接报
  `sheet name ... is N characters; Excel allows at most 31`。
  回归加在 `t/49`（4 项）与 `t/31`（1 项）。

1.0.0 只改版本号、补 `CHANGELOG.md` 并冻结公共 API，行为与 0.60.1 相同。

## 8.71 SQLite 直读直写：Duckula::SQLite（v1.1.0 起，v2.0.0 修正边界）

`Duckula::SqlDb` 的 `ATTACH` 不带 TYPE，只认 `.duckdb`；SQLite 需要
`INSTALL sqlite` / `LOAD sqlite`，再 `ATTACH 'x.db' AS s (TYPE SQLITE[, READ_ONLY])`。
新模块 `Duckula::SQLite` 把这三步收进来，Session / Frame / LazyFrame 各加一层入口：

| 入口 | 作用 |
|---|---|
| `read-sqlite-table` / `scan-sqlite-table` | 挂载 + `SELECT * FROM <alias>.<table>`（eager / lazy） |
| `read-sqlite` | 挂载 + 任意只读 SQL，值照旧走绑定参数 |
| `to-sqlite` | 可写挂载 + `write-sqlite-table`，`if_exists` 三态 |
| `attach-sqlite` / `detach-sqlite` | 手动管理别名，默认 `duckula_sqlite` |

安全模型与 §8.29 一致：路径 `sql-literal`、别名/表名 `quote-ident`、
`if_exists` 白名单、沙箱会话拒绝 `ATTACH`/`LOAD`。扩展首次 `INSTALL`
需要联网；`:install(False)` 只尝试 `LOAD`。

行为约束：同一别名同路径幂等；读请求可复用写挂载，同一别名下写请求会自动
`DETACH` 后以可写模式重挂（DuckDB 不允许同别名换模式）。同一文件换别名会被
拒绝，避免 SQLite 层开第二个句柄。`append` 指向不存在的文件会在挂载前报错，
不留下空库。

类型边界：SQLite 没有 `LIST` / `STRUCT` / `MAP` / `UNION` / `ARRAY`，写入前
`DESCRIBE` 源查询并直接拒绝这些列，要求调用方先转 JSON/VARCHAR；`DECIMAL`
等标量按 SQLite 动态类型落成 `VARCHAR`。

回归：`t/59-sqlite.rakutest` 45 项（Windows）/49 项（Linux）。

## 8.72 造表与特征工程（v2.4.0）

> 代码：`lib/Duckula/Feature.rakumod`（纯 SQL 构件层）、`Frame` / `LazyFrame`
> / `Session` / `Series` 的对应方法。回归：`t/51-v240-features.rakutest` 55 项。

这一批 API 对应 pandas 的 `DataFrame(...)` / `get_dummies` / `cut` / `qcut` /
`interpolate` / `assign` / `T` / `nunique` / `to_markdown` / `factorize`。
共同设计原则：**能变成一条 SQL 的就不在 Raku 里算**，且 eager 与 lazy 共用
同一批 SQL 构件。

### 8.72.1 为什么单独一层 `Duckula::Feature`

`Feature.rakumod` 只 import `Duckula::SQL` / `Duckula::Clean` / `Duckula::Dtype`，
**不引用 `Duckula::Frame` 类型**。原因是一次真实的 Rakudo 编译事故：
在 `LazyFrame` 里把返回类型标注成 `--> Duckula::Frame`，而 `LazyFrame` 刻意
不 `use Duckula::Frame`（循环依赖），Rakudo 2026.11 的 resolver 不报「未声明
类型」，而是崩在 `walk-scopes`，只给 `Cannot unbox a type object (Nil)`，没有
行号。纯字符串层从根上避开这类跨模块前向引用。

构件清单：`values-sql`（从 Raku 值造 `VALUES`，逐格 `CAST`）、`dummy-items`、
`cut-cases`、`equal-width-edges`、`qcut-edges`、`interp-expr`、`infer-type`。
它们都返回 SQL 片段，由 `Frame` 包成 `derived`，由 `LazyFrame` 包成
`plan-project`（确需数据时先 `!rendered-src` 把计划渲染成 SQL）。

### 8.72.2 从 Raku 值造表

`Session.frame` 用 `values-sql` 生成 `SELECT CAST(...) AS ... FROM (VALUES ...)`：

- 列类型按「第一个非空值」推断（`infer-type`）：Bool → `BOOLEAN`、Int →
  `BIGINT`、Rat/Num → `DOUBLE`、Date/DateTime → `DATE`/`TIMESTAMP`，其余
  `VARCHAR`；`:types` 可逐列覆盖（接受 `:types(a => 'INTEGER')` 与
  `:types{a => 'INTEGER'}` 两种写法）；
- 每格显式 `CAST`：DuckDB 对 `VALUES` 的类型推断按行合并，一行 `1` 一行
  `'x'` 会直接报错，显式 cast 把错误定位到具体那一格；
- 空行数据用 `WHERE 1 = 0` 造带类型的空表；
- **Raku 的数组字面量不嵌套**：`[[1,'x'],[2,'y']]` 实际是 4 个标量。当元素
  数能被列数整除时自动 `rotor`；否则报
  `frame: N values for M columns; rows must be a list of rows`，不猜。

### 8.72.3 分箱的两个语义决定

1. **等宽分箱第一箱强制左闭**（`:bins` 为 Int 时忽略 `:include-lowest`）。
   分箱边是 `min + k*(max-min)/n`，若按 `(lo, hi]` 约定，最小值恰好落在
   第一箱左端之外，`cut(:bins(4))` 会悄悄丢一行 —— pandas 用「左边界再减
   0.1%」绕开，我们直接让第一箱左闭。
2. **`qcut` 分位点重合时报错**。`quantile_cont` 在重复值多的列上会返回重复
   边界；静默去重会让调用方以为切了 `q` 箱，实际只有两三箱。按 pandas 的
   `Bin edges must be unique` 口径直接报错。

NULL 值不进任何箱（结果为 NULL），与 SQL 的 `CASE` 语义一致。

### 8.72.4 插值：两个方向各一次窗口

`interp-expr` 用 4 个窗口函数求「左右锚点」：

```
pv = last_value(c  IGNORE NULLS) OVER (ORDER BY pos ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
pi = last_value(CASE WHEN c IS NOT NULL THEN pos END IGNORE NULLS) OVER (同前)
nv = first_value(c  IGNORE NULLS) OVER (ORDER BY pos ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING)
ni = first_value(CASE WHEN c IS NOT NULL THEN pos END IGNORE NULLS) OVER (同前)
```

结果 `pv + (nv - pv) * (pos - pi) / (ni - pi)`。关键点：

- `IGNORE NULLS` 是 DuckDB 的窗口修饰符，`last_value` / `first_value` 都支持
  （`t/51` 有一项专门验证它没退化成普通 last/first）；
- 同一行不会既是 `pi` 又是 `ni`，分母不为 0；
- 前导 / 尾随 NULL 没有单侧锚点 → `pi IS NULL OR ni IS NULL` → NULL，
  也就是 **pandas 默认的 `limit_direction='forward'`**（只补中间空洞）；
- 结果 `::DOUBLE`，整数列插完变浮点（pandas 同样会升类型）；
- 行序用 `row_number() OVER (ORDER BY order-by)` 显式物化，或
  `row_number() OVER ()` 取当前行序 —— 避免依赖 DuckDB 的物理顺序。

### 8.72.5 `transpose` 的边界

转置在 SQL 里是「把列名与行值互换」，列数变成行数，行数变成列数。实现：
先物化前 `max-rows` 行（默认 1000），每列一个 `VALUES` 子查询拼成
`UNION ALL`，首列 `index` 装原列名，其余列名是 `0..n-1`，所有值统一
转 `VARCHAR`（一行里原本可能既有数字又有字符串）。

默认上限 1000 行：转置是唯一一个「行数直接变成列宽」的算子，10 万行的表
转出来就是 10 万列，DuckDB 会先崩。超限报错并提示先 `head(n)`。

### 8.72.6 `assign` 的参数形态

`assign(c => 7)` 在 Raku 里 `c => 7` 是**具名参数**，会被 `*%extra` 吃掉，
所以签名是 `multi method assign(*@pairs, *%named)`，把 `%named.kv` 也当列；
这样 `assign(c => 7)` 与 `assign(('c' => 7))` 都能用（对应 pandas 的
`df.assign(**kwargs)`）。值支持三种：

- 标量：`sql-literal` 成常量列；
- `Duckula::Expr`：直接 `.alias($name)` 进 `with-columns`；
- `Callable`：`$v(self)` 拿到整帧，返回值再按前两种处理（pandas 的
  `lambda df: ...` 习惯）。

同名即覆盖（`with-columns` 的既有语义）。

### 8.72.7 `factorize` 为什么在 Raku 侧算

DuckDB 的 `dense_rank()` 能给 1 起的编号，但**拿不到「首现顺序」**（没有
rowid），而 pandas 的 `factorize` 默认就是首现顺序。所以 `codes` 在 Raku
侧一遍扫描得到：`uniques` 按首现入表，`codes` 用哈希查。1M 行的
`to-list` 本来就慢（§8.62），这个 API 的适用场景是中小表；`:sort` 时先
`sort` uniques 再重映射。

### 8.72.8 回归与文档

`t/51-v240-features.rakutest` 55 项，eager / lazy 每条主路径都比对一次；
错误路径（未知列、非数值列、列名撞车、超行数上限、不可整除的行数据）各有
断言。COOKBOOK 新增 §15（6 个可执行示例，`tools/check-cookbook.raku`
覆盖到 98 块）；差距审计见 `docs/GAP-ANALYSIS.md`。

## 9. SQL 入口与混合查询

> 现状（v0.3.0）：9.1–9.4 已全部落地，见 `lib/Duckula/Session.rakumod`（`duckula.sql` /
> `Frame.sql` / 视图管理）、`lib/Duckula/Frame.rakumod`、`Duckula::SQL` 里的
> `replace-bare-ident` 与 `render-bindings`。回归测试 `t/03-placeholder.rakutest`（25 项）
> 与 `t/04-sql-entry.rakutest`（29 项）全绿。9.6 的 LazyFrame 版本仍待实现。

### 9.1 结论：不需要 SQL 解析器

DuckDB 自带完整的 ANSI SQL 解析器与优化器。Duckula 要做的所有 SQL 互操作，都能用
「字符串拼装 + 临时视图」完成，**Raku 侧不解析 SQL 语法**。

需要解析器的只有一种情况：把 SQL 文本反解成 DataFrame 计划节点（SQL → AST → 算子）。
这条路不建议走——收益为零（DuckDB 已经会优化），成本极高（要自建并维护一个 ANSI 方言
子集，还要跟着 DuckDB 的语法扩展跑）。Raku 生态现有的 `SQL::Abstract` / `SQL::Builder`
都是「数据结构 → SQL」的**生成器**，没有成熟的 SQL **文本解析器**，也印证了这件事不值得做。

### 9.2 四种入口

| 场景 | 写法 | 实现 |
|---|---|---|
| 纯 SQL | `duckula.sql("select ...")` | 直接 `conn.query`，结果包成 Frame |
| Frame 上跑 SQL | `$df.sql("... from self ...")` | Frame 落成 TEMP VIEW，`self` 替换为视图名 |
| SQL 片段作表达式 | `sql-expr("amount * 1.1")` | 片段嵌进 `SELECT ..., <frag> AS alias` |
| SQL 结果接回 API | `duckula.sql("...").group-by(...)` | 返回的 Frame 带 relation-sql，可继续拼 |

前两种已实现（v0.3.0）：

```raku
use Duckula;

my $d  = duckula;                                  # 默认会话；隔离用 Duckula::Session.new
my $f  = $d.sql('select * from t where city = ?', $city);   # 纯 SQL，值走绑定
my $g  = $f.sql('select city, count(*) as n from self group by city');
```

**参数只支持位置形式 `?`。** 命名参数（`$name`）不接：`relation-sql` 要能被固化成一
条自包含的 SQL 塞进临时视图，而位置顺序是确定的，命名参数不是。需要命名参数时，
在 Raku 侧用变量名对齐位置即可。

`Session` 的三个开关：`:conn`（复用外部连接）、`:sandbox`（切断文件/网络，见 9.5.5）、
`:strict`（默认 True；设 False 等于每条 SQL 都带 `:unsafe`）。

### 9.3 `self` 绑定：用临时视图，不用子查询

不能把 `self` 替换成 `(SELECT ...) AS __self`，两个硬伤：

- 标准 SQL 要求 FROM 子查询带别名，`self.col` 会变成 `(SELECT ...) AS __self.col`，语法错误；
- `self` 出现两次（自连接）时子查询会被重复计算。

临时视图没有这两个问题：

```sql
CREATE OR REPLACE TEMP VIEW __duckula_1 AS <frame 的 relation-sql>;
-- 用户写:  select city, sum(amount) from self group by city
-- 替换后:  select city, sum(amount) from __duckula_1 group by city
```

已在本机 DuckDB 上验证（2026-11-19），四种情形全通：

| 情形 | 结果 |
|---|---|
| `FROM __duckula_1` 普通引用 | ✓ |
| `__duckula_1.city` 限定列 | ✓ |
| 同视图自连接（引用两次） | ✓ |
| `duckdb_views()` 可见 | ✓ |

生命周期：TEMP VIEW 是**连接级**的，连接关闭自动消失；Frame 用单调计数器
`__duckula_N` 命名避免撞名；`CREATE OR REPLACE` 保证重入安全。

### 9.4 占位符替换必须字符串感知

**不能** `$sql.subst('self', $view)`。会误伤五类内容：

| 要跳过的 | 示例 |
|---|---|
| 字符串字面量 | `'self'`、`'it''s self'` |
| 双引号标识符 | `"self"`（这是列名，不该换） |
| 行注释 | `-- self` |
| 块注释 | `/* self */` |
| 美元引用 | `$$ self $$` |

需要的是几十行的扫描器：逐字符走，遇到 `'` / `"` / `--` / `/*` / `$$` 就进入跳过模式，
只在裸标识符位置替换。写法与 Rakuish 的 `expand-backticks` 同构（同样是字符串感知扫描），
可直接借鉴那一套状态机。**这是词法扫描，不是解析器**——它不关心 SQL 语法结构。

实现（v0.3.0）：`Duckula::SQL::replace-bare-ident($sql, 'self', $view)`，复用 `code-mask`
的扫描结果，只在 `mask` 全为 True 的区间内匹配。三条边界规则：

| 规则 | 目的 |
|---|---|
| 前一字符不能是标识符字符，也不能是 `.` | `myself`、`t.self`（限定的列名）不动 |
| 后一字符不能是标识符字符 | `selfish`、`self_1` 不动 |
| 大小写不敏感 | SQL 标识符本就不区分，`SELF` 与 `self` 等价 |

后一条规则放宽了 `.`，所以 `self.city` → `__duckula_view_1.city` 正是想要的。

### 9.5 防注入：四类威胁与三层防线

> 现状（v0.2.0）：本节的纯函数层与网关已落地，见 `lib/Duckula/SQL.rakumod`、
> `lib/Duckula/Guard.rakumod`；回归测试 `t/01-sql.rakutest`（36 项）与
> `t/02-guard.rakutest`（12 项）全部通过。

Duckula 的注入面比传统 Web 应用**更宽**——DuckDB 能读写文件、能出网、能装扩展。所以防护不能只想着 `' OR 1=1`。

#### 9.5.1 威胁模型

| 类型 | 触发方式 | 典型例子 |
|---|---|---|
| 值注入 | 字符串插值拼进条件 | `$df.filter("city = '$input'")` |
| 标识符注入 | 列名 / 表名来自变量 | `$df.select($col)` |
| 字面量渲染 | 排序 / 选项拼字符串 | `$df.sort("$col $dir")` |
| 整条 SQL | 用户传完整语句 | `duckula.sql($user_sql)` |

#### 9.5.2 第一层：值永远走参数绑定（默认）

`Connection.query` 内部是 `prepare + execute`：`*@args` 绑到 `?`，`*%args` 绑到 `$name`
（走 `duckdb_bind_parameter_index`）。**值不经过 SQL 文本**。

```raku
$df.filter("city = ?", $city);        # 位置参数
$df.filter("city = $c", :c($city));   # 命名参数
```

实测（2026-11-20）：把 `"bj'; DROP TABLE t; --"` 当参数传入 → 匹配 0 行，表仍完好。

API 层强制：`filter(Str:D $pred, *@params)` 检查 `?` 个数与 `@params.elems` 是否相等，
不等直接 die。这样「忘了传参数」和「以为插值能用」都会当场暴露，而不是静默拼成串。

#### 9.5.3 第二层：标识符只走 quote-ident + 白名单

值能绑定，**标识符不能**（SQL 不允许 `SELECT ?` 当列名），只能转义：

```raku
sub quote-ident(Str:D $n --> Str) { '"' ~ $n.subst('"', '""', :g) ~ '"' }
```

实测：`amount"; DROP TABLE t; --` → `"amount""; DROP TABLE t; --"`，整体退化为一个合法列名。

再叠一层白名单：`$df.select($col)` 先校验 `$col ∈ $df.names`，未知列直接拒。
转义保证语法安全，白名单保证语义正确（防止拼错列名被静默当成新列）。

#### 9.5.4 第三层：SQL 直写网关

`duckula.sql(...)` / `$df.sql(...)` 是唯一允许整条 SQL 的入口，必须过三道闸：

| 闸 | 手段 | 实测结果 |
|---|---|---|
| 单语句 | `duckdb_extract_statements` 的条数 | `SELECT 1; SELECT 2` → 2 条，拒绝 |
| 只读语义 | `duckdb_prepared_statement_type` 白名单 + 写动词扫描 | `DROP` 判 DROP、`INSTALL` 判 LOAD、`PRAGMA enable_profiling` 判 SET ✓ |
| 参数对齐 | `duckdb_nparams` | `SELECT $1` 认作 1 个参数（数问号会漏） |
| 外部访问 | `SET enable_external_access=false` | 报 `Permission Error ... file system operations are disabled by configuration` ✓ |

默认走安全模式；`duckula.sql($sql, :unsafe)` 才放开，并记一条日志。

判定细节见 §9.5.6 —— v0.13.0 起这一层不再靠文本猜测。

#### 9.5.5 DuckDB 特有的攻击面（重点）

这比传统 SQL 注入更值得警惕，因为分析型数据库天生要碰文件：

| 攻击 | 语句 |
|---|---|
| 任意文件读 | `read_csv('/etc/passwd')` / `read_text('/etc/shadow')` |
| 任意文件写 | `COPY (SELECT ...) TO '/path'` |
| 出网 | `ATTACH 'http://evil/x.db'` |
| 装扩展 | `INSTALL httpfs; LOAD httpfs` |
| 跨库 | `ATTACH` 其他库文件 |

**一行 `SET enable_external_access=false` 全部切断**，这是 DuckDB 相对通用 ORM 的红利。
建议：凡 SQL 来自不可信来源（网表单、配置文件、多租户），构造 Duckula 时默认打开这个开关。

**这个开关是单向的。** 实测 `SET enable_external_access=true` 在运行中的数据库上会报
`Cannot enable external access while database is running` —— 一旦关掉就回不去。
所以不要在同一个连接上「先放开一会儿再关上」：需要外部访问的事请在开沙箱之前做完。

#### 9.5.6 判定来自解析器，不是正则（v0.13.0）

`Duckula::Guard.check-sql` 拿到连接时，判断句走 DuckDB 自己的解析器：

```
duckdb_extract_statements          拆成 N 条
  └ duckdb_prepare_extracted_statement   逐条编译（不执行）
      ├ duckdb_prepared_statement_type   它是什么
      └ duckdb_nparams                   它要几个参数
```

编译不执行，所以可以当分类器。2000 次解析耗时为 0ms（毫秒级计数器读不出），
不存在性能顾虑。

**但只看类型会漏。** 两条实测：

| SQL | `duckdb_statement_type` | 真实行为 |
|---|---|---|
| `WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d` | **SELECT** | 真的删 |
| `EXPLAIN ANALYZE DELETE FROM t` | **EXPLAIN** | 真的删（ANALYZE 会执行） |

所以守门是**两关，任一关判危险就拒**：

1. **类型白名单**——只放行 `SELECT(1)` 与 `EXPLAIN(4)`。这一关拿下 `INSTALL`
   （类型 LOAD）、`SET`、`COPY`、`CREATE`、`ATTACH`、多语句——都是解析器给的
   答案，不需要猜。
2. **写动词扫描**——`insert update delete drop create alter truncate` 六个词，
   在代码区（去字符串、去注释）里出现即拒。这一关专治上面那两种「类型撒谎」。

顺带的好处：`PRAGMA database_list` 类型是 SELECT、没有写动词，**放行**。正则时代
它因为含 `pragma` 一词被误拒。这是真解析最实际的收益。

**错误要分三种，不能混成一个「不安全」：**

| 情况 | 抛什么 | 为什么 |
|---|---|---|
| 根本不是 SQL（`SELEC 1`） | `Duckula::X::Guard`，reason 带 `Parser Error` 原话 | 文本不是 SQL |
| 是 SQL 但现在跑不了（表不存在） | 同上，reason 带 `Catalog Error` 原话 | 不能说成「被安全策略拦下」 |
| 类型不在白名单 / 藏了写动词 | 同上，reason 写明解析出的类型 | 这才是真的拒绝 |

`Session.classify($sql)` 是同一套设施的照镜子版本——只回答问题，不拦。

**两个坑：**

- `Frame.sql` 里 `self` 会替换成临时视图名。解析器要能看见那个视图，所以
  **必须先 `CREATE TEMP VIEW` 再 check**，否则永远报「表不存在」。校验失败要把
  视图拆掉，别留半成品。
- 拿不到连接时（`check-sql` 不传 `:conn`）退回原来的文本启发式。那条路径仍然
  可用，但 `PRAGMA database_list` 之类会被误拒——它的价值只剩「离线自查」。

### 9.6 惰性模式下怎么办（v0.9.0 落地）

- `Frame.sql(...)`：立即执行（pandas 语义），`self` 绑成临时视图。
- `LazyFrame.sql(...)`：**建视图这一步立刻做，查询留到 `collect`**。因为
  `CREATE VIEW` 没法推迟，只能先把上游渲染成 SQL、用 `Session.bind-view` 建好视图
  （视图里不能有占位符，参数先 `render-bindings` 固化），再把替换过 `self` 的用户
  SQL 包成一个新的 `Source` 节点。所以它是计划树的一个边界（§8.11）。

顺带：`Session.bind-view` 会把视图登记进 `drop-views` 的名单，长会话记得回收。

### 9.7 一个副作用要记住

`Frame` 必须始终携带自己的 `relation-sql`（一条 SELECT），哪怕它已经被物化成 Result。
否则 `$df.sql(...)` 无米下锅。这反过来强化了 SQL-first：**Frame 的真相是那条 SQL，不是那堆数据。**

还有一个连带要求：`relation-sql` 必须是**无参数**的。`CREATE TEMP VIEW ... AS <sql>` 不
接受绑定参数，所以 `render-bindings` 会用 `sql-literal` 把 `?` 按序内联成字面量，得到
一条自包含 SQL。执行时仍走真绑定（值不经过 SQL 文本），内联版本只用于回溯引用——
既保住了防注入，又让链式 `Frame.sql` 永远有米下锅。

## 10. 路线图

| 阶段 | 内容 | 依赖 |
|---|---|---|
| 0 | 骨架：META6 + `Duckula` 入口 + `read-csv` / `head` / `names` | ✅ v0.4.0 完成 |
| 1 | `Series` 薄包 ColumnView；`Frame` 薄包 Result；`sum/mean/min/max` | ✅ v0.4.0 完成 |
| 2 | 表达式系统 + `render` 成 SQL；`select` / `filter` / `with-column` | ✅ v0.5.0 完成 |
| 3 | SQL 入口：`duckula.sql` / `Frame.sql`；占位符扫描器；临时视图管理；参数绑定 + 注入网关 | ✅ v0.3.0 完成 |
| 4 | `LazyFrame` + 计划节点 + `collect`；结构融合；`LazyFrame.sql` | ✅ v0.9.0 完成（借鉴 `Planner`） |
| 5 | `join` / `group-by` / `sort` / `limit` / `window` | 阶段 2-4 ｜ 全部完成：`group-by`+`agg` ✅ v0.6.0；`join` ✅ v0.7.0；`limit` / `slice` / `tail` / `window` ✅ v0.8.0 |
| 6 | Arrow 导出，与 Python 的 pandas / Polars 交换 | ✅ 完成：schema + array ✅ v0.10.0（§8.12）；Arrow IPC 文件（file / stream）✅ v0.11.0（§8.13）；`ipc-buf` 内存字节出口 ✅ v0.14.0（裸指针的跨进程替代）。`ArrowArrayStream` 仍未做（同进程才有效，见 §8.12 末） |
| 7 | 写入：`Appender` 批量写、Parquet / CSV 落盘 | ✅ v0.12.0 完成（§8.14）：`to-parquet` / `to-csv` / `to-table` / `append-to` + `Session.insert`（复用 `Appender`） |
| 8 | 严格 SQL 安全校验（`duckdb_extract_statements` 绑定） | ✅ v0.13.0 完成（§9.5.6）：解析器判定 + 写动词扫描两层；DB::DuckDB 1.2.0 提供 `DB::DuckDB::Parser` |
| 9 | Arrow 读入：解 FlatBuffers + 列解码 + 临时表 | ✅ v0.14.0 完成（§8.15）：`read-arrow` / `describe-arrow`，file / stream 双格式，标量 / 字典 / `List<标量>` 全通 |
| 10 | 嵌套类型与字节可复现 | ✅ v0.15.0 完成：`Struct` / `Map` / `List<Struct>` 读入（§8.15）；写出侧 null 槽归一，同一份数据必写出同一串字节（§8.13） |
| 11 | 清洗与重塑：拼接 / 去重 / 频次 / 改名 / 删列 / 空值 / 类型转换 / 长宽互转 / 展开 / 采样 / 概览 | ✅ v0.16.0 第一批（§8.16）：`concat` `unique` `value-counts` `rename` `drop` `drop-nulls` `fill-nulls` `cast`；✅ v0.17.0 第二批（§8.17）：`pivot` `unpivot` `explode` `sample` `describe` |

| 12 | `read-arrow` 解码缓存 | ✅ v0.18.0 完成（§8.18）：进程级缓存纯解码产物，按「路径 + size + mtime」失效，跨 session 共享；FIFO 上限 8 个文件 |
| 13 | Series API 补齐 | ✅ v0.19.0 完成（§8.5）：Raku 协议 + 单列变换 + 窗口代理，全部走 Frame/Expr，不写列计算代码 |
| 14 | Series 运算与统计 | ✅ v0.20.0 完成（§8.5）：算术/比较/成员/字符串/数学 + 描述统计；用方法避开 Raku 核心算术 multi 的分派冲突 |

v0.20.0 完成阶段 14：Series 的运算与统计也齐了。
> 全项目剩下的只有三个收益递减项：`ArrowArrayStream`（只为同进程零拷贝
> 消费者存在，字节流已覆盖它唯一的实际用途）、`FixedSizeList` / `Union` /
> `RunEndEncoded` 的读入。

每阶段都要有 `t/` 下的回归测试，在 Windows 与 WSL 两个 MoarVM 环境各跑一遍。

**后端范围**：只支持 MoarVM。rakupp 装不上本包（`Alien::Libduckdb` 的原生库
与 DB::DuckDB 的 NativeCall 用法在那边跑不通），因此不再是验证矩阵的一员 ——
新代码不要为 rakupp 做兼容取舍；历史章节里那些 rakupp 记录只当排查笔记看。

---

## 8.73 读侧参数透传与 join 语义补件（v2.5.0）

差距审计（`docs/GAP-ANALYSIS.md` §2 / §3）列的两处日常落差收口。

### 8.73.1 read-* / scan-* 参数透传

`Session.read-csv` 以前是 `read_csv_auto(path)` + `reject-named`，任何命名参数都被拒。
现在把 DuckDB `read_csv` 的选项按白名单透传：

- 字符串：`delim / quote / escape / comment / nullstr / new-line / dateformat /
  timestampformat / encoding`；
- 布尔：`header / all-varchar / ignore-errors / null-padding / normalize-names /
  filename / union-by-name / hive-partitioning / allow-quoted-nulls`；
- 整数：`skip / maximum-line-size / sample-size`；
- `names`（列名列表）与 `types`（列名 => SQL 类型名，走 `check-type-name`）。

所有选项由 `Duckula::IO::csv-source-sql` 统一构建，值走 `sql-literal`。
**零选项时仍走 `read_csv_auto`** —— `read_csv` 的默认分隔符是逗号，换成它
会改变对分号/制表符文件的既有行为（自动嗅探）。`read-parquet` / `scan-parquet`
透传 `union-by-name / hive-partitioning / filename`。

输入表指纹现在带选项后缀（`!read-options-key`，键排序后 `.raku` 化）：
同文件 + 同选项复用同一张 TEMP TABLE，同文件 + 不同选项各建一张。
`read-json` 已有的 `|format|records|…` 指纹模式扩展到全部读入口。

### 8.73.2 join 的 :validate 与 :indicator

`Frame.join` / `LazyFrame.join` 新增：

- `:validate<1:1|1:m|m:1|m:m>` —— pandas 式键唯一性校验。
  eager 路径在 join 前用 `COUNT(*) = COUNT(DISTINCT key)` 检查对应侧
  （复合键用 `COUNT(DISTINCT (a,b))`，DuckDB 的 ROW 语义），不符时报
  `"join validate failed: left keys id are not unique (3 rows, 2 distinct keys)"`。
  LazyFrame 明确拒绝并要求先 `collect`（校验本身是急切操作，无法下推）。
- `:indicator` —— 追加 pandas 的 `_merge` 列，列名冲突时按既有后缀规则改名。
  inner 恒为 `both`；left/right/full 用
  `CASE WHEN l.key IS NULL THEN 'right_only' WHEN r.key IS NULL THEN 'left_only'
  ELSE 'both' END`。cross/semi/anti 明确拒绝（语义不成立）。

测试：`t/63-read-options.rakutest`（19 项）、`t/64-join-validate-indicator.rakutest`（18 项）。

---

## 8.74 groupby.head / nth 下推（v2.6.0）

差距审计 §1 的 `groupby.apply` N+1 路径，把最高频的两种用法拆出来下推：

- `GroupBy.head(n, :order-by, :desc)` → 单条
  `SELECT * FROM (...) QUALIFY row_number() OVER (PARTITION BY keys ORDER BY …) <= n`；
- `GroupBy.nth(i, :order-by)` → 同一骨架，`= i+1`（0 基）。

**要求显式 `:order-by`**：DuckDB 并行执行下 `row_number()` 的
`PARTITION BY` 内没有 `ORDER BY` 时行序不确定，给用户一个不确定的
"前 N 行"不如当场报错。`:desc` 与 `:order-by` 之外的命名参数走
`reject-named`。eager 走 `Frame.derived`，lazy 走新的协议方法
`LazyFrame.group-derived`（把上游计划的参数一并接住，不丢 `?` 绑定）。
`apply` 保留，注释里明确 head/nth 是它的高频下推替代。

基准（`bench/group-head-bench.raku`，2 万行 20 组）：head 0.336 s vs
apply 61.424 s，约 **182×**；100 组规模下 apply 420 s 仍未跑完。

测试：`t/65-group-head-nth.rakutest`（19 项）。

---

## 8.75 scan-* :cache 与 Series 运算符误用指引（v2.7.0）

### 8.75.1 lazy 路径的 `:cache`（方案订正）

差距审计 §5.1 原本建议"scan-* 建视图"来消除 lazy 慢于 eager 的问题。
**实测证明此方案无效**：DuckDB 的 VIEW 只是 SQL 别名，每次查询仍重扫
Parquet（0.0136 s vs 直接 read_parquet 的 0.012 s），只有 TEMP TABLE 物化
才快（0.0061 s）。所以改为复用 eager `read-*` 的按指纹命名的 TEMP TABLE：

- `scan-csv` / `scan-parquet` 新增 `Bool :$cache = False`；
- `:cache` 时先走 `!read-file` 落表（复用同文件同参数的指纹表），计划指向表；
- 默认 False 保持"一行不读、一张表不建"的惰性语义。

实测（290 万行 catalog_sales，同一 LazyFrame 重复 collect 5 次）：
无 cache 0.012–0.030 s/次，有 cache 0.007–0.010 s/次（约 2×）。
**反例**：三表大 join 只 collect 一次时，cache 反而更慢（0.41 s vs 0.124 s）
——全列物化丢掉了 Parquet 的列裁剪优势。因此做成显式 opt-in，文档写明适用
场景（反复 collect / 多次派生），不默认开启。

### 8.75.2 Series 的 Real / Numeric coercion 指引

`($s > 1)` / `($s + 1)` 的 Raku 核心分派会把 Series 强制转成标量，
原先报 `Cannot resolve caller Real(Duckula::Series)`，完全没有指引。
给 Series 加 `multi method Real` / `multi method Numeric`，两者都抛
`Duckula::X::Series`，正文列出 `.gt/.lt/.ge/.le/.eq/.ne` 与
`.add/.subtract/.multiply/.divide` 的正确写法。运算符重载本身仍不可行
（见 Series.rakumod:549 的记录），这里只改善失败路径的体验。

测试：`t/63` 25 项（含 6 项 :cache）、`t/66` 6 项。

## 8.76 META6 provides 补登记 Duckula::Feature（v2.7.1）

v2.4.0 新增 `lib/Duckula/Feature.rakumod` 时漏写 META6.json 的 provides，
本地 `-Ilib` 靠文件系统解析一直正常，掩盖了问题；`zef install` 装出的包
缺该模块，下游 `use Duckula` 报「Could not find Duckula::Feature」。
在 supp-med 工作区装 2.7.0 时实测踩到。补 provides 条目，升 2.7.1，
安装 + 全套测试 + 下游脚本实跑通过。教训：新增 lib/ 下的模块文件必须
同步登记 provides，且发版前要用 `zef install .` 而不是只跑 `-Ilib` 测试。

## 8.77 全量签名补齐与 Reku 漏检修复（v2.8.0）

strict-all 审计收口：32 模块 371 处公开签名补参数类型与返回类型。约定：
标量用具体类型（`Str:D`/`Int:D`/`Callable:D`）；多型参数用
`Mu $x where { $x ~~ A | B }`；通用值参数显式 `Mu $x`（可空具名补 `= Any`，
否则省略时会传 `Mu` 类型对象、弄坏下游 `Any` 参数）；slurpy 一律加 `where`
约束。编译循环无法引用目标类型的场合（`Accessor`→`Series`、
`GroupBy`/`Series`→`Frame`、`LazyFrame`→`Frame/Series/Arrow`）返回标注用
`Any`——这是 Raku 模块加载顺序的硬限制，不是偷懒。

Reku fork 漏检：`plan-filter`/`plan-limit` 实际返回子类，标注收敛到
`Duckula::Plan::Filter`/`Limit`；`ExcelRead` 的 `python-command`（`--> Any`
+ `return Nil`，运行时被 coerce 成 `Any` 类型对象）拆成布尔判断与命令取值
两个函数，`python-csv-cache` 失败路径改返回未定义的 `Str`。

顺手修掉两处真实缺陷：`RowsView.pull-one` 返回 `IterationEnd` 撞上
`--> Any`（运行时 TypeCheck），改 `--> Mu`；`Arrow.chunks` 的 `&code`
调用漏改 `$code`。教训：批量标注返回类型时，`--> Any` 会拒绝
`IterationEnd` 这类 `Mu` 对象；`&fn`→`Callable:D $fn` 要同步改函数体内的
调用点。

## 8.78 数据规模 slurpy 的 where 校验降 O(1)（v2.8.1）

2.8.0 的 slurpy 约束 `where { @x.all ~~ Any }` 是逐元素 junction：列名/绑定
参数等小列表无感，但 `insert`/`map`/`frame`/`reindex` 的 `@rows`/`@values`
是数据规模参数，实测 10 万元素一次调用 +6ms、290 万 +166ms。改为
`where { @x ~~ Positional }`（对数组恒真，O(1)），语义与审计约束都不变。
原则：**数据规模的 slurpy 用容器级校验，元数据规模的 slurpy 才用元素级
校验**。

## 8.79 Reku 全量格式化与版本号同步（v2.8.2）

用 Reku 1.6.0 的 `reku fmt . --write` 对 36 个 Raku 源文件（`lib/` 与 `t/`）
做全量格式化：仅空白/缩进/换行调整，经格式化器 DEPARSE 等价 + 语义指纹
双闸校验，行为不变；`reku check .` 通过（lint 硬错误=无、fmt=已格式化）。
同时补齐 `lib/Duckula.rakumod` 的 `$VERSION`——2.8.1 只更新了 `META6.json`，
模块内仍为 `2.8.0`，现与 `META6.json` 同步为 `2.8.2`。全量测试 68 文件
2279 项 0 失败。

---

## 11. 参考索引

| 用途 | 路径 |
|---|---|
| DuckDB 驱动 | `C:\Users\Admin\DB-DuckDB`（v1.2.0） |
| 零拷贝列视图 | `lib/DB/DuckDB/ColumnView.rakumod` |
| Arrow 零拷贝 | `lib/DB/DuckDB/Arrow.rakumod` |
| Arrow IPC 规范 | <https://arrow.apache.org/docs/format/Columnar.html> · <https://arrow.apache.org/docs/format/Columnar.html#ipc-file-format> |
| FlatBuffers 格式 | <https://flatbuffers.dev/internals/>（vtable / soffset 那节） |
| 结果集接口 | `lib/DB/DuckDB/Result.rakumod` |
| SQL 纯函数 | `C:\Users\Admin\Documents\Trae-CN\temp_20261103_01\ducketl\lib\App\DuckETL\SQL.rakumod` |
| 计划器 | 同上 `Planner.rakumod` |
| 链式 DSL 参考 | 同上 `DSL.rakumod` |
