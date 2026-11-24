# Duckula 交接说明（2026-11-24）

交接对象：接手继续做 Duckula（Raku 的 DataFrame 库，DuckDB 做执行引擎）的同学。
写这份的原因是作者额度快用完，剩下的事没做完。**下面每一项都是可独立执行的**，
不需要先读完整份 `ARCHITECTURE.md`。

---

## 0. 一句话现状

`~/duckula`（Windows: `C:\Users\Admin\duckula`）在 **v0.36.2**，已推送 gitee，
工作区干净、全套测试 45 文件 **1639 项 0 失败**。上一轮做完的是"不该搬数据的地方
别搬"（`elems` / `shape` / `size` / `empty` / `gist` / `column`）。
**最大的性能窟窿还在 `$df.rows`**，以及刚出的上游变更需要跟进（见 §1）。

| 项 | 值 |
|---|---|
| 仓库 | `C:\Users\Admin\duckula`（git bash 里 `~/duckula`） |
| WSL 镜像 | `~/duckula`（Ubuntu，**需手动同步，不自动跟随**） |
| 远端 | `https://gitee.com/skyter10086/duckula.git`，分支 `master` |
| HEAD | 见 `git log --oneline -1`（0.36.2 `200e2a7` 之后只有文档提交，代码未变） |
| 版本链 | 0.35.3 `63b6517` → 0.35.4 `9478756` → 0.35.5 `303c759` → 0.36.0 `8119335` → 0.36.1 `45b8878` → 0.36.2 `200e2a7` |

**约定（作者明确要求，别破）**：每次改动都递增 `META6.json` + `lib/Duckula.rakumod`
里的 `$VERSION`（这俩漏一个就会出现"装的还是老版本"）；README 的「状态」段加一条；
`ARCHITECTURE.md` 加一节（现有最后一节是 §8.43，接着往下编 §8.44）。
推送后单独核对 `git rev-parse HEAD` 与 `git rev-parse origin/master`。

### 另有一份交接，先看它再动手

`C:/Users/Admin/rakuish/docs/HANDOFF-2026-11-24-arrow.md`（2026-11-24 18:40 写的，
覆盖面是 **Rakuish + DB::DuckDB + Duckula 三仓库的 Arrow 数据通路**）。两份不冲突，
但**重叠在一处**，动手前务必对齐：

- 那份的"唯一待办：C data 逐层读旁路"要解决的瓶颈，就是本文 §2 的 `Frame.rows`
  物化（50 万行 `.arrow` 13.1 s 里有 ≈6 s 花在 `Frame.rows`）；
- 它走的是「从 `Result` 的 ColumnView 按列直接读 C 数据、绕开行 Hash」；本文 §2 走的是
  「让 `rows` 惰性化」。**同一个病，两种药 —— 选一种，别两条线并行改**。
- 它里面写的 Duckula 基线（`200e2a7` / 43 文件 1616 项）是 18:40 时点的快照，已过期：
  现在是 `872a62f` / **45 文件 1639 项**。

---

## 1. P0：跟进 DB::DuckDB 1.3.1 的 DECIMAL 修复（刚发生，必须做）

**上游改了什么**（`C:\Users\Admin\DB-DuckDB`，commit `a5939ab`，作者本人在
2026-11-24 17:46 提交，版本 1.3.0 → 1.3.1）：

128 位的 HUGEINT / DECIMAL 由两个 64 位字拼成，低字权重两种情况相同，
**高字不同** —— 旧实现把高字当无符号读，于是负数全错：

```
(-0.0001)::DECIMAL(20,4)  →  34028236692093846346337460743176821.1455   （应为 -0.0001）
(-1)::HUGEINT             →  340282366920938463463374607431768211455    （应为 -1）
```

修法是高字先减 `2**64` 做符号扩展，`UHUGEINT` 保留无符号读法。
`Result.row` / `Result.hashes` 走 DuckDB 文本转换一直是对的，**只有从 ColumnView
物化列才会踩到** —— 而 Duckula 的 `Frame.rows` 正是这条路径。

**本机实测（Windows，DB::DuckDB 已是 1.3.1）**：`rows` 回 `([-0.0001, -1],)`，
正确。也就是**代码不用改，但依赖声明欠了一次提级**：

```raku
# META6.json 第 27 行，现在写的是
"DB::DuckDB:ver<1.2.2+>",
# 应改成（1.3.0 及以前会让负 128 位数静默变成天文数字）
"DB::DuckDB:ver<1.3.1+>",
```

