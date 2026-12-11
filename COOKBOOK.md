# Duckula Cookbook

适用版本：**2.4.0**

这本 cookbook 不讲 Raku 语言教程，只讲**具体想干一件事时怎么写**。每个配方都按「场景 → 直接可抄的代码 → 关键点 / 坑 / 边界」组织。

真值仍以 [README.md](README.md) / [ARCHITECTURE.md](ARCHITECTURE.md) 为准；本书只是把它们翻译成日常用法。所有示例都在 Duckula 0.53.0 + DuckDB 2.0 上实跑过，输出就是书上写的样子 —— 想重跑：`raku tools/check-cookbook.raku`（会把下面 98 个代码块逐个执行）。

本书用一张小表贯穿到底，放在 `orders.csv`：

```csv
id,city,kind,amount,ts
1,北京,A,120.5,2024-01-01 09:00:00
2,上海,B,80,2024-01-01 09:15:00
3,北京,B,240,2024-01-02 10:30:00
4,广州,A,60,2024-01-02 11:00:00
5,上海,A,300,2024-01-03 09:00:00
6,北京,A,150,2024-01-03 10:00:00
7,广州,B,90,2024-01-04 12:00:00
8,深圳,A,210,2024-01-04 16:00:00
9,上海,C,,2024-01-05 10:00:00
10,北京,C,75,2024-01-06 08:00:00
```

（第 9 行的 `amount` 是空值，`id` 仍是 9。）

另有一张小表 `cities.csv`，用来演示连接：

```csv
city,region
北京,华北
上海,华东
广州,华南
```

深圳不在里面 —— 这样 left join 会留一个 NULL，正好演示缺失值。

**示例的默认上下文**：除了第 1、3、12 章里显式建会话 / 写文件 / 建表的配方，其余示例都假设你手上已经有：

```raku
my $d  = duckula;
my $df = $d.read-csv('orders.csv');
my $s  = $df.column('amount');        # 第 9 章的示例用它
```

这样每节只讲「这件事怎么写」，不重复样板。

---

## 0. 先分清五种对象

Duckula 的 API 里只有五种东西。**先认对对象，再查方法**，能省掉大半的困惑。

| 对象 | 你从哪里拿到 | 它是干什么的 | 它不干什么 |
|------|-------------|-------------|-----------|
| `Duckula::Session` | `duckula()` 或 `Duckula::Session.new` | 持有一个 DuckDB 连接；读文件、写表、执行 SQL | 不做列运算 |
| `Duckula::Frame` | `$s.read-csv(...)`、`$df.filter(...)` | 一张表：有名有列有类型，每步都落成 SQL | 不加载数据到内存 |
| `Duckula::LazyFrame` | `$s.scan-csv(...)`、`$df.lazy` | 攒起来的计划树，`collect` 才变成 Frame | 不能直接取 `.rows` |
| `Duckula::Series` | `$df.column('amount')`、`$df<amount>` | 一列：标量、算术、统计、字符串/时间访问器 | 不能当表用 |
| `Duckula::Expr` | `col('amount') > 100`、`lit(1)` | 给 Frame 算子用的**列表达式** | 自己不会算，必须交给算子 |

三条硬规则：

1. **Frame 不拥有数据**。它只记着一条 SQL（`$df.relation-sql` 能看到）。所以 `$df.elems` 每次都会真去问 DuckDB；想复用结果，就 `to-table` 落成表。
2. **列表达式只认 Expr**。`filter`、`with-column`、`group-by(...).agg` 收的是 `col('amount') > 100` 这种 Expr，不是 Raku 的 `{ ... }` 闭包（闭包只在 `map` / `apply` / `pipe` 里出现）。
3. **Session 是唯一的出口**。读写文件、建表、挂库、执行 SQL 都得有 Session；Frame 的每个算子都从它身上拿连接。

---

## 目录

