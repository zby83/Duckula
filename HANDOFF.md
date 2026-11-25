# Duckula 交接说明（2026-11-25，v0.49.0）

接手对象：继续做 Duckula（Raku 的 DataFrame 库，DuckDB 做执行引擎）的同学。
本文描述 **0.49.0 时点的真实状态**；更早那份停在 0.36.2 的交接已作废。

---

## 0. 一句话现状

`C:\Users\Administrator\duckula` 在 **v0.49.0**，工作区干净、与
`origin/master` 一致，全套测试 **47 文件 1677 项 0 失败**。
0.48.2 补齐了 0.38–0.48 的文档欠账；0.49.0 做完一轮 P0 隐患排查（十组
"不报错但结果错"的问题，见 ARCHITECTURE §8.56）。**下一批是 P1：生命周期
与沙箱**（详见 §3）。

| 项 | 值 |
|---|---|
| 仓库 | `C:\Users\Administrator\duckula`（git bash 里 `~/duckula`） |
| 远端 | `https://gitee.com/skyter10086/duckula.git`，分支 `master` |
| HEAD | 见 `git log --oneline -1` |
| 规模 | `lib/` 36 个模块、约 8600 行；`t/` 47 个文件、1677 项断言 |
| 版本链（近期） | 0.37.0 `92cac28` → 0.38.0 `ca7cfb9` → 0.39.0 `ff13247` → 0.40.0 `e881cbe` → 0.41.0 `a52c445` → 0.42.0 `17e109f` → 0.43.0 `1ef2167` → 0.44.0 `a66612b` → 0.45.0 `674a53c` → 0.46.0 `44c0d26` → 0.47.0 `bd35057` → 0.48.0 `5fb67b9` → 0.48.1 `6668651` → 0.48.2 文档补齐 → 0.49.0 P0 修复 |

### 约定（作者明确要求，别破）

1. 每次改动**同时**递增 `META6.json` 与 `lib/Duckula.rakumod` 的 `$VERSION`
   —— 漏一个就会出现"装的还是老版本"。
2. README 的「状态」段加一条（按版本倒序）；`ARCHITECTURE.md` 加一节
   （现有最后一节是 §8.56，接着编 §8.57）。
3. 中文 commit message，标题带 `feat(...)` / `fix(...)` / `perf(...)` /
   `refactor(...)` / `docs(...)` 前缀和版本号。
4. 推送后单独核对 `git rev-parse HEAD` 与 `git rev-parse origin/master`。

---

## 1. 环境与验证（先跑一遍，别信文档只信输出）

本机是 Windows，Raku 在 `C:\rakudo\bin\raku.exe`，**没有** `raku` 在 PATH。

```powershell
cd C:\Users\Administrator\duckula
$pass=0; $fail=0; $bad=@()
Get-ChildItem t -Filter *.rakutest | ForEach-Object {
  $out = & C:\rakudo\bin\raku.exe -Ilib $_.FullName 2>&1 | Out-String
  $p = ([regex]::Matches($out, '(?m)^ok ')).Count
  $q = ([regex]::Matches($out, '(?m)^not ok ')).Count
  $pass += $p; $fail += $q
  if ($q -gt 0 -or $p -eq 0) { $bad += "$($_.Name)(ok=$p,not=$q)" }
}
"TOTAL ok=$pass not_ok=$fail"; "BAD: $($bad -join ' ')"
# 期望：TOTAL ok=1649 not_ok=0 / BAD: （空）
```

单个文件：`C:\rakudo\bin\raku.exe -Ilib t\00-load.rakutest`

### 本机环境快照（2026-11-25）

| 依赖 | 版本 |
|---|---|
| Rakudo / MoarVM | Windows 版，`C:\rakudo` |
| DB::DuckDB | 1.4.1 |
| Alien::Libduckdb | 1.2.2 |
| Arrow::IPC | 0.1.3（0.1.3 修了可空 BOOLEAN 的 IPC 写出，必须 >= 0.1.3） |
| Compress::Zlib::Raw | 2.0.0（META6 要求 `1.0.1+`） |
| DB | 0.5 |

