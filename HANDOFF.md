# Duckula 交接说明（2026-11-27，v0.52.1）

接手对象：继续做 Duckula（Raku 的 DataFrame 库，DuckDB 做执行引擎）的同学。
本文描述 **0.52.0 时点的真实状态**；更早那份停在 0.36.2 的交接已作废。

---

## 0. 一句话现状

`C:\Users\Administrator\duckula` 在 **v0.52.1**，工作区干净、与
`origin/master` 一致，全套测试 **51 文件 1769 项 0 失败**。
0.49.0 修完 P0（十组静默错误），0.50.0 修完 P1（生命周期 / 沙箱 / join /
IPC 写失败的原子性），0.51.0 修完 P2（排序合并、辅助列名、复合聚合、空集
sum、Excel 自闭合标签与 zip bomb），0.51.1 补上了**原生 IPC 路径的验证**
（本机 arrow 扩展已可用），0.51.2 修掉原生 IPC 临时视图的**命名冲突**并记录
xlsx 的两条格式边界，0.51.3 把读入的临时表改成**按输入指纹命名并复用**
（同一个文件重复读不再攒表），并加了 `tools/run-tests.raku` 测试脚本。0.52.0 把一批"静默出错"改成当场报错（§8.61：iloc 行号、unpivot NULL 行、asof 毫秒容差、sql-literal 微秒、read-arrow `:name` 撞名、缓存指纹 ctime、Excel 原生兜底、未知命名参数）。
WSL 已恢复（FedoraLinux-45 / moar-2026.11），`t/40` 跑通 6/6，**旧的段错误
未能复现**；v0.52.1 又在 WSL 里同步 `origin/master`（`fbc5d16`）跑了**全套**：
51 文件 1769 项 0 失败、57.6s，与 Windows 本机一致。剩余是两个设计取舍
（Series 聚合下推、Arrow::IPC 边界）与 CI 接线，见 §3。

| 项 | 值 |
|---|---|
| 仓库 | `C:\Users\Administrator\duckula`（git bash 里 `~/duckula`） |
| 远端 | `https://gitee.com/skyter10086/duckula.git`，分支 `master` |
| HEAD | 见 `git log --oneline -1` |
| 规模 | `lib/` 36 个模块、约 8600 行；`t/` 51 个文件、1769 项断言 |
| 版本链（近期） | 0.37.0 `92cac28` → … → 0.48.1 `6668651` → 0.48.2 文档补齐 → 0.49.0 P0 修复 → 0.50.0 P1 修复 → 0.51.0 P2 修复 → 0.51.1 原生 IPC 验证 → 0.51.2 IPC 临时视图命名 → 0.51.3 输入临时表复用 + 测试脚本 → 0.52.0 静默出错收口 → 0.52.1 入口补齐 + Excel 兜底 |

### 约定（作者明确要求，别破）

1. 每次改动**同时**递增 `META6.json` 与 `lib/Duckula.rakumod` 的 `$VERSION`
   —— 漏一个就会出现"装的还是老版本"。
2. README 的「状态」段加一条（按版本倒序）；`ARCHITECTURE.md` 加一节
   （现有最后一节是 §8.61，接着编 §8.62）。
3. 中文 commit message，标题带 `feat(...)` / `fix(...)` / `perf(...)` /
   `refactor(...)` / `docs(...)` 前缀和版本号。
4. 推送后单独核对 `git rev-parse HEAD` 与 `git rev-parse origin/master`。

---

## 1. 环境与验证（先跑一遍，别信文档只信输出）

本机是 Windows，Raku 在 `C:\rakudo\bin\raku.exe`，**没有** `raku` 在 PATH。

一条命令跑全套（推荐，0.51.3 起）：

```powershell
cd C:\Users\Administrator\duckula
C:\rakudo\bin\raku.exe tools\run-tests.raku
# 期望结尾：files: 51  ok: 1769  not-ok: 0  failed files: 0
```

也可以只跑几个文件：`C:\rakudo\bin\raku.exe tools\run-tests.raku t/17-arrow-read.rakutest t/49-input-tables.rakutest`。
单个文件直接：`C:\rakudo\bin\raku.exe -Ilib t\17-arrow-read.rakutest`。

### 本机环境快照（2026-11-27）