- [0. 先分清五种对象](#0-先分清五种对象)
- [1. 安装与三种入口](#1-安装与三种入口)
- [2. 看一张表](#2-看一张表)
- [3. 把文件读进来](#3-把文件读进来)
- [4. 选列与选行](#4-选列与选行)
- [5. 过滤与派生](#5-过滤与派生)
- [6. 分组与聚合](#6-分组与聚合)
- [7. 连接与对齐](#7-连接与对齐)
- [8. 排序、窗口与时间](#8-排序窗口与时间)
- [9. Series：单列运算](#9-series单列运算)
- [10. 缺失值、类型与清洗](#10-缺失值类型与清洗)
- [11. 重塑](#11-重塑)
- [12. 写出去](#12-写出去)
- [13. 直接写 SQL 与 LazyFrame](#13-直接写-sql-与-lazyframe)
- [14. 常见坑与排错](#14-常见坑与排错)
- [15. 造表与特征工程（v2.4.0）](#15-造表与特征工程v240)
- [16. 速查表](#16-速查表)

---

## 1. 安装与三种入口

### 1.1 装

```bash
zef install Duckula
```

依赖会自动装上：`DB::DuckDB`（含 `Alien::Libduckdb`）、`Arrow::IPC`、`Compress::Zlib::Raw`。

**关键点**

- DuckDB 引擎由 `Alien::Libduckdb` 提供，不需要你另外装 `duckdb` 命令行。
- 校验版本用 `Duckula::version()`（完全限定，不导出）：`raku -Ilib -e 'use Duckula; say Duckula::version()'`（返回 `Version`，可以直接 `>=` 比较）。`Duckula.^ver` 是 `Mu`，别指望它；`Duckula::<$VERSION>` 能读但不是契约。

### 1.2 最短路径：一行拿到会话

```raku
use Duckula;

say Duckula::version();                 # v1.0.1 —— 做版本门槛用它

my $d  = duckula;                       # 一个内存 DuckDB 会话
my $df = $d.read-csv('orders.csv');
say $df;
```

输出就是一张对齐的表（见第 2 章）。

**关键点**

- `duckula()` 是默认入口，等价于 `Duckula::Session.new`。
- 内存会话退出即销毁；要持久化就用 `:db` 或 `to-parquet` / `to-csv`。

### 1.3 自己建 Session，控制生命周期

```raku
my $d = Duckula::Session.new;           # 默认：内存、只读 SQL、可写文件
$d.close;                               # 立刻释放连接
say $d.closed;                          # True

my $ro = Duckula::Session.new(:sandbox);   # 拒绝一切写文件/写库操作
say $ro.sandboxed;                      # True
```

**关键点**

- `:sandbox` 之后文件系统被整体切断：`read-csv` / `to-csv` 都失败（`try` 里拿到 Nil，不生成文件，错误文案是 `needs file-system access, but this session is sandboxed; create it with Duckula::Session.new(:!sandbox) to allow writes`），适合跑不可信的分析脚本。
- `$d.conn` 是底层的 `DB::DuckDB` 会话；Duckula 自己**不**替你做 SQL 交互（设计原则之一），所以要用的话自己走 `$d.conn`。

### 1.4 一次脚本的典型开头

```raku
use Duckula;
use Duckula::Expr;      # col / lit / case-when / coalesce 都在这里

my $d   = duckula;
my $df  = $d.read-csv('orders.csv');
my $out = $df.filter(col('amount') > 100).select(<id city amount>);
say $out;
```

**坑**

- 忘了 `use Duckula::Expr;` 就直接写 `col(...)`，编译期会报 `Undeclared routine: col`。
- `use Duckula;` 已经导出了 `duckula()`，不必再手写 `Duckula::Session.new`，除非要传参数。

### 1.5 调环境变量排错

```bash
DUCKULA_ARROW_RAKU=1 raku script.raku   # 强制用纯 Raku 解 Arrow（不经 DuckDB 扩展）
DB_DUCKDB_NO_COLUMN_VIEW=1 raku script.raku   # 关掉 ColumnView，全部走 rows 解码
```

**关键点**

- 两个开关都是排错用的：怀疑 Arrow 解码或列视图读值有问题时，先切开它复现一次。
- `DUCKULA_ARROW_RAKU=1` 只是读路径变了，写入路径不受影响。

---

## 2. 看一张表

### 2.1 打印出来

```raku
say $df;            # 与 $df.gist 相同
```

```
id city kind amount ts
---+------+------+--------+--------------------
1  | 北京   | A    | 120.5  | 2024-01-01 09:00:00
2  | 上海   | B    | 80     | 2024-01-01 09:15:00
...
9  | 上海   | C    | NULL   | 2024-01-05 10:00:00
10 | 北京   | C    | 75     | 2024-01-06 12:00:00
[10 rows x 5 columns]
```

**关键点**

- NULL 显示成 `NULL`，不是 `Any` 也不是空串。
- 末行固定是 `[N rows x M columns]`，方便和 pandas 对照。
- 想塞进日志就先 `.gist` 再拼接：`say "结果：\n" ~ $df.gist`。

### 2.2 列名、形状、大小

```raku
say $df.names;      # ("id" "city" "kind" "amount" "ts")
say $df.shape;      # (10 5)
say $df.elems;      # 10
say $df.size;       # 50
say $df.empty;      # False
```

**坑**

- `elems` / `size` / `shape` 每次都会执行一次 `count(*)`，不是缓存值。大表上别放在热循环里。
- 列名是 `List`，不是数组；想按名查就用 `$df.names.Set{$name}`。

### 2.3 列类型

```raku
say $df.dtypes;
# {:amount("DOUBLE"), :city("VARCHAR"), :id("BIGINT"), :kind("VARCHAR"), :ts("TIMESTAMP")}

say $df.dtype-of('amount');     # Float64（Duckula::Dtype 对象）
say $df.schema.^name;           # Duckula::Schema
say $df.columns-typed;          # 带类型的列对象
```

**关键点**

- `dtypes` 给的是 SQL 类型名（大写）；`dtype-of` 给的是 Duckula 的类型枚举（`Float64`、`Int64`、`String`、`Timestamp`…）。
- 判断数值/文本用 `.dtype-of($name).name`，不要用 SQL 字符串自己 `eq`。

### 2.4 逐行读

```raku
say $df.rows[0];    # [1, "北京", "A", 120.5e0, "2024-01-01 09:00:00"]
```

**坑**

- 时间列走 `rows` 回来是 **Str**，不是 `DateTime`。要真 `DateTime` 就在 SQL 里 `CAST`，或者用 Series 的 `.dt` 访问器再落地。
- 全表 `rows` 会把数据搬进 Raku —— 这是唯一会「物化」的读法，大表请用 `head` 限定。

### 2.5 一眼看结构

```raku
say $df.info;
```

```
Duckula::Frame: 10 rows × 5 columns
name    dtype      non-null
id      BIGINT     10
...
amount  DOUBLE     9
```

**关键点**

- `info` 会为每列跑一次 `count(col)`，列多的时候慢。
- 只要类型不要非空计数，用 2.3 的 `dtypes`。

### 2.6 统计画像

```raku
say $df.describe;
```

输出 12 列：`name dtype min max count mean std 25% 50% 75% total null%`。

**边界**

- 文本列的 `mean`/`std`/分位数是 NULL，只有 `min`/`max`/`count` 有意义 —— 别指望它给出城市均值。
- `null%` 是该列空值占比；`amount` 是 10%，因为 1/10 行是空。

### 2.7 它底下到底在跑什么

```raku
say $df.relation-sql;
# SELECT * FROM read_csv_auto('...orders.csv')
```

**关键点**

- 每个算子都是在这条 SQL 上再包一层 `SELECT ... FROM (上一层的 SQL)`。所以 `$df.relation-sql` 能解释「为什么这个算子慢」。
- 想直接 copy 出来自己调，用 `$d.sql-on-frame($sql, $df)` 把 `self` 绑进去。

---

## 3. 把文件读进来

### 3.1 CSV

```raku
my $df = $d.read-csv('orders.csv');

say $df.names;      # ("id" "city" "kind" "amount" "ts")
say $df.elems;      # 10
```

自定义分隔符、跳过行、指定列名与类型（v2.5.0 起）：

```raku
my $semi = $d.read-csv('semi.csv', :delim<;>, :skip(1),
                       :names(<id amount>), :types({ amount => 'INTEGER' }));
say $semi.names;    # (id amount)
say $semi.dtypes<amount>;   # INTEGER
```

**关键点**

- 类型自动推断：`id` → BIGINT，`amount` → DOUBLE（因为有小数），`ts` → TIMESTAMP（因为长得像时间）。
- 空单元格 → NULL，不是空串。
- 路径按 Raku 的当前目录解析；带空格或引号没问题（Duckula 自己拼 literal）。

**坑**

- `read-*` 只扫一次文件：第一次读就把结果落进会话里的临时表，之后 `filter` /
  `to-table` / `agg` 查的都是那张表，不再重扫盘。所以文件被改名、删掉之后，
  已经读到的 Frame 照常能派生（v0.55.0 起；以前会报
  `No files found that match the pattern`）。
- 这是**快照**语义：文件在后台被改写，不影响已读到的 Frame。要读新内容就重新
  `read-csv`——路径 + 字节数 + mtime 变了才会开新表，没变就复用同一张。
- 代价是数据在内存里多住一份。超大文件只做一次转换时，用
  `scan-csv(...).collect` 这条惰性路径（一行不读、一张表不建），或者把库放在
  磁盘上（`$df.to-sql('t', :db<file.duckdb>)`）。
- 惰性路径**默认每次 collect 都重扫文件**。同一 LazyFrame 要反复 collect、
  或同一个大文件要派生多次时用 `scan-csv(..., :cache)`：首次扫盘落 TEMP TABLE，
  之后查表不重扫（实测重复 collect 约 2×）。只 collect 一次的大 join 不要开，
  全列物化的代价可能比 Parquet 列裁剪扫描还高。

### 3.2 Parquet / JSON

```raku
my $p = $d.read-parquet('orders.parquet');
my $j = $d.read-json('orders.json');
```

**关键点**

- Parquet 带类型，读回来与写出去完全一致；JSON 全靠推断，所以数字可能变 DOUBLE。
- 通配符也行：`read-parquet('data/*.parquet')`。

### 3.3 Excel

```raku
my $x = $d.read-excel('book.xlsx');                 # 默认第一个 sheet
my $y = $d.read-excel('book.xlsx', :sheet<Orders>); # 指定

say $d.describe-excel('book.xlsx');
# ${:cols(5), :rows(11), :sheets($["Orders"])}
```

**关键点**

- `describe-excel` 返回的是 Hash，不是 Frame：告诉你有哪些 sheet、每个多少行多少列。
- 有 DuckDB 扩展时走原生 `read_xlsx`（快）；类型推断失败（比如某列前面是数字、后面混了文本）会自动回退到纯 Raku 解析，**整次读取不会失败**，但那一列会变成 VARCHAR。
- xlsx 的数值是 IEEE double：超过 2^53 的整数会丢精度（`9007199254740993` 读回 `9007199254740992`）。

### 3.4 Arrow IPC

```raku
my $a = $d.read-arrow('orders.arrow');
say $a.elems;        # 10
say $a.names;

say $d.describe-arrow('orders.arrow');
# Hash：format / fields / rows / batches
```

**关键点**

- 有 DuckDB 的 arrow 扩展时走原生 C++ 解码（5 万行×3 列约 8 ms）；没有时走 `Arrow::IPC` 纯 Raku 解码（同一文件约 2.7 s），结果相同。
- `read-arrow(:name<foo>)` 会把数据落成名为 `foo` 的表；**同名表/视图已存在时会直接 die**，不会再静默覆盖。要重复读同一个文件，就让每次的名字不同，或者先 `drop` 掉旧表。
- Arrow 缓存按「路径 + 字节数 + mtime/ctime」失效：

```raku
say $d.arrow-cache-stats;   # ${:entries(0), :hits(0), :misses(0)}
$d.clear-arrow-cache;
```

**坑**

- `write-ipc` 返回 `Nil`，别写 `my $n = $df.write-ipc(...).Int`。
- 用 `rsync -t` / `Copy-Item` 覆盖文件时 mtime 可能不变；缓存还看 ctime，所以内容变了仍会重读。

### 3.5 一个读文件的模板

```raku
use Duckula;

my $d = duckula;
my $path = 'orders.csv';
die "no such file: $path" unless $path.IO.e;

my $df = $d.read-csv($path);
say $df.info;
```

**关键点**

- `read-*` 一失败就 die（找不到文件、格式不对），不用自己 try 包一层；要兜底逻辑就 `try { $d.read-csv($p) } // $fallback`。
- 读同一个文件两次会拿到两个独立 Frame，互不影响；只是 SQL 里的 `read_csv_auto` 会被执行两次。

---

## 4. 选列与选行

### 4.1 挑几列

```raku
my $sub = $df.select(<id city amount>);
say $sub.names;     # ("id" "city" "amount")
```

**关键点**

- 列名用 `<>` 词列表最省事；`select('id', 'city')` 也行。
- `select` 是投影：行数不变，`relation-sql` 里变成 `SELECT id, city, amount FROM (...)`。

### 4.2 取前几行 / 尾几行 / 一段

```raku
say $df.head(3).rows;       # 前 3 行
say $df.tail(2).rows;       # 后 2 行
say $df.slice(2, 3).rows;   # 从第 2 行起 3 行（0 基）
say $df.slice(-2).rows;     # 最后 2 行
```

**边界**

- `slice` 是**按位置**截（等价 SQL 的 `LIMIT/OFFSET`），不是按标签。要按标签取，用第 4.5 节的真 Index。
- `head(0)` 返回空 Frame，不是 `Nil`；`say` 它会显示 `[0 rows x 5 columns]`。

### 4.3 按位置取行

```raku
say $df.iloc(0).rows;        # 第 0 行
say $df.iloc(1..3).rows;     # 第 1、2、3 行
say $df.iloc([3, 1]).rows;   # 任意顺序
say $df.iloc(-1).rows;       # 最后一行
```

输出形如：

```
([2, "上海", "B", 80e0, "2024-01-01 09:15:00", 1],
 [3, "北京", "B", 240e0, "2024-01-02 10:30:00", 2],
 ...)
```

**关键点**

- 结果**末尾会多一列 `index`**（0 基位置号），这是 iloc 的约定：行号要跟着数据走。
- 如果表里本来就有 `index` 列，iloc 不会覆盖它 —— 它把行号放在临时列里算完就丢掉。

**坑**

- 别把 iloc 当分页器用在大表上：它要 `count(*)` 才能支持负数下标。

### 4.4 按标签取行

```raku
say $df.loc('city', '北京').rows;   # 4 行
```

**关键点**

- `loc(列名, 值)` 返回**仍是 Frame**（哪怕只有 1 行），不是 Series。
- 单列定位够用了；要按多列组合定位，用 4.5 的真 Index。

### 4.5 真 Index：多级行标签

```raku
my $ix = $df.set-index('city', 'kind');
say $ix.index.names;          # ("city" "kind")
say $ix.index.nlevels;        # 2
say $ix.index.to-list;        # (("北京","A") ("上海","B") ...)

say $ix.loc(('北京', 'A')).rows;              # 2 行
say $ix.xs('北京', :level<city>).rows.elems;  # 4
say $df.set-index('id').verify_integrity;      # True（city+kind 有重复组合，那份会 die）
say $df.set-index('id').reindex((3, 1)).rows.elems;   # 2
say $ix.reset-index.index-cols;               # ()
```

**关键点**

- `set-index` 只是把列标记成索引，**不删列**；`reset-index` 把标记摘掉。
- `loc(('北京','A'))` 用元组定位多级索引；字符串定位单级。
- `index.to-list` / `index.names` 都在 `Duckula::Index` 上。

**坑**

- 索引列重复时 `verify_integrity` **直接 die**（`index labels are not unique`），不是返回 False；`loc` 仍然能用（会返回多行）。
- `swaplevel(0, 1)` 交换层序，之后 `loc` 的元组顺序要跟着换。

### 4.6 索引的性能、混合排序与物理索引

**`set-index` 不建任何物理索引。** 它只往 Frame 写一个 `index-cols` 元数据，
`relation-sql` 一个字都不变：

```raku
my $ix = $df.set-index('city', 'kind');
say $ix.relation-sql eq $df.relation-sql;   # True
```

所以 `set-index` / `reset-index` / `swaplevel` 是零成本；`loc` / `xs` / `reindex`
最终都是普通 `WHERE` / `ORDER BY`，和你手写 `filter` / `sort-values` 同一个计划。
真正花钱的只有：

| 操作 | 成本 |
|---|---|
| `set-index` / `reset-index` / `swaplevel` | 0（只改元数据） |
| `loc` / `xs` | 一次按列过滤 |
| `sort-index` | 一次真实排序 |
| `verify_integrity` | 一次 `GROUP BY ... HAVING count(*) > 1` 全扫 |

**多级索引的混合升降序**：`sort-index(:desc)` 是整组统一方向，不能逐层指定。
要一层升、一层降，就用 SQL 排完再把 key 贴回去：

```raku
my $t = $d.sql(q{SELECT * FROM (VALUES ('a', 1), ('a', 2), ('b', 1), ('b', 2)) AS t(city, kind)});

my $mixed = $t.set-index('city', 'kind')
              .sql('SELECT * FROM self ORDER BY city ASC, kind DESC')
              .set-index('city', 'kind');   # sql 出来的 Frame 丢了 key，重新贴

say $mixed.rows;                  # a 2 / a 1 / b 2 / b 1
say $mixed.index.names;           # ("city" "kind")
```

**关键点**

- 不要用「先按次要列排、再按主列排」两次 `sort-values` 来模拟 —— DuckDB 排序
  不保证稳定，结果可能不对。
- `$frame.sql(...)` 返回的 Frame 不带 `index-cols`；不 `set-index` 的话，
  后续 `loc` / `xs` / `sort-index` 都会报 `needs a key; call set-index first`。

**DuckDB 的物理索引（ART）什么时候才值得建**：只有持久化库里的**基表**、
且查询是**等值/IN 点查**时才可能用上。子查询、视图、CSV/Parquet 扫描都挂不了
索引；对聚合、范围扫描、连接基本没帮助，写入还会变慢。要用就自己显式建：

```raku
my $db = $dir.add('index-demo.duckdb').Str;

$df.to-sql('orders', :db($db));                        # 落成基表
$d.execute('CREATE INDEX idx_orders_id ON duckula_ext.orders(id)');
say $d.sql(q{SELECT id, city FROM duckula_ext.orders WHERE id = 3}).rows;
$d.detach-db('duckula_ext');                           # 用完记得摘掉
```

**关键点**

- `to-sql(:db)` 会把文件挂成 `duckula_ext`，**不会自动卸载**；所以建索引、
  查询都用这个限定名，最后自己 `detach-db`。
- 分析型负载更该做的是：`filter` 谓词下推、`select` 列裁剪、排好序再写 Parquet
  （row group 的 min/max 能跳过整块）、按日期分文件。

### 4.7 去重、计数、抽样

```raku
say $df.unique('city').rows.elems;      # 4
say $df.value-counts('city').names;     # ("city" "count")
say $df.value-counts('city').rows;      # ["北京",4] ["上海",3] ["广州",2] ["深圳",1]
say $df.sample(:n(3)).rows.elems;       # 3（随机）
```

**关键点**

- `unique` 保留原表列，去重按整行；`value-counts` 返回两列 Frame（值 + count），**不统计 NULL**。
- `sample(:n(3))` 是行抽样；大表上它会真扫。

### 4.8 用 `{}` / `<>` 直接拿列

```raku
my $amount = $df<amount>;          # Duckula::Series
my $first  = $df[0];               # 第 0 列，也是 Series
say $df{'city', 'amount'}.elems;   # 2（两个 Series 的 List）
```

**关键点**

- `$df<amount>` 和 `$df{'amount'}` 都返回 Series；`$df[0]` 是按位置的 Series。
- 一次取多列返回 **List**（Raku 多值下标语义），不是 Frame。

---

## 5. 过滤与派生

### 5.1 单条件过滤

```raku
my $big = $df.filter(col('amount') > 100);
say $big.rows.elems;    # 5
```

**关键点**

- 条件必须是 Expr；NULL 参与比较的结果是 NULL，`filter` 里按 False 处理（所以 `amount IS NULL` 的行不会出现）。
- 等价 SQL：`SELECT * FROM (...) WHERE ("amount" > 100)`。

### 5.2 复合条件

```raku
my $bj = $df.filter((col('amount') > 100) & col('city').starts-with('北'));
say $bj.rows.elems;     # 3（1、3、6 行）
```

**关键点**

- `&` / `|` 是**逐元素**按位风格，不是短路的 `&&`；别用 `&&` 接两个 Expr。
- 取反用 `.not`：`col('city').not.starts-with('北')`。

### 5.3 多值过滤

```raku
my $pm = $df.filter((col('city') == '北京') | (col('city') == '上海'));
```

**坑**

- `Expr` 没有 `isin`（那是 Series 的方法）。要「一组值」就并联 `|`，或者用 `isin-subquery('地区 IN (SELECT ...)')`。

### 5.4 加一列

```raku
my $t = $df.with-column((col('amount') * 1.1).alias('taxed'));
say $t.names;           # (..., "taxed")
say $t.rows[0];         # [..., 120.5e0, "2024-01-01 09:00:00", 132.55000000000001e0]
```

**关键点**

- `with-column` 拼在最后；同名会替换。
- 想一次加多列就链多次，或者 `with-columns(expr1, expr2)`。

### 5.5 把聚合广播到每一行

```raku
my $t = $df.with-column(col('amount').sum.alias('total'));
say $t.rows[0].tail(2);     # (120.5e0, 1325.5e0)
```

**关键点**

- 聚合 Expr 会自动走窗口（`SUM(...) OVER ()`），行数不变。
- 误写 `.over` 就多套一层窗口，详见 8.5 的坑。

### 5.6 条件分档

```raku
my $grade = $df.with-column(
    case-when(col('amount') > 200, 'big', :else('small')).alias('grade')
);
```

**关键点**

- 参数顺序是 `(条件, 真值, :else(假值))`；多档就嵌套 `case-when`。
- `:else` 可省，省了就是 NULL。

### 5.7 补空值

```raku
my $filled = $df.with-column(coalesce(col('amount'), 0).alias('amount'));
say $filled.rows[8][3];     # 0e0（原来那行是 NULL）
```

**关键点**

- `coalesce` 可接多个参数；`greatest` / `least` 也在 `Duckula::Expr` 里。
- 注意 COALESCE 两个参数类型要兼容，否则 `Binder Error: Cannot mix values of type ...`（见 14 章）。

### 5.8 用字符串条件查询

```raku
say $df.query('amount > ?', 100).rows.elems;    # 5
```

**关键点**

- `?` 是位置参数，参数用第二参数起传；跟 SQL 一样，杜绝拼接。
- 字符串里用**列名**直接写，不需要 `col()`。

### 5.9 整行替换（不是单元格）

```raku
say $df.where(col('amount') > 100, 0).rows[1];
# [0, "0", "0", 0e0, Any]
```

**坑**

- `where` / `mask` 是 **pandas 的行级语义**：`where` 在条件为假时**整行**替换成 `$other`，`mask` 反过来（条件为真时替换），不是只换那一格。
- 被替换的列会统一转成 VARCHAR（除了原本的数值列），所以 `"0"` 出现在 city 里很正常。
- 条件为 NULL 的行（比如 amount 是 NULL）不会被 `where` 替换，值原样保留（上例末列 `Any`）。
- 只想补一列，用 5.7 的 `coalesce` 或 Series 的 `fill-nulls`。

### 5.10 用 Raku 闭包逐列加工

```raku
my $out = $df.map(-> $v { $v * 2 }, :column<id>);
say $out.rows[0];    # [2, "北京", "A", 120.5e0, "2024-01-01 09:00:00"]
```

**关键点**

- `map` 是**列级**：给一列 + 闭包，NULL 原样跳过闭包；列名和类型不变。
- 想同时加工多列就链多次 `map`，或者用 `apply-expr` 直接写 Expr。

---

## 6. 分组与聚合

### 6.1 最常用的分组

```raku
my $g = $df.group-by('city').agg(col('amount').sum.alias('total'), col('id').count.alias('n'));
say $g.names;   # ("city" "total" "n")
say $g.rows;    # ["北京",585.5e0,4] ["上海",380e0,3] ["深圳",210e0,1] ["广州",150e0,2]
```

**关键点**

- 分组列自动保留在最前；聚合列顺序按你传的顺序。
- **行序不保证**（DuckDB 并行聚合）。要稳定顺序，就在后面接 `.sort-values('total', :desc)`。
- `col('amount').sum` 是聚合 Expr；`mean`/`min`/`max`/`std`/`median`/`count` 同理。

### 6.2 不写 alias 也行

```raku
say $df.group-by('city', 'kind').agg(col('amount').sum).names;
# ("city" "kind" "amount_sum")
```

**关键点**

- 没给 alias 时自动命名成 `<原列>_<聚合名>`，适合快速探索。
- 但列名里有原始列名，重命名/导出前最好显式 alias。

### 6.3 多个聚合、多个分组列

```raku
my $g = $df.group-by('city').agg(
    col('amount').sum.alias('total'),
    col('amount').mean.alias('avg'),
    col('id').count.alias('n'),
);
```

**边界**

- 聚合 Expr 里再套窗口函数（`sum.over`）就不是「按组聚合」了，会变成按组的窗口计算 —— 见 8.5。

### 6.4 把组内汇总广播回去

```raku
my $t = $df.group-by('city').transform(col('amount').sum.alias('city_total'));
say $t.names;             # ("id" "city" "kind" "amount" "ts" "city_total")
say $t.rows[0][5];       # 585.5e0（北京组总和）
```

**关键点**

- `transform` 保留原行数，把组级结果写回每一行（SQL 的窗口函数）。
- 与 `agg` 的区别：`agg` 每组一行，`transform` 每行一行。

### 6.5 聚合完再筛

```raku
say $df.group-by('city').agg(col('amount').sum.alias('total'))
        .filter(col('total') > 300).rows;
```

**关键点**

- 链式调用就行；`filter` 在这时作用在**结果表**上，列名是 `total`。
- 也可以反过来：先 `group-by('city').filter(col('amount').sum.over('city') > 300)`，得到的是原表的行（7 行）。

### 6.5b 每组取前 N 行 / 第 i 行（v2.6.0）

不需要写 `apply` 闭包——`head` / `nth` 下推成一条 SQL（实测比 apply 快约 182×）：

```raku
say $df.group-by('city').head(1, :order-by<id>).rows.elems;   # 4（每城 1 行）
say $df.group-by('city').nth(1, :order-by<id>).rows.elems;    # 3（只有 3 城有第 2 行）
say $df.group-by('city').head(1, :order-by<amount>, :desc).rows.elems;   # 4
```

**关键点**

- 必须给 `:order-by` —— DuckDB 并行执行下不排序的 `row_number()` 行序不定，
  与其给不稳定的"前 N 行"不如当场报错。`:desc` 反序。
- `nth(i)` 是 0 基；i=0 等价于 `head(1)`。

### 6.6 拿每组做任意加工

```raku
say $df.group-by('city').apply(-> $g { $g.head(1) }).rows.elems;   # 4
```

**边界**

- 行的**顺序不保证**（DuckDB 并行），要稳定顺序就 `sort-values`。
- 返回的必须是 Frame（每组一行或多行都行），`apply` 会拼起来。

---

## 7. 连接与对齐

### 7.1 基本 join

```raku
my $cities = $d.read-csv('cities.csv');
my $j = $df.join($cities, :on<city>, :how<left>);
say $j.names;    # ("id" "city" "kind" "amount" "ts" "region")
say $j.filter(col('city') == '深圳').rows;
# [8, "深圳", "A", 210e0, "2024-01-04 16:00:00", Any]   ← region 是 NULL
```

**关键点**

- 默认 `:how<inner>`；左连接要显式写 `left`。
- 同名右表列会加后缀（默认 `_right`），用 `:suffix<...>` 改。
- 键列名不同就写 `:on(city => 'city')` 或 `:on<city>`（同名简写）。

### 7.2 只要「有没有匹配」

```raku
say $df.join($cities, :on<city>, :how<semi>).rows.elems;   # 9（深圳被排除）
say $df.join($cities, :on<city>, :how<anti>).rows.elems;   # 1（只有深圳）
```

**关键点**

- `semi` / `anti` 只做存在性判断，**不加右表列**。
- 它们保留左表的行，重复键也不会行数爆炸。

pandas 式的键唯一性校验与来源标记（v2.5.0 起）：

```raku
my $vj = $df.join($cities, :on<city>, :how<left>,
                  :validate<m:1>, :indicator);
say $vj.filter(col('_merge') == 'left_only').rows.elems;   # 1（深圳）
```

**关键点**

- `:validate<m:1>` 表示右表键唯一；左表有重复键会报错。另有 `1:1` / `1:m` / `m:m`。
  校验是急切操作，`LazyFrame.join` 不支持，报错会提示先 `collect`。
- `:indicator` 加 `_merge` 列：`both` / `left_only` / `right_only`。

### 7.3 纵向拼表

```raku
say $df.concat($df).rows.elems;     # 20
```

**关键点**

- `concat` 要求列名/类型兼容；列名不同就先 `rename` 对齐。
- 它没有 `:axis` 参数 —— 想横向拼，用 `join` 或者 `with-columns`。

### 7.4 按时间就近对齐（asof）

```raku
my $l = $d.sql(q{select * from (values
    (TIMESTAMP '2024-01-01 00:00:00','a'),
    (TIMESTAMP '2024-01-01 00:00:05','b')) as l(ts, side)});
my $r = $d.sql(q{select * from (values
    (TIMESTAMP '2024-01-01 00:00:00.4',100),
    (TIMESTAMP '2024-01-01 00:00:07',200)) as r(ts, val)});

say $l.merge-asof($r, :on<ts>).rows;
# ["2024-01-01 00:00:00", "a", Any]
# ["2024-01-01 00:00:05", "b", 100]

say $l.merge-asof($r, :on<ts>, :direction<nearest>, :tolerance(3)).rows;
# ["2024-01-01 00:00:00", "a", 100]
# ["2024-01-01 00:00:05", "b", 200]
```

**关键点**

- 默认 `backward`：取「右表里不晚于左表这一行」的最后一条；`nearest` 取最近的。
- `:tolerance(3)` 是**秒**（时间键）或原值（数值键）；超出的行右值是 NULL。
- 时间键的距离按毫秒算（`epoch_ms`），所以小数秒也能量。

---

## 8. 排序、窗口与时间

### 8.1 排序

```raku
say $df.sort-values('amount', :desc).head(3).rows;   # 300 / 240 / 210
say $df.sort-values('kind').rows.elems;              # 真要多列排序就用 $df.sql(q{... order by city, amount})
```

**关键点**

- NULL 永远排最后（升序降序都一样），跟 Raku 的 `Any` 比较语义不同。
- `sort-values` 只影响顺序，不改变列。

### 8.2 排名

```raku
say $df.with-column(col('amount').rank(:desc).alias('rk')).rows;
# 120.5→5, 80→7, 240→2, 60→9, 300→1, 150→4, 90→6, 210→3, NULL→10, 75→8
```

**关键点**

- `rank()` 默认按升序排（并列取最小值），`:desc` 反过来。
- 排名是 **1 基**，NULL 排最后。

### 8.3 取最大/最小的 n 行

```raku
say $df.nlargest(2, 'amount').rows;   # 300 / 240
say $df.nsmallest(2, 'amount').rows;  # 60 / 75
```

**关键点**

- 它是 `sort-values + head` 的语法糖，别在大表上反复用；要稳定顺序自己写两次。

### 8.4 上一行/变化量

```raku
my $t = $df.with-columns(col('amount').shift(1).alias('prev'), col('amount').diff.alias('delta'));
say $t.rows[0].tail(2);   # (Any, Any)      ← 首行没有上一行
say $t.rows[1].tail(2);   # (120.5e0, -40.5e0)
```

**关键点**

- `shift(1)` 往下挪一行（首行 NULL），`diff` 是「本行 − 上一行」。
- `shift(0)` 会直接 die：`shift() needs a non-zero offset`。
- 想给首行一个默认值，用 `lag-default(col('amount'), :default(0))`。

### 8.5 累计与分区累计

```raku
say $df.with-column(col('amount').cum-sum.alias('run')).rows;    # 120.5 200.5 440.5 500.5 ...
say $df.with-column(col('amount').cum-sum('city').alias('run')).rows;
# 北京 120.5 → 360.5 → 510.5 → 585.5；上海 80 → 380
```

**关键点**

- `cum-sum('city')` = 按 city 分区的累计和，等价 SQL `SUM(...) OVER (PARTITION BY city ORDER BY ...)`。
- 分区参数是**列名**（字符串），不是 `col('city')`。

**坑**

- 别再套 `.over('city')`：`col('amount').cum-sum.over('city')` 会 die
  `'sum("amount") OVER (...)' already has a window clause; apply .over() once, on the aggregate itself`。
  分区累计的正确写法就是 `cum-sum('city')`。

### 8.6 简单窗口：把分组统计放到每行

```raku
say $df.with-column(col('amount').sum.over('city').alias('city_total')).rows[0];
# [1, "北京", "A", 120.5e0, "2024-01-01 09:00:00", 585.5e0]
```

**关键点**

- `.over('city')` 给聚合 Expr 加分窗（`OVER (PARTITION BY city)`），行数不变。
- 不写 `.over` 的聚合在 `with-column` 里自动走 `OVER ()`（全表广播）。

### 8.7 滑动窗口

```raku
say $df.with-column(col('amount').rolling-sum(3).alias('r3')).rows;   # 120.5 200.5 440.5 380 ...
say $df.column('amount').rolling-mean(3).to-list;
# (120.5e0, 100.25e0, 146.83..., 126.66..., 200e0, 170e0, 180e0, 150e0, 150e0, 142.5e0)
```

**关键点**

- `rolling-sum(w)` / `rolling-mean(w)` 是**前 w 行含本行**的窗口，不足 w 行时按已有行算。
- 要做「分区滑动」就 `rolling-sum(3, 'city')`（Series 上签名是 `rolling-sum(Int $w)`，分区版在 Expr 上）。

### 8.8 时间取整、月末、时区

```raku
say $df.with-column(col('ts').to-period('d').alias('day')).rows[0];
# [..., "2024-01-01 00:00:00"]
say $df.with-column(col('ts').period-end('d').alias('p_end')).rows[0];
# [..., "2024-01-01 23:59:59"]
say $df.with-column(col('ts').tz-convert('Asia/Tokyo').alias('tokyo')).rows[0];
# [..., "2024-01-01 10:00:00"]     ← 原本 09:00 UTC+8
say $df.with-column(col('ts').period-ordinal('d').alias('ord')).rows[0];
# [..., 1]
```

**坑**

- **周期码是单字母**：`y` `q` `m` `w` `d` `h` `t`（或 `min` / `s`）。写 `to-period('1d')` 会 die
  `unsupported period frequency '1d'; use one of ...`。
- `period-end('d')` 的 `23:59:59` 是**当天最后一秒**，不是下一天零点。

### 8.9 重采样

```raku
my $h = $df.resample("1h", :on<ts>).agg(col('amount').sum, col('id').count);
say $h.names;   # ("ts" "amount_sum" "id_count")
say $h.rows;
# ["2024-01-01 09:00:00", 200.5e0]  ← 09:00 与 09:15 合桶
# ["2024-01-02 10:00:00", 240e0]
# ...
```

**关键点**

- 桶标签是该桶的**起点**；同桶的行被聚合掉，行数变少。
- 空桶不会自动补 0 行（上例 09:00 那一桶有数据，而 10:00 没有就不出现）。
- 频率字符串同 8.8 的周期码（`10min`、`1h`、`d`）。

---

## 9. Series：单列运算

### 9.1 拿到一列

```raku
my $s = $df.column('amount');
say $s.elems;          # 10
say $s.count;          # 9  ← NULL 不计
say $s.to-list;        # (120.5e0, 80e0, 240e0, 60e0, 300e0, 150e0, 90e0, 210e0, Any, 75e0)
```

**关键点**

- `to-list` 保留 NULL（是 `Any`），要干净数据先 `drop-nulls`。
- Series 记着自己的来源 Frame 和列名（`$s.name` / `$s.frame`），所以能反查类型。

### 9.2 算术与比较

```raku
say $s.add(1).to-list;      # (121.5e0, 81e0, ...)  NULL 仍是 Any
say $s.gt(100).sum;         # 5（布尔列求和 = 计数）
```

**关键点**

- 加减乘除都有方法名（`add` / `subtract` / `multiply` / `divide` / `mod` / `power`），比较用 `eq` / `ne` / `gt` / `lt` / `ge` / `le`。
- 比较结果是一列 BOOLEAN Series，可以直接 `.sum` 数个数。
- **Series 不支持 `>` / `+` 这类运算符重载**：Raku 核心分派会把 Series 强制转成
  标量，写 `($s > 100)` 或 `($s + 1)` 会报一个**带指引的错误**
  （`use .gt/.lt/... for element-wise comparison`），改用 `.gt(100)` / `.add(1)` 即可。

### 9.3 聚合一列（0.53.0 起走 SQL）

```raku
say $s.sum;         # 1325.5e0
say $s.mean;        # 147.27777777777777e0
say $s.min;         # 60e0
say $s.max;         # 300e0
```

**关键点**

- 整数列 `sum` 给 `Int`，DECIMAL 列给 **`Rat`**（精确），DOUBLE 给 `Num`。
- 全 NULL 列或空集的 `sum` 是 `Int` 的 0（pandas 语义）；`min`/`max`/`mean` 是 `Any`。
- 浮点列里的 NaN 会被跳过（`FILTER (WHERE NOT isnan(...))`），所以 `sum` 不会变成 NaN；但 `count` 会把 NaN 也略过（当缺失）。

**边界**

- 文本/日期列可以 `min`/`max`（返回字符串），但 `sum`/`mean` 会 die `Duckula::X::Series`：
  `sum is undefined for Series 'city' of dtype 'VARCHAR'; cast it to a numeric type first (cast('city' => 'DOUBLE'))`。

### 9.4 统计

```raku
say $s.median;        # 120.5e0
say $s.std;           # 84.5787765603431e0
say $s.var;           # 7153.569444444443e0
say $s.quantile(0.5); # 120.5e0
say $s.nunique;       # 9
say $s.product;       # 8.8547256e+18
say $s.mode;          # 210e0   ← 每个值都只出现一次，取任意一个
```

**关键点**

- `median`/`std`/`var`/`quantile`/`nunique` 都是聚合，单次查询就出结果。
- `std` 是**样本标准差**（ddof=1 风格），和 pandas 默认一致。

### 9.5 空值

```raku
say $s.is-null.to-list;      # (False False ... True False)
say $s.drop-nulls.to-list;   # 9 个值
say $s.fill-nulls(:value(0)).to-list;
say $s.clip(0, 200).to-list; # NULL 保留，其余卡到 [0,200]
```

**关键点**

- Series 的 `fill-nulls` 只收 `:value`，**不接位置参数**（写 `$s.fill-nulls(0)` 会报 `Too many positionals passed`）。
- `is-null` / `not-null` 返回布尔 Series；`$s.is-null.sum` 就是空值个数。

### 9.6 字符串与时间访问器

```raku
say $df.column('city').str.upper.to-list;          # ("北京" "上海" ...)
say $df.column('city').str.contains('海').to-list; # (False True False ...)
say $df.column('ts').dt.year.to-list;              # (2024 2024 ...)
say $df.column('ts').dt.strftime('%Y-%m').to-list; # ("2024-01" ...)

# Frame 级：Expr 也能取日期分量 / 算周岁
say $df.with-column(col('ts').year.alias('年')).select(<id 年>).rows;
say $df.with-column(col('ts').month.alias('月')).select(<id 月>).rows;
say $df.with-column(col('ts').day.alias('日')).select(<id 日>).rows;
say $df.with-column(col('ts').age.alias('年龄')).select(<id 年龄>).rows;
```

**关键点**

- `.str` / `.dt` 只挂在 **Series** 上；Frame 级要用 Expr：`col('city').upper`。
- Expr 的日期分量：`col('ts').year` / `.month` / `.day`，以及周岁 `.age`（默认今天，也可传 `Date`）。
- 可用的 `.str`：`upper` `lower` `contains` `starts-with` `length`；`.dt`：`year` `month` `day` `strftime`。

### 9.7 按条件替换

```raku
say $s.where(col('amount') > 100, 0).to-list;
# (120.5e0, 0e0, 240e0, 0e0, 300e0, 150e0, 0e0, 210e0, 0e0, 0e0)
say $s.mask(col('amount') > 100, 0).to-list;
# (0e0, 80e0, 0e0, 60e0, 0e0, 0e0, 90e0, 0e0, Any, 75e0)
```

**坑**

- 条件要写 **Expr**。传一个算出来的布尔 Series（比如 `$s.gt(100)`）会 die
  `condition Series must come from the same Frame` —— 派生 Series 不属于原 Frame。
- NULL 行的条件视为假：`where` 不动它（末列 `Any`），`mask` 会把 NULL 留在原样。

### 9.8 去重、排序、计数

```raku
say $s.unique.to-list;        # 10 个值（NULL 只出现一次，在末尾）
say $s.sort.to-list;          # (60e0 75e0 80e0 90e0 120.5e0 150e0 210e0 240e0 300e0 Any)
say $s.value-counts.rows;     # ([60e0,1] [75e0,1] ... [300e0,1]) —— 不统计 NULL
```

**关键点**

- `sort` 把 NULL 放最后。
- `value-counts` 返回 **Frame**（值 + count），不是 Series。

### 9.9 指数加权与变化率

```raku
say $s.ewm(:alpha(0.5e0)).mean.to-list;
say $s.rolling(2).mean.to-list;      # (120.5e0, 100.25e0, 160e0, 150e0, ...)
say $s.expanding.mean.to-list;       # (120.5e0, 100.25e0, 146.83..., ...)
say $s.pct-change.to-list;           # (Any, -0.336..., 2e0, -0.75e0, ...)
```

**坑**

- `ewm` 的参数是 `Num`：写 `:alpha(0.5)` 会 die `expected Num but got Rat`，要写 `0.5e0`。
- `ewm()` 返回 `Duckula::Ewm` 对象，还得再调 `.mean`（或 `.sum`）。

### 9.10 系列索引

```raku
my $ix = $df.set-index('id').column('amount');
say $ix.index.to-list;     # (1..10)
say $ix.index.names;       # ("id")
```

**关键点**

- 没 `set-index` 时 `index.to-list` 是位置号 `(0..9)`。
- Series 的 `loc` 是**标签定位**，但返回的是 **1 个元素的 Series**，不是标量：
  `$ix.loc(3).to-list` 才是 `(第一个值,)`。

---

## 10. 缺失值、类型与清洗

### 10.1 去空行

```raku
say $df.drop-nulls.rows.elems;              # 9
say $df.drop-nulls('city', 'kind').rows.elems;   # 10 —— 只看这两列有没有空
```

**关键点**

- 不带参数 = 任意列为 NULL 就丢；带列名 = 只看这些列。
- 它不修改原 Frame，返回新 Frame。

### 10.2 填空值

```raku
my $filled = $df.fill-nulls('amount', :value(0));
say $filled.rows[8];    # [9, "上海", "C", 0e0, "2024-01-05 10:00:00"]
say $filled.names;      # ("id" "city" "kind" "ts" "amount")   ← amount 挪到最后
```

**坑**

- **必须指定列子集**。写 `$df.fill-nulls(:value(0))` 会对所有列 COALESCE，VARCHAR 和 INTEGER 撞一起：
  `Binder Error: Cannot mix values of type VARCHAR and INTEGER_LITERAL in COALESCE operator`。
- 被填充的列会**移到最后**，因为它走的是 `SELECT ... , coalesce(amount,0) AS amount`。要保序就自己 `select` 回来。
- `:strategy<mean>` 同样要带列子集。

### 10.3 改类型

```raku
say $df.with-column(col('id').cast('VARCHAR').alias('id_s')).dtypes<id_s>;   # VARCHAR
say $df.cast('id' => 'DOUBLE').dtypes<id>;                                  # DOUBLE
say $df.astype('amount' => 'BIGINT').dtypes<amount>;                        # BIGINT
```

**关键点**

- 列级用 `col(...).cast('类型')`；表级用 `cast(:列 => 类型)`，多个列就多 Pair。
- `astype` 是 `cast` 的别名（语义更接近 pandas）。
- 类型字符串就是 SQL 类型名：`VARCHAR` `BIGINT` `DOUBLE` `DECIMAL(18,3)` `TIMESTAMP` `BOOLEAN`。

**边界**

- 把文本转数值时，遇到非数字字符串会 die（DuckDB 的转换错误），不会静默变 NULL。

### 10.4 改列名、删列

```raku
say $df.rename('amount' => 'amt').names;   # ("id" "city" "kind" "amt" "ts")
say $df.drop('kind', 'ts').names;          # ("id" "city" "amount")
```

**关键点**

- `rename` 传 Pair；`drop` 传列名。
- 两个都是返回新 Frame；原始 Frame 不变（SQL 世界没有副作用）。

### 10.5 文本清洗

```raku
my $clean = $df.with-columns(
    col('city').upper.alias('city_u'),
    col('city').length.alias('len'),
    col('city').trim.alias('city_t'),
);
```

**关键点**

- Frame 级的字符串函数全在 Expr 上：`upper` `lower` `contains` `starts-with` `length`。
- 处理中文别用 `lower`/`upper` 当「大小写」语义，它只对 ASCII 有意义。
- `trim` 缺省只去空格（Tab/换行保留，和 `$s.str.strip` 同语义）；要按字符集去用
  `trim('_')` 或 `trim('_', ' ')`（多段会拼成一个字符集字符串），`ltrim` / `rtrim`
  （v0.57.0）只去一侧。

### 10.6 按阈值截断

```raku
my $trim = $df.with-column(case-when(col('amount') < 0, 0, col('amount') > 300, 300, :else(col('amount'))).alias('clamped'));
```

**关键点**

- `clip` 是 Series 方法；Frame 级用 Expr 的 `case-when` 或 `least`/`greatest`（后两者的签名按版本可能不同，最稳的是 `case-when`）。
- 截断不会改 NULL 行。

### 10.7 拼接字符串与生成本行主键

```raku
my $k = $df.with-columns(
    concat-str(col('city'), '-', col('kind')).alias('ck'),      # NULL 当空串
    col('city').str-cat('/', col('kind')).alias('ck2'),          # 方法形态，等价
    concat-str(col('city'), col('kind'), :sep('|')).alias('ck3'),# 分隔符版（concat_ws）
    uuid().alias('row_id'),                                      # 随机 UUIDv4
    uuid-v7().alias('row_id7'),                                  # 时间有序 UUIDv7
);
say $k.select(<ck ck2 ck3>).rows[0];   # ["北京-A", "北京/A", "北京|A"]
```

**关键点**

- `concat-str` 与 `str-cat` 都会跳过 NULL（不产生 "北京-" 这种尾巴），DuckDB 的
  `concat` / `concat_ws` 语义；`concat_ws` 只在非 NULL 段之间插分隔符。
- `uuid()` / `uuid-v7()` 是 DuckDB 原生函数，**每次执行重新生成**：直接
  `to-csv` / `to-excel` 落盘没问题；要多次读同一批主键就先 `to-table` 物化。
- 不要把这个 operator 叫 `cat` —— `Series.cat` 是 Categorical 访问器，名字会撞。

---

## 11. 重塑

### 11.1 宽表转长表

```raku
my $u = $df.select(<id city amount>).unpivot(<amount>, :index<id>);
say $u.names;      # ("id" "city" "variable" "value")
say $u.rows.elems; # 10
say $u.rows[0];    # [1, "北京", "amount", 120.5e0]

my $u2 = $df.select(<id city amount>).unpivot(<amount>, :index<id>, :!keep-nulls);
say $u2.rows.elems;   # 9 —— NULL 行被丢掉
```

**关键点**

- `:index` 指定不参与逆透视的列（相当于 pandas 的 `id_vars`）；没写的列都会被摊开。
- 摊开后的两列默认叫 `variable` / `value`，用 `:variable-name` / `:value-name` 改名。
- **默认保留 NULL 行**（与 pandas 的 `melt` 一致）；要丢就 `:!keep-nulls`。

### 11.2 长表转宽表

```raku
my $pv = $df.pivot(:on<kind>, :index<city>, :values<amount>, :agg<sum>);
say $pv.names;   # ("city" "A" "B" "C")
say $pv.rows;    # ["上海",300e0,80e0,Any] ["北京",270.5e0,240e0,75e0] ...
```

**坑**

- 参数名是 `:on`、`:index`、`:values`、`:agg` —— **不是** `:columns`。写成 `:columns` 会被 `reject-named` 抓住并 die。
- 同一格有多个值时，用 `:agg<sum>` 指定聚合（默认 `sum`）；不给 `:index` 的话所有非 `:on` 列都当索引。

### 11.3 交叉表

```raku
say $df.crosstab(:index<city>, :columns<kind>).names;   # ("city" "A" "B" "C")
say $df.crosstab(:index<city>, :columns<kind>).rows;
# ["上海",1,1,1] ["北京",2,1,1] ["广州",1,1,0] ["深圳",1,0,0]
```

**关键点**

- 默认 `:agg<count>`，所以空组合是 0；带 `:values<amount>, :agg<sum>` 时空组合是 NULL。
- `:normalize` 可给 `row`/`column`/`all` 做百分比。

### 11.4 带合计行的透视

```raku
my $pt = $df.pivot-table(:index<city>, :columns<kind>, :values<amount>, :agg<sum>, :margins);
say $pt.names;    # 末尾多一个 "All" 列
```

**关键点**

- `pivot-table` 与 `pivot` 同语义，多了 `:margins`（行列小计）和 `:fill-value`（空格补什么）。
- `:columns` 只能给一列，多列直接 die。

### 11.5 展开列表列

```raku
my $lists = $d.sql(q{select 1 as id, ['a','b']::VARCHAR[] as tags});
say $lists.explode('tags').rows;   # ([1,"a"] [1,"b"])
```

**关键点**

- 一个元素炸一行，其它列原样复制。
- **空列表不消失**：它变成一个 NULL 行（`[1, Any]`），因为 DuckDB 的 `unnest` 默认保留空行（`:recursive` 或 `unnest(...) ON` 才是别的行为）。要丢空列表就 `filter(col('tags').not-null)` 之后再看。




## 12. 写出去

### 12.1 存成 CSV / Parquet / JSON

```raku
my $df = $d.read-csv($csv);

say $df.to-csv($out_csv);        # 10 —— 返回写入行数，不是 Frame
say $df.to-parquet($out_parquet);
say $df.to-json($out_json);
```

**关键点**

- 三个方法的返回值都是**行数**（Int），链式调用就断了。
- 路径参数吃 Str；手上有 IO::Path 时 `.Str` 一下。
- 实现是 `COPY (<frame 的 SELECT>) TO 'path' (FORMAT ...)`，路径由 Duckula 自己转成 SQL 字面量，不用你转义。

**坑**

- 单引号路径在 Windows 上也没问题，但别自己拼 `COPY ... TO '$path'`，Duckula 的 `sql-literal` 会处理反斜杠。
- 写出去的是「当前 SELECT」的结果，不是快照：写完再对 `$df` 做过滤不会影响已写的文件。

### 12.2 存 Excel

```raku
my $book = $dir.add('out.xlsx').Str;
say $df.to-excel($book, :sheet<Orders>);   # 10
```

**关键点**

- XLSX 是 Duckula 自己写 OOXML（DuckDB 的 `COPY FORMAT XLSX` 不写表头，所以不能用）。
- 表头行一定会写，sheet 名默认 `Sheet1`。
- 读回来 `$d.read-excel($book, :sheet<Orders>)`。

**坑**

- 数值列是 IEEE double：`9007199254740993` 读回来会变 `9007199254740992`，超过 2^53 的整数别走 Excel。
- 尾部整行全 NULL 的行会丢失（阅读器看不到它们）。
- 混合类型列（比如 `code` 列前几行是数字、后面是字符串）会让原生 `read_xlsx` 的类型推断失败，Duckula 会退回纯 Raku 解析（v0.52.0 起）；这时整列是 VARCHAR。

### 12.3 进内存会话的表，再拿来 SQL

```raku
say $df.to-table('orders_t');    # 10 —— CREATE OR REPLACE TABLE
say $df.append-to('orders_t');   # 10 —— 追加同样 10 行（追加到已有表，不建表）

say $d.sql(q{select count(*) as n from orders_t}).rows;   # ([20],)
```

**关键点**

- `to-table` 建表或替换；`append-to` 只追加（表必须已存在）。
- 两个方法的参数都是**表名**，不是文件路径。
- 建好之后用 `$d.sql` 查，或者 `$d.read-sql-table('orders_t')` 拿回 Frame。

**坑**

- `append-to` 不检查 schema 是否一致，列顺序对不上会静默错位。新增列先 `to-table` 重建。

### 12.4 手工插几行

```raku
$df.to-table('orders_t');

say $d.insert('orders_t', ((99, '测试', 'A', 10.5e0, '2024-02-01 00:00:00'),));  # 1
say $d.sql(q{select count(*) as n from orders_t}).rows;                          # ([11],)

say $d.execute(q{update orders_t set city = 'x' where id = 99});                 # 1
```

**关键点**

- `insert` 的第二个参数必须是「行的 **List** 字面量」：`((1,'a'), (2,'b'))`。
- 列按建表顺序给，不给列名。
- `execute` 用于 UPDATE / DELETE / DDL，返回影响行数。

**坑（非常重要）**

- 写成数组而不是 List：`$d.insert('t', [[98, '测试', 'A', 10.5e0, '2024-02-01']])`
  会报 `Could not convert string '测试' to INT64` —— Raku 把 Array 当「单值行」处理，列全错位。
  记住口诀：**行用圆括号的 List，表用方括号的 Array 当列名，不要反过来**。

### 12.5 写进 .duckdb 文件

```raku
my $db = $dir.add('analytics.duckdb').Str;

say $df.to-sql('orders', :db($db));            # 10 —— 挂载 → 写（写完后仍挂着 duckula_ext）
say $d.read-sql-table('orders', :db($db)).elems; # 10

say $d.read-sql(q{select * from duckula_ext.orders where amount > 100}, :db($db)).elems;  # 要写全名
# 同一个文件不要同时挂两个别名；换个别名就读另一个库文件：
# say $d.read-sql(q{select * from my.orders}, :db($other_db), :alias<my>);
```

**关键点**

- `to-sql` 是 pandas 的 `to_sql` 语义：**写库**，不是「转成 SQL 文本」。要 SQL 文本用 `relation-sql`。
- `:if-exists<append>` 追加；`:if-exists<replace>` 重建；不给则遇到已有表报错。
- `read-sql(:db)` / `read-sql-table(:db)` 也走挂载，默认别名是 `duckula_ext`，所以 SQL 里写全名。
- 写完之后库**不会自动卸载**，仍以 `duckula_ext` 挂着；不想留就用 `$d.detach-db('duckula_ext')`。
- 同一个库文件**不能**同时用两个别名挂着（`Unique file handle conflict`）；要换别名就先 `detach`，或者读另一个文件。

**坑**

- `$d.create-table('extra.tt2', $df)` 会把整个字符串当**一个**标识符，结果建在 `main` 里一张叫 `extra.tt2` 的表；要在挂载库里建表，用 `$d.sql(q{CREATE TABLE ex.ct AS SELECT ...}, :unsafe)` 自己写全名。

### 12.6 Arrow IPC

```raku
say $df.write-ipc($ipc, :format<file>);   # Nil —— 不返回行数
my $buf = $df.ipc-buf;                    # Buf，可以直接发给别的进程

say $d.read-arrow($ipc).elems;            # 10
say $d.describe-arrow($ipc)<rows>;         # 10
```

**关键点**

- 有 arrow 扩展时走 DuckDB 原生 `to-arrow-ipc`；没有扩展时退回纯 Raku 编码（`Arrow::IPC`）。
- `DUCKULA_ARROW_RAKU=1` 强制纯 Raku 路径，用来对比两种实现的输出。
- 读 Arrow 有缓存：按「路径 + 字节数 + mtime/ctime」失效，`$d.arrow-cache-stats` / `$d.clear-arrow-cache` 管理。

**坑**

- `write-ipc` 返回 Nil，写 `$df.write-ipc($p).Int` 会立刻炸。
- `describe-arrow` 返回 **Hash**（`format` / `fields` / `rows` / `batches`），`fields` 里是 Arrow::IPC 的字段对象，别整份 `raku`。
- `read-arrow($p, :name<imp>)` 在 v0.52.0 起会检查撞名：目标表/视图已存在就 die，不会静默替换。

## 13. 直接写 SQL 与 LazyFrame

### 13.1 在 Frame 上写 SQL

```raku
say $df.sql(q{select city, count(*) as n from self group by city}).rows;
# (["北京",4] ["上海",3] ["深圳",1] ["广州",2])

say $df.sql(q{select id from self where amount > ? order by id}, 100).elems;  # 5
say $df.sql(q{select * from self where amount > ? limit ?}, 100, 2).rows;
# ([1,"北京","A",120.5e0,"2024-01-01 09:00:00"], [3,"北京","B",240e0,"2024-01-02 10:30:00"])
```

**关键点**

- `self` 就是**这个 Frame** 当前的数据（它自己的 relation-sql 被包成子查询）。
- 参数用 `?` 依次绑定，绑定走 DuckDB 的 prepared statement，不会有注入。
- 返回值还是 Frame，可以接着 `.filter` / `.rows`。

**坑**

- `$d.sql`（Session 层）里**没有** `self`：写 `from self` 会报 `Catalog Error: Table with name self does not exist`。要用 `self` 就用 Frame/LazyFrame 上的同名方法。

### 13.2 relation-sql：看它到底会执行什么

```raku
say $df.relation-sql;
# SELECT * FROM read_csv_auto('...\orders.csv')
```

**关键点**

- Frame 是「一层层套 SELECT」：每步算子都会给 SQL 加一层子查询，所以链越长，嵌套越深（但 DuckDB 会自己拆）。
- 调试慢查询时，把它复制到 `$d.sql` 里加 `EXPLAIN` 跑一遍最快。

### 13.3 Session 层的只读守卫

```raku
say $d.classify(q{SELECT 1});       # ("SELECT",)

my Str $error = '';
try {
    $d.sql(q{create table zz as select 1});
    CATCH { default { $error = .message } }
}
say $error.contains('not read-only');   # True

$d.sql(q{create table zz as select 1}, :unsafe);   # 返回 Frame；DDL 结果别再去查询
say $d.execute(q{create table zz2 as select 1});    # 1（受影响行数）
```

**关键点**

- `$d.sql` 默认只读：非 SELECT 的语句在解析阶段就被拦下（`classify` 决定）。
- 要写就走三条路：`:unsafe` / `:!strict`、`$d.execute`、或者写 API（`create-table` / `insert` / `to-sql` / `to-table`）。
- `$d.execute` 不返回 Frame，返回受影响行数。

**坑**

- 只读拦截是**按语句类型**，不是按有没有副作用：`call`、`pragma` 之类的语句同样会被挡，需要 `:unsafe`。

### 13.4 挂载别的库

```raku
my $path = 'blk-out.duckdb';
my $alias = $d.attach-db($path, 'ex');   # "ex"
say $d.list-dbs;                          # List of Hash: name/path/read-only/type
$d.detach-db('ex');
```

**关键点**

- `attach-db` 返回别名（Str）；不传就用文件名。
- `list-dbs` 返回 **List of Hash**（内存库、system、temp 都在里面），不是 Frame。
- 挂上之后 SQL 里写 `ex.表名`；`select * from ex.t` 不用再 `$d.sql` 之外的特殊处理。

**坑**

- `detach-db` 之后原来的 Frame 还能读（它的 SQL 是自包含的），但引用了 `ex.*` 的视图会坏掉。

### 13.5 LazyFrame：先攒计划再执行

```raku
my $l = $d.scan-csv($csv);       # 不读数据，只拿到计划
say $l.names;                    # ("id","city","kind","amount","ts")

$l.filter(col('amount') > 100)
  .with-column((col('amount') * 1.1).alias('taxed'))
  .group-by('city')
  .agg(col('taxed').sum.alias('t'))
  .explain;
```

`explain` **返回一个 Str**（不打印），所以要么 `say ...explain`，要么存起来看。它是
`计划：`（缩进树）和 `SQL：`（**一条扁平 SQL**）两段；查询里有绑定参数时还会多一段 `参数：`。

**关键点**

- Frame 每步套一层 SELECT；LazyFrame 攒应用器，`collect` 时融合成一条语句（过滤 + 派生 + 聚合一次下推）。
- `collect` 返回 Frame；之后可以继续用 Frame 算子，也可以用 LazyFrame 的 `to-*` 系列（不 collect 也能写）。
- `scan-csv` / `scan-parquet` 是惰性入口。

**坑**

- LazyFrame 没有 `rows` / `head` / 索引：想看数据就 `collect`（或者 `show` 会提示你 collect）。
- 惰性查询里 `?` 的参数是常量折叠到计划里的（`explain` 的 `参数：` 段能看到），不是执行期绑定。

### 13.6 临时视图的生命周期

```raku
my $r = $df.sql(q{select * from self where amount > 100});
say $r.view-refs;                             # ["__duckula_view_1"]
say $d.view-ref-count($r.view-refs[0]);       # 1

$d.drop-views;                                # 返回 Nil；活引用保护，不删
say $r.rows.elems;                            # 仍然能读
```

**关键点**

- Frame 构造时会 `CREATE VIEW __duckula_view_N`，并把引用登记到 Session 的台账；销毁时释放。
- `drop-views` 只删计数为 0 的视图（默认保护活引用）；`drop-views(:force)` 无视保护。
- `discard-view($name)` 立刻删一个并摘台账（LazyFrame 的守卫失败时会用到）。

**坑**

- 长脚本里 Frame 一直活着，视图就一直不删；要早释放就 `$d.drop-views(:force)` 之后别再碰旧 Frame。

### 13.7 SQLite：直读直写 .db 文件（v2.0.0）

```raku
# 写：先造一个 SQLite 文件（可写挂载 + 建表）
my $db  = 'blk-out.sqlite';
my $src = $d.sql(q[SELECT 1 AS id, 'a' AS city UNION ALL SELECT 2, 'b']);
say $src.to-sqlite('orders', :db($db));

# 读：默认只读挂载，别名 duckula_sqlite
say $d.read-sqlite-table('orders', :db($db)).elems;
say $d.read-sqlite('select * from duckula_sqlite.orders where id > ?', 1,
                   :db($db)).rows;
say $d.scan-sqlite-table('orders', :db($db)).collect.rows;

# 追加写：fail / replace / append 三态
say $src.to-sqlite('orders', :db($db), :if-exists<append>);

# 手动挂载 / 卸载（同一个文件换别名前先 detach）
$d.detach-sqlite('duckula_sqlite');
$d.attach-sqlite($db, 'k', :read-only);   # 返回 "k"
$d.detach-sqlite('k');
```

**关键点**

- 第一次用会 `INSTALL sqlite`（联网下载，之后走 `~/.duckdb/extensions` 缓存）；
  离线环境用 `ensure-sqlite($d, :!install)` 只尝试 `LOAD`。
- 路径走 `sql-literal`，别名/表名走 `quote-ident`；沙箱会话拒绝挂载。
- 默认别名 `duckula_sqlite`，和 DuckDB 外部库的 `duckula_ext` 分开，两个可以同时挂。
- 同一别名下先读后写会自动切到可写，不用手动 `detach`。
- SQLite 没有 `LIST` / `STRUCT` / `MAP` / `UNION` / `ARRAY`；`to-sqlite` 会在写入前
  拒绝这些列，需要先 `cast` 成 JSON/VARCHAR。`DECIMAL` 等标量按 SQLite 动态类型
  落成 `VARCHAR`。

**坑**

- 同一个 SQLite 文件换别名挂载会被拒绝（避免 SQLite 层开第二个句柄）；
  要换别名先 `detach-sqlite` 原别名。
- `append` 指向不存在的文件会直接报错，不会创建空库；用 `replace` 建新文件。
- Windows 通过 `\\wsl.localhost\...` 直接读 WSL 里的 `.db` 会撞 SQLite 锁
  （`database is locked`），先复制到本地盘再读。

## 14. 常见坑

| 症状 | 原因 | 解法 |
|---|---|---|
| `Undeclared routine: col` | 忘了 `use Duckula::Expr` | 每个用表达式的文件都 `use Duckula::Expr;` |
| `Cannot resolve caller Real(Duckula::Series: )` | Series 没重载 `>` / `<` | 用 `.gt` / `.lt` / `.eq` 等方法 |
| `No function matches ... 'corr(VARCHAR, BIGINT)'` | `corr`/`cov` 默认取所有列 | 传 `corr(:columns(<id amount>))` |
| `Binder Error: Cannot mix values of type VARCHAR and INTEGER_LITERAL` | `fill-nulls(:value(0))` 没给子集，整表填 | `fill-nulls('amount', :value(0))` |
| 填完 NULL 列跑到最后 | `fill-nulls` 重写该列 | 在意列序就 `select` 重新排 |
| `where` 之后数值列变成字符串 `"0"` / NULL 列留 Any | `where` 是**整行替换**，缺省值按字符串广播 | 只想改一格就用 `with-column(case-when(...))` |
| `already has a window clause; apply .over() once` | 对已经带窗口的 `cum-sum` 再 `.over` | 分区累计写 `cum-sum('city')` |
| `shift() needs a non-zero offset` | `shift(0)` | 用 `lag-default(col(...), :default(0))` |
| `unsupported period frequency '1d'` | 周期码写成了 `'1d'` | 用单字母码：`d` / `h` / `m` / `w` / `q` / `y`，分钟是 `min` |
| `Type check failed ... expected Num but got Rat` | `ewm(:alpha(0.5))` 传了 Rat | `ewm(:alpha(0.5e0))` |
| `condition Series must come from the same Frame` | `Series.where` 传了派生 Series | 条件用 Expr：`$s.where(col('amount') > 100, 0)` |
| `concat: unknown named argument(s): axis` | `concat` 不支持 `:axis` | 竖向拼接默认就是它唯一的行为 |
| `Could not convert string 'x' to INT64` | `insert` 传了 `[[...]]` 而不是 `((...),)` | 行用 List 字面量 |
| `write-ipc` 的返回值是 Nil，`.Int` 报错 | 它是纯副作用方法 | 别接返回值，需要行数就用 `$df.elems` |
| `describe-arrow` 打出来一大堆对象 | 它返回 Hash 且 `fields` 是对象 | 只取 `<format>` / `<rows>` / `<batches>` |
| `list-dbs.rows` 报 `No such method rows` | `list-dbs` 返回 List of Hash | 直接 `say $d.list-dbs.map(*.<name>)` |
| `to-sql` 没有返回 SQL 文本 | `to-sql` 是「写库」 | 要文本用 `relation-sql` |
| `statement is not read-only (... CREATE)` | `$d.sql` 默认只读 | `:unsafe` 或写 API |
| `create-table('ex.t', ...)` 建出个怪名字 | 点号被当成表名一部分 | 挂载库建表用 `$d.sql(q{CREATE TABLE ex.t ...}, :unsafe)` |
| `read-arrow: object 'x' already exists` | v0.52.0 起 `:name` 不许撞名 | 换个 `:name`，或先 `drop-views`/删表 |
| 沙箱会话里连读文件都失败 | `:sandbox` 切断整个文件系统 | 用 `Duckula::Session.new(:!sandbox)` |
| 分组/透视/`apply` 的行序每次不一样 | DuckDB 并行执行，不保证顺序 | 断言前 `sort-values`，脚本里也别依赖顺序 |
| `cast('city' => 'BIGINT')` 建的时候不报错 | 类型转换是**求值期**校验 | 建完立刻 `.rows` 或 `.elems` 试一下 |
| 大整数从 Excel 读回来差 1 | xlsx 数值是 IEEE double | 超过 2^53 的整数走 CSV/Parquet |

## 15. 造表与特征工程（v2.4.0）

这一节对应 pandas 的 `DataFrame(...)` / `get_dummies` / `cut` / `qcut` /
`interpolate` / `assign` / `T` / `nunique` / `to_markdown` / `factorize`。
eager 与 `lazy` 两条路径都有同样方法，下面只演示 eager。

### 15.1 从 Raku 值造一张表

```raku
my $f = $d.frame(
    [{ city => '北京', amount => 120.5 },
     { city => '上海', amount => 80 },
     { city => '广州', amount => 60 }]
);
say $f.shape;   # (3 2)
```

也可以用「列名 + 行」：`$d.frame(<a b>, ([1, 'x'], [2, 'y']))` —— 注意
`[[1,'x'],[2,'y']]` 在 Raku 里是**平坦**的，嵌套要写 `([1,'x'],)`。

### 15.2 独热编码

```raku
my $X = $df.get-dummies('city', :prefix<city>);
say $X.names.List;   # 原列在前，独热列按取值排序追加
say $X.column('city_北京').to-list;
```

### 15.3 分箱

```raku
my $b = $df.cut('amount', :bins(3), :labels(<低 中 高>), :name<档位>);
say $b.column('档位').to-list;   # (低 低 高 中 ... )，NULL 仍是 Any
```

`qcut(:q(4))` 是按分位点切；分位点重合（列里不同值不够）时会报错，和
pandas 的 “Bin edges must be unique” 一致。

### 15.4 插值与按名加列

```raku
my $filled = $df.interpolate('amount');          # 中间的空洞线性补上
my $scaled = $df.assign(('double' => col('amount') * 2));
say $scaled.column('double').to-list;
```

`assign` 的值可以是标量、`Expr`，或 `-> $fr { ... }` 形式的 Callable；
同名会覆盖原列。

### 15.5 转置、去重计数与 Markdown

```raku
say $df.nunique;                                  # {city => 4, amount => 9, ...}
say $df.head(3).to-markdown;                      # 直接贴进 issue
say $df.head(4).transpose.names.List;             # (index 0 1 2 3)
```

`transpose` 的列名固定是 `index` + 行号，值统一转成字符串；行数超过
`:max-rows` 会报错，避免不知不觉把大表转成一个宽到没法看的帧。

### 15.6 类目编码

```raku
my $fac = $df.column('city').factorize;
say $fac<codes>;      # (0 1 2 1 0 ...)
say $fac<uniques>;    # (北京 上海 广州)
```

`factorize(:sort)` 先按值排序再编号；NULL 的 code 是 `-1`。

---

## 16. 速查表

**入口**

```raku
use Duckula;                 # duckula() / Session / Frame / Series
use Duckula::Expr;           # col / lit / case-when / coalesce / lag-default
use DB::DuckDB;              # 持久化会话要自己开连接
my $d  = duckula;            # 内存会话
my $db = Duckula::Session.new(:conn(DB::DuckDB.new(:path<file.duckdb>)));   # 持久化
```

**Session**

| 目的 | 写法 |
|---|---|
| 读文件 | `read-csv` / `read-parquet` / `read-json` / `read-excel` / `read-arrow` / `read-sql-table` / `read-sql` |
| 惰性入口 | `scan-csv` / `scan-parquet` / `scan-json` / `scan-excel` / `scan-sql-table` |
| 写 | `create-table` / `insert` / `execute` / `to-table` / `to-sql` |
| 库 | `attach-db` / `detach-db` / `list-dbs` |
| SQL | `sql`（只读）/ `sql(:unsafe)` / `execute` / `classify` |
| 视图 | `drop-views(:force)` / `retain-views(@names)` / `release-views(@names)` / `view-ref-count(name)` / `discard-view(name)` |
| 生命周期 | `close` / `closed` / `sandboxed` |

**Frame 取数据**

| 目的 | 写法 |
|---|---|
| 形状 | `.shape` / `.elems` / `.size` / `.empty` |
| 列名/类型 | `.names` / `.dtypes` / `.schema` / `.dtype-of('x')` |
| 行 | `.rows` / `.[0]` / `.head(n)` / `.tail(n)` |
| 单列 | `.column('x')` / `$df<x>` / `$df[0]` |
| 看 | `say $df`（gist）/ `.info` / `.describe` |
| 进 SQL | `.sql(q{... from self})` / `.relation-sql` |

**Frame 选行选列**

`.select` / `.filter` / `.with-column` / `.with-columns` / `.drop` / `.rename` / `.head` / `.tail` / `.slice` / `.iloc` / `.loc` / `.xs` / `.unique` / `.sample` / `.nlargest` / `.nsmallest`

**分组连接**

`.group-by(...).agg(...)` / `.group-by(...).transform(...)` / `.agg(...)`（全表）/ `.join(...)` / `.merge-asof(...)` / `.concat(...)`

**排序窗口**

`.sort-values` / `.rank` / `.shift` / `.diff` / `.cum-sum` / `.rolling-sum` / `.rolling-mean` / `.over('city')` / `.resample(freq, :on<ts>)`

**缺失/类型**

`.drop-nulls` / `.fill-nulls` / `.cast` / `.astype` / `.is-null` / `.not-null` / `.coalesce`

**重塑**

`.unpivot(...)` / `.pivot(...)` / `.crosstab(...)` / `.pivot-table(...)` / `.explode(...)`

**Series**

| 目的 | 写法 |
|---|---|
| 取值 | `.to-list` / `.[i]` / `.head` / `.tail` |
| 聚合 | `.sum` `.mean` `.median` `.std` `.var` `.min` `.max` `.count` `.nunique` `.quantile(p)` |
| 变换 | `.abs` `.round` `.clip` `.cum-sum` `.rolling(n)` `.expanding` `.ewm(:alpha(0.5e0))` `.pct-change` |
| 比较 | `.gt` `.lt` `.eq` `.between(a,b)` `.isin(...)` |
| 字符串 | `.str.upper` `.str.contains` `.str.starts-with` `.str.length` |
| 时间 | `.dt.year` `.dt.month` `.dt.strftime('%Y-%m')` |

**dtype 对照（`.rows` 里看到的 Raku 类型）**

| DuckDB 类型 | Raku |
|---|---|
| TINYINT / SMALLINT / INTEGER / BIGINT / HUGEINT | Int |
| FLOAT / DOUBLE | Num（`120.5e0`） |
| DECIMAL(p,s) | Rat（精确） |
| VARCHAR | Str |
| BOOLEAN | Bool |
| DATE / TIMESTAMP / TIME | Str（`"2024-01-01 09:00:00"`） |
| LIST / MAP / STRUCT | List / Hash / Hash |

**环境变量**

| 变量 | 作用 |
|---|---|
| `DUCKULA_ARROW_RAKU=1` | 强制纯 Raku 解 Arrow IPC（对比原生路径） |
| `DB_DUCKDB_NO_COLUMN_VIEW=1` | 关掉 ColumnView，全部走 rows 解码（排错用） |

**异常类**：`Duckula::X::Frame`（算子/参数/类型错误）、`Duckula::X::Series`（Series 层错误）、`Duckula::X::SQL`（SQL 分类/守卫）；底层 DuckDB 的错误以 `DB::DuckDB::Error` 冒出来（例如 `Binder Error`）。

---

真值仍以 `ARCHITECTURE.md`（设计取舍与内部机制）和 `HANDOFF.md`（当前状态与踩坑）为准；本书只把它们翻成「想干一件事时怎么写」。