两个环境限制，接手时先知道：

- **`conn.arrow-available` 在本机是 `False`**（libduckdb 没带 `arrow` 扩展）。
  所以 `write-ipc` / `ipc-buf` 的 **0.47.0 原生路径在本机跑不到**，测试覆盖的
  是 Raku 兜底路径。要验证原生路径得换一个带 arrow 扩展的 libduckdb，或在
  WSL 里跑。
- **WSL 在本会话不可用**（`wsl -l -q` 返回 `E_ACCESSDENIED`）。HANDOFF 旧版里
  "WSL 镜像 `~/duckula`、moar-2026.11 基准"那些命令，等 WSL 恢复后再用。

### 关于"模块加载失败 / Failed to spawn process"

Raku 的预编译要**创建子进程**。如果运行环境禁止子进程（比如某些受限沙箱），
`use Duckula` 会报：

```
Failed to spawn process C:\rakudo\bin\raku.exe: operation not permitted
```

这不是代码坏了，是环境不让 fork。换一个允许创建子进程的终端跑即可。

---

## 2. 已经做完的事（别重做）

| 版本 | 改动 | 关键收益 |
|---|---|---|
| 0.38.0 | 嵌套类型（LIST/STRUCT/MAP/ARRAY）返回真值 | `rows` / `explode` 不再拿到 DuckDB 文本渲染 |
| 0.39.0 | 解码器抽公共 `Duckula::Decode` | Frame / RowsView / Series 类型还原一致 |
| 0.40.0 | 入口二次执行消除 | `.sql(...).rows` 只执行 1 次（原 2 次） |
| 0.41.0 | lazy LIMIT/OFFSET 屏障 | `head(n).filter(...)` 语义与 eager 一致 |
| 0.42.0 | where/mask Series 行数检查 | 跨关系错位从静默错误变成明确拒绝 |
| 0.43.0 → 0.45.0 | Series 聚合 SQL 下推，**又撤回** | 类型正确 + 不触发物化优先（§8.50） |
| 0.44.0 | RowsView 每列一次解码 | 20 万 × 36 列不再 720 万次 `at()` |
| 0.46.0 | 安全网关补口 + 临时视图生命周期 | 沙箱 / 注入面 / `drop-views` 悬空 |
| 0.47.0 | Arrow IPC 原生导出 | 5 万 × 3 列 0.075 s → 0.009 s（有 arrow 扩展时） |
| 0.48.0/1 | read-arrow 单次 Appender | 少开关事务与 handle；handle 类型修正 |
| 0.48.2 | 文档补齐 + §8.44 订正 | 0.38–0.48 的决策可追溯 |
| 0.49.0 | P0 隐患十组（§8.56） | 串会话视图、lazy 排序键、Expr 元数据、Rat 精度、写后抛错、close 状态、ARRAY/UNION、Excel 读/写、IPC 布尔 |

更早的 0.1.0–0.37.0 见 README「状态」段。**明确不要动的**：

- 算子层（filter / join / groupby 一律翻译成 SQL 交给 DuckDB，别在 Raku 里重写）；
- `Series.sum / min / max / mean / count` 走 `ColumnView`（0.43 的下推试过，
  0.45 因类型语义回退，见 §8.50）；
- `Arrow.from-frame` 的**独立** query（它必须拥有自己的 Result，`free` 才安全）。

---

## 3. 待办（建议顺序）

### P1：生命周期与沙箱（下一批，已定位、未修）

0.49.0 的排查里，P1 这批都还没动：

1. **`Session.@!frames` 强引用所有 Frame**，Frame 又持有 session 与 `$!result`
   —— 从活的 Session 出发可达，永远不回收。连带 `drop-views` 形同虚设
   （实测建 101 个视图后 `drop-views` 仍是 101），且 `register-frame` 的
   `grep` 去重是 O(n²)（1 万个 Frame 52 秒）。方向：Session 只登记"视图名 →
   引用计数"（字符串），不持有 Frame；无视图的 Frame 压根不登记。