配套要做两件事：

1. **补一条回归**，把这个正确性钉在 Duckula 侧（别只信上游的 `t/03-types`）。
   建议新增 `t/45-decimal-128.rakutest`，正负各一组，真值用 `cast(... as varchar)`：

   ```raku
   use Test;
   use Duckula;
   plan 6;
   my $d = duckula;
   my $f = $d.sql(q{select (-0.0001)::DECIMAL(20,4) as d, (-1)::HUGEINT as h,
                            (1)::UHUGEINT as u, (-12.5)::DECIMAL(38,2) as big});
   is-deeply $f.rows, [[-0.0001.Rat, -1, 1, -12.5.Rat]], '负数 128 位按补码还原';
   is $f.column('d').to-list.List.[0], '-0.0001', 'ColumnView 文本形式';
   # ……再加 cast as varchar 的真值比对、最大正数边界、NULL 混合
   ```

2. 写完跑 `t/28-io`（xlsx 会写 Decimal）+ 全套，确认没连带打坏别的东西。

顺带说明：`DB-DuckDB` 那个仓库里有一份**未提交的 `HANDOFF.md` 修改**，不是你的事，
别顺手提交或覆盖。

---

## 2. P1：`$df.rows` 是现在最大的一块（建议下一步就做）

`rows` / `to-list` 会把整表逐值 boxing 成 Raku 标量，这是唯一"全列 + 全行 + 全类型"
的入口。实测（WSL moar-2026.11，数据在 DuckDB 内存表）：

| 做法 | 20 万行 × 5 列 | 20 万行 × 36 列 |
|---|---|---|
| DuckDB 里 `sum(id)` | 0.05 s / +2 MB | — |
| `$df.column('c0')`（已优化） | — | **0.317 s / 486 MB** |
| `$df.arrow` 只读一列 buffer | 0.21 s / +14 MB | 0.263 s / +0 物化 |
| `$df.rows` | 5.10 s / +176 MB | **16.67 s / 1385 MB** |

结论：慢的不是算子（DuckDB 0.05 s），是"把 100 万个值变成 Raku 对象"。
polars 快是因为自研引擎 + Arrow 布局 + 无 GIL 的 Rust 循环，**Duckula 的引擎层换
Arrow 是零收益**（DuckDB 已有优化器、并行、向量化）。所以方向只有一条：

**把 `rows` 改成惰性行视图** —— 语义不变（`$df.rows` 仍能 `elems` / 索引 / 迭代），
但只有真的取到第 i 行才构造那一行（或按 chunk 批量构造）。关键代码：

- `Frame.rakumod:125` `!rows-from-views`（现在一次性解全部）
- `Frame.rakumod:144-158` `!decode-column`（DECIMAL→Rat / 整数→Int 的还原，
  惰性化之后这段逻辑要能按 chunk 复用）
- `Frame.rakumod:167` `method rows`
- 诊断计数 `our $MATERIALIZATIONS`（`Frame.rakumod` 顶部，测试靠它断言"没搬数据"）

注意生命周期坑：ColumnView 的指针属于 `Result`，`Result` 释放就悬空。
`Duckula::Arrow` 现在靠"持有 result + `free`"管，惰性行视图也要照做
（持有 `$!result`，别在 `free` 之后还被访问）。

可接受的次优方案：`rows` 返回的容器实现 `AT-POS` / `iterator`，内部走
`SELECT * FROM (rel) LIMIT 1 OFFSET n`（**慢，每行一次查询，只适合"取几行"**）
或 Arrow chunk 批量解码（推荐后者，一次 2048 行）。

---

## 3. P2：Series 的类型还原（已知差异，t/44 已锁住现状）

`Frame.rows` 走 `!decode-column`，会把 DECIMAL 的十进制字符串还原成 `Rat`、
HUGEINT 还原成 `Int`；但 `Series`（`Frame.column` 返回的）直接透传
`ColumnView.to-list`，**DECIMAL / HUGEINT 出来是字符串**：

```raku
$f.column('d').to-list   # ("-0.0001",)   ← 字符串
$f.rows                  # (-0.0001,)     ← Rat
```

`t/44-column-projection.rakutest` 最后一项就锁着这个现状，注释写明"等 Series 统一
类型还原时改这一条"。要做的是把 `!decode-column` 的逻辑抽成可复用的解码器，
`Series.to-list` 也过一遍；改完记得把那条断言从"字符串"改成 Rat，并同步
`ARCHITECTURE.md` §8.43 的备注。