| 依赖 | 版本 |
|---|---|
| Rakudo / MoarVM | Windows 版，`C:\rakudo` |
| DB::DuckDB | 1.4.1（引擎 `library_version` = v2.0.0，2026-11-27 实测） |
| Alien::Libduckdb | 1.2.2 |
| Arrow::IPC | 0.1.3（0.1.3 修了可空 BOOLEAN 的 IPC 写出，必须 >= 0.1.3） |
| Compress::Zlib::Raw | 2.0.0（META6 要求 `1.0.1+`） |
| DB | 0.5 |

环境事实（2026-11-26 核对）：

- **`conn.arrow-available` 现在是 `True`**。`DB::DuckDB.arrow-available` 会
  `INSTALL`+`LOAD`（要联网），扩展装好后原生 `to-arrow-ipc` / `read_arrow`
  就能用；0.51.1 已用它做过原生写读往返验证（`t/48` 有 3 项，无扩展时 skip）。
  离线/无扩展的构建仍会回退到 Raku 的 `Arrow::IPC`，所以兜底路径的回归也一直
  在跑（`t/46` 的 IPC 布尔用例固定走 Raku 编码）。
- **WSL 2026-11-26 已恢复**：发行版是 `FedoraLinux-45`（不是旧文档里的
  Ubuntu），内核 6.18.58.1-microsoft-standard-WSL2，`HOME=/home/zby`。Raku
  在 `~/.rakubrew/versions/moar-2026.11/bin/raku`（Rakudo/MoarVM 2026.11），
  zef 在同版本 `share/perl6/site/bin/zef`。依赖已装齐（Alien::Libduckdb
  1.2.2、DB::DuckDB 1.4.1、Arrow::IPC 0.1.3、Compress::Zlib::Raw 2.0.0、
  DB 0.5）。本地 checkout：`~/duckula` 停在 8eac01b（v0.51.1，尚未同步到
  0.51.3）、`~/Alien-Libduckdb`、`~/DB-DuckDB`、`~/arrow-ipc`。
  `t/40-ipc-bounds.rakutest` 在该环境 **6/6 通过，旧的段错误未复现**。
- 用 `wsl -e bash -lc '...'` 传多行 bash 时，PowerShell 5.1 会重写 `$` 与
  引号（症状：变量变空、`for` 语法错误）。多行脚本先写成 `.sh`，再
  `wsl -d FedoraLinux-45 -e bash /mnt/c/...` 执行。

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
| 0.50.0 | P1 生命周期 + 沙箱（§8.57） | 不再强引用 Frame（1701 项、3000 Frame 0.12 s）、活视图保护、沙箱写口、join 空后缀、IPC 写原子性 |
| 0.51.0 | P2 边界（§8.58） | 多键稳定排序、tail/iloc 辅助列避让、transform 拒绝复合聚合、空集 sum=0、Excel 自闭合标签、zip bomb 上限 |
| 0.51.1 | 原生 IPC 路径验证 | arrow 扩展可用后，`to-arrow-ipc` 写读往返与 `rows` 一致；Raku 解码器能读原生文件 |
| 0.51.2 | IPC 临时视图命名 + 文档 | 原生 IPC 路径的临时视图按调用自增命名（同会话并发/残留视图不再撞名）；记录 xlsx 数值精度与尾部空行的格式边界，订正"DB::DuckDB 缓存 Result"的误判 |
| 0.51.3 | 输入临时表按指纹复用（§8.60） | 同一文件重复读复用同一张临时表（表名由路径+大小+mtime 派生，引擎/reader 进键），会话内不再累积表；新增 `tools/run-tests.raku` 与 `t/49` |
| 0.52.0 | 静默出错收口（§8.61） | iloc 不再把同名数据列当行号；unpivot 默认保留 NULL 行；asof 时间键容差改毫秒；sql-literal 保留微秒；read-arrow `:name` 撞名报错；缓存指纹加 ctime；Excel 原生失败兜底；未知命名参数报错 |
| 0.52.1 | 入口补齐 + Excel 兜底回归（§8.61.9） | Session.sql / Session.execute、LazyFrame.sql、resample().agg、Expr 的 over / cum-* / shift / diff / rank / rolling-* 共 14 处补 reject-named；read-excel 兜底用 write-xlsx 造夹具锁住 |