2. **`drop-views` 不认识 LazyFrame**：会删掉活 LazyFrame 依赖的视图，后续
   `collect` 报 `Table ... does not exist`；`LazyFrame.sql` 被 Guard 拒绝时
   还会残留一个临时视图。
3. **沙箱逃逸**：`:sandbox` 会话下 `write-ipc` 仍能写文件（`to-csv` /
   `to-excel` 都正确拒绝）。应统一走 `need-file-access`。
4. **`:sandbox` 作用于借用的 `:conn` 且不可逆**：会话关了之后外部连接永久
   失去文件访问能力，DuckDB 运行期又无法重新开启。方向：只对自有连接生效。
5. **`join(:suffix(''))` 撞名时死循环**（`$cand ~= $suffix while %taken`）。
6. **`write-ipc` 遇到非法 `:format` 会先把目标文件清成 0 字节**再报错。
   方向：先白名单校验 + 临时文件 + 改名。

### P2：在有 arrow 扩展的环境验证原生 IPC 路径

0.47.0 的 `write-ipc` / `ipc-buf` 原生分支（`conn.to-arrow-ipc`）在本机
`arrow-available=False`，**一次都没真正跑过**。需要：

1. 找一个带 arrow 扩展的 libduckdb（或 WSL 环境）；
2. 验证 `$df.write-ipc('x.arrow')` 产物能被 pyarrow / DuckDB 自己读回，
   列类型与 `$df.rows` 一致；
3. 验证 `write-ipc(:format<stream>)` 在原生路径下确实是 file 格式（文档已写明，
   但没人测过）；
4. 顺带确认临时 VIEW `__duckula_ipc_*` 在异常路径上也被 DROP。

### P3：P2 级边界（0.49.0 排查已确认，未修）

- `sort-values` 叠 `sort-values` 丢内层排序（稳定排序次键丢失）；
- `tail` / `iloc` 的辅助列名避让不完整（用户列叫 `__duckula_rn_n` 时 tail
  返回空；叫 `__duckula_n` 时 iloc 多一列）；
- `group-by(...).transform()` 接受复合聚合，生成 `(sum/count) OVER ()` 后
  由 DuckDB 报 Parser Error（应提前友好拒绝）；
- 空表 `agg(sum)` 返回 NULL，pandas/polars 返回 0（需产品决策）；
- Excel 解析不认自闭合 `<row/>` / `<si/>`；解压无上限（zip bomb）；
- `Series` 聚合是否重新下推（§8.50 的取舍）。

### P4：WSL moar-2026.11 的 `t/40-ipc-bounds` 段错误（未复验）

旧交接记录：WSL 上 moar-2026.09 全绿、moar-2026.11 段错误，怀疑
Arrow::IPC 与新版 MoarVM 的 CArray 边界处理冲突，**没验证**。
WSL 修好后先复现：

```bash
wsl -d Ubuntu -e bash -lc 'cd ~/duckula && ~/.rakubrew/versions/moar-2026.11/bin/raku -Ilib t/40-ipc-bounds.rakutest'
```

是"越界读被新版抓出来"（改测试）还是"MoarVM 回归"（报上游并在 README
后端要求里注明）。

---

## 4. 踩过的坑（省你半小时起步）

- **`CATCH` 块自身的值是 `Nil`**，写在方法末尾会让方法静默返回 `Nil`
  （症状：`.column('a').add(...)` 变成 `Nil` 而不报错）。必须显式 `return`。
- **`ColumnView` 对 HUGEINT / DECIMAL 返回十进制字符串**（DB::DuckDB 1.4.1
  实测）：`(-1)::HUGEINT` 的 `at(0)` / `to-list[0]` 都是 `"-1"`。
  类型还原必须过 `Duckula::Decode`，别直接透传。§8.44 旧结论已作废。