建议时机：等 §2 的 chunk 解码器做出来，两者共用同一份代码，别改两遍。

---

## 4. P3：WSL moar-2026.11 上 `t/40-ipc-bounds` 段错误（未解决）

`t/40-ipc-bounds` 在 WSL **moar-2026.09 全绿，moar-2026.11 段错误**。查到一半被打断，
当时的假设是 Arrow::IPC 0.1.2 与新版 MoarVM 的 CArray 边界处理有冲突，**没验证**。
复现：

```bash
wsl -d Ubuntu -e bash -lc 'cd ~/duckula && cp -r /mnt/c/Users/Admin/duckula/lib/. lib/ \
  && ~/.rakubrew/versions/moar-2026.11/bin/raku -Ilib t/40-ipc-bounds.rakutest'
```

先确认是「越界读被新版抓出来」（测试本身写得不对，好事）还是「MoarVM 回归」。
如果是前者，改测试；如果是后者，报给 rakudo，并在 README 的后端要求里注明
"moar-2026.11 的 ipc-bounds 待查"。

---

## 5. 已经做完的事（别重做）

| 版本 | 改动 | 效果 |
|---|---|---|
| 0.35.3 | `elems` 改 `count(*)` | 100 万行 × 4 列 12.29 s → 0.055 s |
| 0.35.4 | `shape`/`size` 复用；`empty` 改 `LIMIT 1` 存在性探测 | 300 万行 CSV 0.070 s（比 `count(*)` 的 0.100 s 更便宜） |
| 0.35.5 | `gist` 按 pandas 截断（前 5 行 + `… N more rows` + `[N rows x M columns]`，阈值 60） | 100 万行 10.49 s → 0.025 s |
| 0.36.0 | `read-arrow` 默认交给 DuckDB 读，纯 Raku 解码降级兜底 | 5 万行 × 3 列 2.75 s → 8 ms |
| 0.36.1 | ExcelWrite 的 `crc32` 复用 `Compress::Zlib::Raw` 导出的实现 | 修掉 `zef install .` 的 `zlib rc=-3`（双 zlib 实例） |
| 0.36.2 | `column()` 内部查询收窄成 `SELECT "x" FROM (rel)` | 36 列 0.485 s/592 MB → 0.317 s/486 MB |

对应回归：`t/41-elems-count`（30）、`t/42-gist-truncate`（33）、`t/43-excel-zlib`（8）、
`t/44-column-projection`（15）。档案：`ARCHITECTURE.md` §8.38–§8.43。

**明确不要动的**：算子层（filter/join/groupby 一律翻译成 SQL 交给 DuckDB，
别在 Raku 里重写）、`Series` 的聚合方法（`$s.sum` → `$!view.sum` → `SELECT sum(x)`，
已是最优，退回 Raku 循环会慢两个数量级）。

---

## 6. 踩过的坑（省你半小时起步）

- **`CATCH` 块自身的值是 `Nil`**，写在方法末尾会让方法静默返回 `Nil`（症状：
  `.column('a').add(...)` 变成 `Nil` 而不报错）。必须显式 `return`。已记在 §8.43。
- **别用 `IO.dir(:recurse)` 扫安装目录**，本机实测没真递归（`~/.zef/store` 只回
  113 项、`~/.rakubrew` 只回 8 项）。
- **`$dist.content($key)` 返回的是 IO::Handle**，不是路径；要 `.path.absolute` 并 close。
- **nullable BIGINT 的 `.value` 不可靠**（曾偶发读成 0），计数统一
  `CAST(count(*) AS VARCHAR)` + `.value.Int`。
- **`DB_DUCKDB_NO_COLUMN_VIEW=1`** 会整体关掉 ColumnView，`Frame` 会退回
  `$res.arrays`（大量 bug 只在某一条路径上出现时，先查这个环境变量）。
- 直接往 DuckDB 传小数会被推断成 DECIMAL，想拿 DOUBLE 要显式 `::DOUBLE`
  （`FrameOps.rakumod:76` 有注释）。
- `Compress::Zlib::Raw` 会打一条 `Distribution::Resource.Str` 弃用警告，是它自己的
  问题，不影响结果，别去追。
- WSL 上改文件：Edit/Write 工具碰不到 `\\wsl$`，用 `wsl -d Ubuntu -e bash -lc '...'`
  heredoc 或 `python3` 读写；同步方向是 **Windows → WSL 单向**（`cp -r /mnt/c/... lib/`）。

---

## 7. 怎么验、怎么复跑基准

```bash
# 全套（Windows，主环境）
cd ~/duckula && pass=0; fail=0; bad=""
for f in t/*.rakutest; do
  out=$(/c/rakudo/bin/raku -Ilib "$f" 2>&1)
  p=$(printf '%s\n' "$out" | grep -c '^ok '); q=$(printf '%s\n' "$out" | grep -c '^not ok ')
  pass=$((pass+p)); fail=$((fail+q))
  [ "$q" -gt 0 ] || [ "$p" -eq 0 ] && bad="$bad $f(ok=$p,not=$q)"
done
echo "TOTAL ok=$pass not_ok=$fail"; echo "BAD:$bad"
# 期望：TOTAL ok=1639 not_ok=0   BAD:(空)

# 安装验证（必须过这一关，zef 的测试路径会带进 ExcelWrite）
wsl -d Ubuntu -e bash -lc 'export PATH=$HOME/.rakubrew/versions/moar-2026.11/bin:$PATH;
  cd ~/duckula && zef install . --force-install 2>&1 | tail -12'
```

基准脚本在仓库根、**已进 `.gitignore`（`/bench-*.raku`）**，不随包发布：

```bash
# 行式物化 vs Arrow vs SQL 聚合
wsl -d Ubuntu -e bash -lc 'cd ~/duckula && for m in elems sqlsum arrowsum arrowall rows writeipc; do
  /usr/bin/time -f "   %e s peak %M KB" ~/.rakubrew/versions/moar-2026.11/bin/raku \
    -Ilib /mnt/c/Users/Admin/duckula/bench-arrow.raku 200000 $m; done'

# 取一列：star = 现状路径，proj / arrow / rows 作对照
wsl -d Ubuntu -e bash -lc 'cd ~/duckula && for m in star proj arrow rows; do
  /usr/bin/time -f "   %e s peak %M KB" ~/.rakubrew/versions/moar-2026.11/bin/raku \
    -Ilib /mnt/c/Users/Admin/duckula/bench-column.raku 200000 $m; done'
```

---

## 8. 文件地图（改哪儿）

```
lib/Duckula.rakumod              入口 + $VERSION（改版本记得同步 META6.json）
lib/Duckula/Frame.rakumod        核心：!materialize / rows / elems / empty / gist /
                                 column / arrow（§2 的主战场）
lib/Duckula/Series.rakumod       列包装：to-list / sum / mean / add（§3 要改这儿）
lib/Duckula/Arrow.rakumod        Arrow 绑定与生命周期（持有 result + free）
lib/Duckula/ArrowRead.rakumod    IPC 读（0.36.0 起默认给 DuckDB 读）
lib/Duckula/ExcelWrite.rakumod   xlsx 写出，crc32 走 Compress::Zlib::Raw（§8.42）
lib/Duckula/Write.rakumod        parquet/csv 落盘，count-rows 用 CAST AS VARCHAR
lib/Duckula/SQL.rakumod          quote-ident（标识符引用，挡注入）
ARCHITECTURE.md                  设计档案，§8.x 每节一个决策 + 实测数字
README.md                        面向用户；「状态」段按版本倒序累积
```

---

## 9. 建议的顺序

1. **§1 P0**：`META6.json` 依赖提到 `DB::DuckDB:ver<1.3.1+>`，加 `t/45`，升 0.36.3，
   推 gitee。（半小时内可收工，先把正确性欠账还掉。）
2. **§2 P1**：`rows` 惰性化，先做 Arrow chunk 批量解码（2048 行/批），用
   `MATERIALIZATIONS` 之外的指标验证（峰值内存 + `rows.elems` 后是否真的只解了这些行）。
   ⚠️ 动手前先和跨仓库那份交接的 §4（C data 逐层读）对齐 —— 两者治同一个病，
   选一条做到底，不要并行。
3. **§3 P2**：解码器抽公共，Series 跟上。
4. **§4 P3**：WSL 段错误，看情况报上游。

每步都走同一套：改 → 跑全套 → 补 `ARCHITECTURE.md` 一节 → 升版本 → 提交（中文
commit message，标题带 `perf(...)` / `fix(...)` 前缀和版本号）→ 推送 → 核对 HEAD。