- **`DB_DUCKDB_NO_COLUMN_VIEW=1`** 会整体关掉 ColumnView，`Frame` 退回
  `$res.arrays`（大量 bug 只在某一条路径上出现时，先查这个环境变量）。
- **`Frame` 的 Result 不能和 `Arrow` 共享**：`Arrow.free` 会释放它，共享会让
  Frame 悬空（0.45.0 试过，`t/13` 第 74 行立刻挂）。
- **`drop-views` 默认保护活 Frame 引用的临时视图**，要全清得 `:force`。
- **Appender 从 `conn.appender($table)` 开**，不要自己
  `Appender.open(conn, ...)`（handle 类型不对，0.48.1 的修正）。
- **`Compress::Zlib::Raw` 是编译期硬依赖**：没装它，`use Duckula` 直接
  编译失败（ExcelWrite 最顶层就 `use`），不是运行时才报。
- **别用 `IO.dir(:recurse)` 扫安装目录**，本机实测没真递归。
- **`$dist.content($key)` 返回 IO::Handle**，不是路径；要 `.path.absolute` 并 close。
- **nullable BIGINT 的 `.value` 不可靠**，计数统一
  `CAST(count(*) AS VARCHAR)` + `.value.Int`。
- **直接往 DuckDB 传小数会被推断成 DECIMAL**，想拿 DOUBLE 要显式 `::DOUBLE`。
- **PowerShell 5.1 的 `Set-Content -Encoding utf8` 会写 BOM**；改仓库里的
  UTF-8 文件用 .NET `UTF8Encoding($false)`，否则 diff 里多出 `EF BB BF`。

---

## 5. 文件地图（改哪儿）

```
lib/Duckula.rakumod              入口 + $VERSION（改版本记得同步 META6.json）
lib/Duckula/Frame.rakumod        核心：ensure-result/names/views、rows、elems、
                                 empty、gist、column、arrow、write-ipc
lib/Duckula/RowsView.rakumod     惰性行视图（Positional + Iterable），嵌套列 kind=3
lib/Duckula/Decode.rakumod       统一解码器（type-decode-kind / val-decode /
                                 column-decode）—— 改类型还原只改这里
lib/Duckula/Series.rakumod       列包装：to-list / 聚合 / add
lib/Duckula/Plan.rakumod         惰性计划树与 Query（locked 决定能否合并子句）
lib/Duckula/Session.rakumod      会话：SQL 网关、临时视图、register/unregister-frame
lib/Duckula/Arrow.rakumod        Arrow 出口与生命周期（独立 Result + free）
lib/Duckula/ArrowIPC.rakumod     Raku 侧 IPC 编码（原生路径的兜底）
lib/Duckula/ArrowRead.rakumod    IPC 读（默认交给 DuckDB 读，纯 Raku 解码兜底）
lib/Duckula/ExcelWrite.rakumod   xlsx 写出，crc32 走 Compress::Zlib::Raw
lib/Duckula/Write.rakumod        parquet/csv 落盘
lib/Duckula/SQL.rakumod          quote-ident / 转义 / 只读判定
ARCHITECTURE.md                  设计档案，§8.x 每节一个决策 + 实测数字
README.md                        面向用户；「状态」段按版本倒序累积
```

---

## 6. 基准脚本

基准脚本在仓库根、**已进 `.gitignore`（`/bench-*.raku`）**，不随包发布。
WSL 可用时的命令见旧版交接（本会话 WSL 不可用，未复跑）：

```bash
# 行式物化 vs Arrow vs SQL 聚合
wsl -d Ubuntu -e bash -lc 'cd ~/duckula && for m in elems sqlsum arrowsum arrowall rows writeipc; do
  /usr/bin/time -f "   %e s peak %M KB" ~/.rakubrew/versions/moar-2026.11/bin/raku \
    -Ilib /mnt/c/Users/Administrator/duckula/bench-arrow.raku 200000 $m; done'
```

Windows 本机没有 `/usr/bin/time`，要看内存请用 Process Explorer 或
`Get-Process -Id $PID | Select WorkingSet64` 前后对比。
