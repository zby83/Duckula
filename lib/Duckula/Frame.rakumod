use v6.d;
use Duckula::SQL;
use Duckula::Guard;
use Duckula::Clean;
use Duckula::Decode;
use Duckula::Feature;
use Duckula::RowsView;
use Duckula::Index;
use Duckula::IndexLabels;
use Duckula::Reshape;
use Duckula::GroupOps;
use Duckula::Stats;
use Duckula::Expr;
use Duckula::GroupBy;
use Duckula::Join;
use Duckula::AsOf;
use Duckula::Series;
use Duckula::RowsView;
use Duckula::LazyFrame;
use Duckula::Plan;
use Duckula::Arrow;
use Duckula::Write;
use Duckula::FrameOps;
use Duckula::TimeSeries;
use Duckula::Dtype;
use Duckula::X::Frame;

#| DuckDB 里「Raku 没有原生对应类型、被驱动解码成十进制字符串」的类型。
#|
#| HUGEINT 是 128 位整数（`sum(bigint)` 的结果就是它），DECIMAL 是定点数。
#| Raku 的 Int 本来就没有位宽上限、Rat 是精确有理数，所以把字符串还原成
#| 数值是**无损**的 —— 白白保留字符串只会让 `$g.rows` 里出现 `"450"`。
my sub looks-typed-numeric(Str:D $t --> Bool) {
    so $t ~~ /^ [ 'HUGEINT' | 'UHUGEINT' | 'BIGNUM' | 'DECIMAL' ]/;
}

#| 原生 Arrow IPC 路径用的临时视图序号（进程级）。
#|
#| 早先按 `$!session.WHICH` 生成名字：同一 Session 的每次调用都得到同一个
#| 名字，于是并发写（两个 Async 任务）或者上一次中途崩溃留下的视图会让
#| `CREATE TEMP VIEW` 直接撞名失败；共用 `:conn` 的 Session 更会互相覆盖。
#| 进程级自增保证一次调用一个名字，视图形状只在本方法内可见。
my $IPC-VIEW-SEQ = 0;

#| 一张表视图：**真相是 $.relation-sql 这条 SELECT，不是那堆数据**。
#|
#| 这样做的原因（ARCHITECTURE.md §9.7）：
#|   - `$df.sql("... from self ...")` 需要一条能塞进临时视图的 SELECT；
#|   - 链式算子可以直接拼 SQL，不必先把数据搬进 Raku；
#|   - 物化只在真正要数据时发生一次，且结果缓存。
#|
#| 注意：本类的物化结果会消耗 DB::DuckDB::Result 的游标，所以一次性取全
#| 并存进 @!rows。ColumnView 的零拷贝路径留给 Series（阶段 1）。
class Duckula::Frame {
    #| 诊断计数：本进程里 Frame **真把行搬进 Raku** 的次数（`!materialize` 的调用数）。
    #|
    #| 存在的理由：这类「为了一个数字/一个列名把整张表解码进来」的坑，
    #| 从外面看不出来 —— 查询照常返回、结果也对，只是内存和耗时炸了。
    #| 测试拿它做断言（`$df.elems` 不该让它 +1），排查隐藏物化时也能一眼定位：
    #|
    #|   use Duckula::Frame;
    #|   say $Duckula::Frame::MATERIALIZATIONS;
    our $MATERIALIZATIONS = 0;

    has $.session is required;
    has Str $.relation-sql is required;

    #| 用户显式声明的 key 列（pandas 的 set_index）。这是**元数据**，
    #| 不是隐藏的行号：key 列本身还在 SQL 里，派生时原样带过去。
    #| 空 List 表示没有 key，跨 Frame 的逐行运算仍被拒绝。
    has List $.index-cols = ();

    #| 用户显式声明的逻辑 dtype（v0.30.0）。物理类型仍由 DuckDB 决定，
    #| 这里只记住 nullable / categories 这类 SQL 里没有的语义。派生时
    #| 原样带过去，cast 时按列更新。
    has Hash $!dtype-meta = {};

    has $!result;
    has Bool $!materialized = False;
    has Bool $!names-known = False;
    has @!names;
    has @!rows;

    #| column-views 缓存 —— DB::DuckDB 要求 column-views 只能是 Result
    #| 的「第一个 reader」，调用后 Result 就被消耗（cursor > 0）。
    #| 所以第一次 rows 调完 column-views 后必须缓存 views 对象，
    #| 后续 rows / !materialize 都从这里拿，不能再对 Result 调 column-views。
    has @!views;

    #| 本 Frame 的 relation-sql 里引用的临时视图名（`__duckula_view_N`）。
    #| LazyFrame.sql 会把 self 替换成临时视图名 —— 这个视图必须在
    #| Frame 活着时存在。Session 按名字记引用计数（不持有 Frame 对象），
    #| drop-views 只跳过计数非零的视图。
    has @!view-refs = ();
    method view-refs(--> List) { @!view-refs }

    #| `with-row-index` 生成的行号列名。只有被显式标记过的列，`iloc` 才会
    #| 当作「稳定的行位置」复用；普通数据列恰好叫 `index`/`rn` 时不会被
    #| 误当作行号（否则会静默按数据值过滤，v0.52.0 修）。
    has $!row-index-col;

    #| 内部构造：允许把已执行好的 Result 一并交进来，避免二次执行。
    submethod BUILD(:$!session, Str :$relation-sql!, :$result, :$index-cols, :$dtype-meta,
                    :$row-index-col) {
        $!relation-sql = $relation-sql.trim.subst(/ ';' $ /, '').trim;
        $!result = $result;
        $!index-cols = $index-cols.defined ?? $index-cols.List !! ();
        $!dtype-meta = $dtype-meta.defined ?? $dtype-meta.Hash !! {};
        $!row-index-col = $row-index-col;
        # 自动从 relation-sql 提取对临时视图的引用（LazyFrame.sql 会把
        # self 替换成 __duckula_view_N）。这些视图在 Frame 活着时不能 DROP。
        @!view-refs = $!relation-sql.match(/"__duckula_view_" \d+/, :global).map({ .Str }).unique.List;
        $!session.retain-views(@!view-refs) if @!view-refs.elems;
    }

    submethod DESTROY {
        # 注意：Rakudo 的 DESTROY 时机由 GC 决定（普通对象常常到进程退出
        # 才触发），所以视图引用计数的归还**不是确定性的**。它保证"活着
        # 的对象一定保护视图"，但可能多保护一段时间；要立刻清干净用
        # `drop-views(:force)`。
        $!session.release-views(@!view-refs)
            if $!session.defined && @!view-refs.elems;
    }

    method !materialize(--> Nil) {
        return if $!materialized;
        $MATERIALIZATIONS++;

        # 如果 rows 已经拿过 column-views 并缓存，直接用（column-views
        # 只能是 Result 的第一个 reader，调过就不能再调）。
        if @!views.elems {
            @!names = $!result.names.List if !$!names-known && $!result;
            @!rows = self!rows-from-views(@!views);
        } else {
            my $res = $!result // $!session.conn.query($!relation-sql);
            @!names = $res.names.List;      # names 要在结果 alive 时读

            # 优先走 ColumnView：它带 .type，能把 HUGEINT / DECIMAL 这类
            # 「驱动解码成字符串」的列还原成数值。ColumnView 被
            # DB_DUCKDB_NO_COLUMN_VIEW=1 整体关掉时退回 arrays。
            my @views = ();
            @views = $res.column-views.List if $res.can('column-views');

            if @views.elems && @views.elems == @!names.elems {
                @!views = @views;             # 顺手缓存，避免后续再调
                @!rows = self!rows-from-views(@views);
            } else {
                @!rows = $res.arrays.List;  # 游标消耗，取全
            }
        }

        $!result = Nil;
        $!materialized = True;
        $!names-known = True;
    }

    #| 只取列名，不取数据。
    #|
    #| `SELECT * FROM (...) LIMIT 0` 让 DuckDB 规划一遍并返回 schema，
    #| 一行都不搬。算子（select / filter / join / group-by）都只要列名，
    #| 走这条路径才不会为了拿几个名字把整张表拉进 Raku。
    method !ensure-names(--> Nil) {
        return if $!names-known;

        # 已经拿到 Result 的话直接读它的 names，省一次查询。
        if $!result {
            @!names = $!result.names.List;
        } else {
            my $res = $!session.conn.query(
                "SELECT * FROM ({$!relation-sql}) AS __duckula_names LIMIT 0"
            );
            @!names = $res.names.List;
        }
        $!names-known = True;
    }

    #| 按列取类型化数据再转置成行。
    method !rows-from-views(@views --> List) {
        my @cols = @views.map(-> $v { self!decode-column($v) });
        my Int $n = @cols.elems ?? @cols[0].elems !! 0;

        my @out;
        for ^$n -> $i {
            # 行用 Array（和 `Result.arrays` 的返回形态一致），不是 List，
            # 这样两条物化路径对调用方是同一种东西。
            @out.push: @cols.map(-> @c { @c[$i] }).Array;
        }
        @out.List;
    }

    method !decode-column($v --> List) { column-decode($v) }

    #| 列式接口 —— 每列一个完整数组，顺序与 `names` 一致，值是 DB::DuckDB
    #| `:typed` 真值（NULL 是 `Any`，嵌套列直接是 List / Hash）。
    #|
    #| **公共 API（v0.54.0 起承诺签名稳定）**：给 `Rakuish::Data::Duck` 的
    #| `table-from-frame` 用，省掉「行 → 列式转置」的中间步骤。契约只有三条：
    #|   1. 返回 List，元素个数 == `names.elems`，第 i 个对应第 i 个列名；
    #|   2. 每个元素是 List，长度 == `elems`（行数）；
    #|   3. NULL 位置是 `Any`（`.defined` 为假），不做任何填充。
    #| 与 `rows` 的关系：`columns-typed` 就是 `rows` 的转置 + 解码，两者值集合相同。
    #|
    #| 逐列搬整列数据，所以只适合「整表交给下游」的场合；只是想看几格就用
    #| `head(n).rows`。
    method columns-typed(--> List) {
        self!ensure-views;
        die 'Frame.columns-typed: 无法获取 column-views' unless @!views.elems;
        @!views.map(-> $v { self!decode-column($v) }).List;
    }

    #| 确保 column-views 缓存可用（RowsView 和 !materialize 都要调）。
    method !ensure-views(--> Nil) {
        return if @!views.elems;
        self!ensure-result();
        @!views = $!result.column-views.List;
    }

    #| 确保 $!result 存在。Session.sql 创建 Frame 时已经 query 过一次，
    #| 正常情况 $!result 已经有值。只有 LazyFrame.collect 或显式清空后才
    #| 会走 query 回退 —— 这是唯一允许重新 query 的地方。
    method !ensure-result(--> Nil) {
        return if $!result;
        $!result = $!session.conn.query($!relation-sql);
        $!materialized = False;
        @!views = ();
        @!names = ();
        $!names-known = False;
    }

    #| 列名，顺序与 SELECT 输出一致。
    #|
    #| 只问 schema，不搬数据 —— 所以 `join` 问两次列名也不会把两张表拉下来。
    method names(--> List) {
        self!ensure-names;
        @!names.List;
    }

    #| 全部行，每行是一个 Array（按 names 顺序）。
    #|
    #| **惰性化（v0.37.0）**：未物化时返回 Duckula::RowsView —— 实现 List 协议
    #| 但不预先解码任何列，取值发生在访问时。这样：
    #|   - $df.rows[0] / $df.rows.head(5) 只解这几行
    #|   - $df.rows.elems 零成本（ColumnView.elems 是元数据）
    #|   - $df.rows.Array / .List / .to-list 才强制全量物化
    #| **零额外查询（v0.40.0）**：Session.sql 已经 query 过 relation-sql 了 ——
    #| rows() 直接复用 $!result / @!views，不再重查（见 ARCHITECTURE 评审 P0）。
    #| 已物化的 Frame 直接返回缓存 List。
    method rows(--> Iterable) {
        if $!materialized {
            return @!rows.List;
        }

        # 复用 Session.sql / 已有 Result，不重查 relation-sql。
        # !ensure-names 读元数据（不消耗 Result），!ensure-views 拿 column-views
        # （Result 的第一个 reader，但只消耗这一次，之后 @!views 缓存住）。
        self!ensure-names;
        self!ensure-views;

        if @!views.elems && @!views.elems == @!names.elems {
            my Int $n = @!views[0].elems;
            return Duckula::RowsView.new(result => $!result, views => @!views, n => $n);
        }

        # 没 views 就退回全量物化（DB_DUCKDB_NO_COLUMN_VIEW=1 这种情况）
        self!materialize;
        @!rows.List;
    }

    #| 行数。**不搬数据**：让 DuckDB 自己 `count(*)`，Raku 只收一个数字。
    #|
    #| 这里曾经是 `self!materialize; @!rows.elems` —— 为了一个行数把整张表
    #| 解码进 Raku（86 万行 × 36 列就是十几 GB，见 ARCHITECTURE §8.38）。
    #| 现在只多一条 `SELECT count(*) FROM (<relation>)`：
    #|   - 聚合在 C++ 侧做，结果只有一行一列，内存与列数无关；
    #|   - DuckDB 对 storage 表能直接用元数据回答，对 Parquet 能只看 footer；
    #|     CSV 仍要扫一遍，但那是 DuckDB 的扫描，不进 Raku 堆。
    #|
    #| 已经物化过的 Frame 直接数内存里的行，不再多查一次。
    method elems(--> Int) {
        return @!rows.elems if $!materialized;

        # count() 是 nullable BIGINT，rakupp 上 DB::DuckDB 的 bitmap 解码有
        # 既有缺陷（§8.29，同 `info`）：转成 VARCHAR 再 .Int 两端都稳。
        my Str $q = 'SELECT CAST(count(*) AS VARCHAR) AS '
                  ~ quote-ident('__duckula_n')
                  ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_count';
        $!session.conn.query($q).value.Int;
    }

    #| (rows, cols)，对位 pandas 的 df.shape。
    method shape(--> List) {
        (self.elems, self.names.elems);
    }

    #| 取前 $n 行，仍然返回 Frame（SQL 层面加 LIMIT，不搬数据）。
    method head(Int $n = 5 --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => "head() needs a non-negative count, got $n")
            if $n < 0;
        self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_head LIMIT $n");
    }

    #| Polars 的名字，等价于 `head($n)`。
    method limit(Int $n = 5 --> Duckula::Frame) { self.head($n) }

    #| 取末尾 $n 行（Polars 的 `tail`）。
    #|
    #| 没有「行序」这回事的 SQL 里，末尾只能靠计数找。这里**只扫一遍**数据：
    #| `row_number() OVER ()` 给每行编号、`count(*) OVER ()` 给总行数，
    #| 外层筛 `rn > 总数 - n`。两个窗口函数共用同一次扫描，顺序沿用扫描顺序
    #| （和 Polars 依赖 frame 行序一个意思），筛选后顺序不变。
    #|
    #| 备选写法是 `OFFSET (SELECT count(*)-n …)`，但那会让关系被算两遍，
    #| 在 CSV/Parquet 上就是两次全表扫描。
    method tail(Int $n = 5 --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => "tail() needs a non-negative count, got $n")
            if $n < 0;
        return self.head(0) if $n == 0;

        # 辅助列名要保证不撞上用户列名，撞了会静默覆盖掉一列真实数据。
        # 两个名字都要各自避让：只避让 $rn 的话，用户列恰好叫
        # `__duckula_rn_n` 时 $cnt 会撞上它。
        my Set $known = self.names.Set;
        my Str $rn = '__duckula_rn';
        $rn ~= '_' while $rn ∈ $known;
        my Str $cnt = $rn ~ '_n';
        $cnt ~= '_' while $cnt ∈ $known;

        self.derived('SELECT * EXCLUDE (' ~ quote-ident($rn) ~ ', ' ~ quote-ident($cnt) ~ ') '
              ~ 'FROM (SELECT *, row_number() OVER () AS ' ~ quote-ident($rn)
              ~ ', count(*) OVER () AS ' ~ quote-ident($cnt)
              ~ " FROM ({$!relation-sql}) AS __duckula_tail_w) AS __duckula_tail "
              ~ 'WHERE ' ~ quote-ident($rn) ~ ' > ' ~ quote-ident($cnt) ~ ' - ' ~ $n);
    }

    #| 切片，对应 Polars 的 `slice(offset, length)`：
    #|
    #|   $df.slice(2, 3);   # 第 3~5 行
    #|   $df.slice(2);      # 从第 3 行到末尾
    #|   $df.slice(-3);     # 末尾 3 行
    #|   $df.slice(-5, 2);  # 倒数第 5 行起取 2 行
    #|
    #| 负 offset 从末尾算（和 Polars 一致），代价是一次 `count(*)` —— 因为
    #| 「从末尾数第几行」在 SQL 里必须先知道总行数。
    method slice(Int $offset, Int $length? --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => "slice() needs a non-negative length, got $length")
            if $length.defined && $length < 0;

        my Str $lim = $length.defined ?? ' LIMIT ' ~ $length !! '';

        return self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_slice"
                          ~ $lim ~ ' OFFSET ' ~ $offset) if $offset >= 0;

        # 负 offset：先数总行数，再跳过 (总数 + offset) 行。
        # greatest(..., 0) 保证 offset 比总行数还长时跳过全部，不报负 OFFSET。
        my Str $skip = 'greatest(count(*) - ' ~ $offset.abs ~ ', 0)';
        Duckula::Frame.new(
            :$!session,
            relation-sql => "SELECT * FROM ({$!relation-sql}) AS __duckula_slice"
                          ~ $lim
                          ~ " OFFSET (SELECT $skip FROM ({$!relation-sql}) AS __duckula_count)");
    }

    #| 转成惰性计划（Polars 的 `lazy()`），之后的算子攒计划树、`collect` 才渲染。
    method lazy(--> Duckula::LazyFrame) {
        Duckula::LazyFrame.new(
            session    => $!session,
            plan       => plan-source($!relation-sql),
            index-cols => $!index-cols,
            row-index-col => $!row-index-col,
        );
    }

    #| 导出 Arrow：schema + 逐块 array，交给 pyarrow / Polars 之类的消费者。
    #|
    #|     my $t = $df.arrow;
    #|     say $t.schema.gist;
    #|     $t.chunks: -> $chunk { ... };
    #|     $t.free;
    #|
    #| Arrow 必须持有独立的 Result（它是 C data interface 的 schema 来源，
    #| chunks() 也从它拿数据），free() 会释放它 —— 和 Frame 的 $!result
    #| 不能共享。所以这里仍然 query 一次 relation-sql（P0#1 只覆盖 rows()/
    #| column()，arrow() 的独立 Result 是必要的生命周期隔离）。
    method arrow(--> Duckula::Arrow) {
        Duckula::Arrow.from-frame(self);
    }

    #| 直接把结果写成 Arrow IPC 文件（`.arrow` / `.feather`）。
    #|
    #| **优先走原生**：DB::DuckDB 的 `to-arrow-ipc` 是 C++ 侧直接出 IPC，
    #| 50k×3 列 0.009s vs Raku 编码 0.075s（8× 快）。原生路径：建临时 VIEW
    #| 把 relation-sql 包起来 → conn.to-arrow-ipc($viewname) → DROP VIEW。
    #| 原生不可用时自动退到 `self.arrow.write-ipc` Raku 编码。
    #|
    #| `format` 参数只在 Raku 兜底时生效（原生总是 file 格式 IPC）。
    method write-ipc(Str:D $path, Str:D :$format = 'file' --> Nil) {
        # 先校验 format 再碰文件：底层 Arrow::IPC 是"先 open(:w) 再校验"，
        # 非法 format 会把已有文件截成 0 字节再抛错。
        die Duckula::X::Frame.new(
            reason => "write-ipc: unknown format '$format' (expected file or stream)"
        ) unless $format eq 'file' || $format eq 'stream';
        $!session.require-file-access('Frame.write-ipc');

        # 原生路径：DB::DuckDB.to-arrow-ipc 是 C++ 侧直接出 IPC，比
        # Raku 侧 Arrow::IPC 编码快一个数量级。建临时 VIEW 包装
        # relation-sql → 取 IPC Buf → 写文件 → DROP VIEW。
        # 原生 to-arrow-ipc 只产出 **stream** 形式（DB::DuckDB 文档写明），
        # 因此 file 形式必须走 Raku 编码器，否则写出的是没有 magic/footer
        # 的 stream 字节，外部读取器会当成 stream。
        if $format eq 'stream' && $!session.conn.arrow-available {
            my $viewname = '__duckula_ipc_' ~ (++$IPC-VIEW-SEQ);
            $!session.conn.execute("CREATE TEMP VIEW $viewname AS ($!relation-sql)");
            # 临时文件 + 改名：编码中途失败不会留下半截文件，也不会毁掉旧文件。
            my Str $tmp = "$path.tmp-{$*PID}";
            my $ok = False;
            try {
                my $buf = $!session.conn.to-arrow-ipc($viewname);
                # `to-arrow-ipc` 返回 Blob（不可变），Blob 没有 `.io`；
                # 以前写 `$buf.io.spurt(...)` 必抛、被 CATCH 吞掉后静默回退到
                # Raku 编码（慢一个数量级）。用 IO::Path.spurt 接收 Blob。
                $tmp.IO.spurt($buf);
                $ok = True;
            }
            CATCH { }
            $!session.conn.execute("DROP VIEW IF EXISTS $viewname");
            if $ok {
                $path.IO.unlink if $path.IO.e;
                $tmp.IO.move($path);
                return Nil;
            }
            $tmp.IO.unlink if $tmp.IO.e;
        }
        # 兜底：Raku 编码路径
        my $a = self.arrow;
        # `$a` 必须在 LEAVE 里判空：LEAVE 是块级 phaser，方法前面若提前 die
        # （沙箱 / 非法 format），这里拿到的是未初始化的 Any，`$a.free` 会把
        # 真正的错误顶掉。
        LEAVE $a.free if $a.defined;
        $a.write-ipc($path, :$format);
    }

    #| 编码成内存里的 IPC 字节（默认 `stream` 格式）。
    #|
    #| **优先走原生**：DB::DuckDB.to-arrow-ipc 直接出 IPC 字节，
    #| 比 Raku 侧 Arrow::IPC 编码快一个数量级。原生不可用时自动退
    #| 到 Raku 编码。
    #|
    #| `format` 为 `stream` 时优先走原生（快一个数量级）；`file` 形式原生
    #| 不产出，始终走 Raku 编码器。
    method ipc-buf(Str:D :$format = 'stream' --> Buf) {
        die Duckula::X::Frame.new(
            reason => "ipc-buf: unknown format '$format' (expected file or stream)"
        ) unless $format eq 'file' || $format eq 'stream';
        # VIEW 名字不能有特殊字符 —— DuckDB 标识符只允许 [A-Za-z0-9_]
        # 原生 to-arrow-ipc 只产出 **stream** 形式（DB::DuckDB 文档写明），
        # 因此 file 形式必须走 Raku 编码器，否则写出的是没有 magic/footer
        # 的 stream 字节，外部读取器会当成 stream。
        if $format eq 'stream' && $!session.conn.arrow-available {
            my $viewname = '__duckula_ipc_' ~ (++$IPC-VIEW-SEQ);
            $!session.conn.execute("CREATE TEMP VIEW $viewname AS ($!relation-sql)");
            # 原生返回 Blob 而不是 Buf；以前声明成 Buf 会在赋值处类型检查失败，
            # 同样被 CATCH 吞掉、静默回退。声明 Blob 两者都能接（Buf ~~ Blob）。
            my Blob $result;
            try {
                $result = $!session.conn.to-arrow-ipc($viewname);
            }
            CATCH { }
            $!session.conn.execute("DROP VIEW IF EXISTS $viewname");
            # 公共 API 是 Buf（可变、可直接切）；原生给 Blob，转一下。
            return $result.Buf if $result.defined;
        }
        # 兜底：Raku 编码路径
        my $a = self.arrow;
        LEAVE $a.free if $a.defined;
        $a.ipc-buf(:$format);
    }

    # ---------------------------------------------------------------- 写出

    #| 写成 Parquet，返回行数。
    #|
    #| 数据不出 DuckDB：`COPY (<relation-sql>) TO ...` 由 DuckDB 自己做，
    #| 一行都不经过 Raku。压缩默认 zstd（同 pandas 的 pyarrow 默认之外更省），
    #| 可选 uncompressed / snappy / gzip / brotli / lz4 / lz4_raw。
    method to-parquet(Str:D $path, Str:D :$compression = 'zstd' --> Int) {
        Duckula::Write::write-parquet($!session, $!relation-sql, $path,
                                      :$compression);
    }

    #| 写成 CSV，返回行数。
    #|
    #| `:$delimiter` / `:$quote` 必须是单字符；`:$null` 给定后空值写成它。
    #| 路径与选项都经过转义，文件名里带单引号也不会变成注入点。
    method to-csv(
        Str:D $path,
        Bool:D :$header = True,
        Str:D :$delimiter = ',',
        Str:D :$quote = '"',
        Str :$null,
        --> Int
    ) {
        Duckula::Write::write-csv($!session, $!relation-sql, $path,
                                  :$header, :$delimiter, :$quote, :$null);
    }

    #| 写成 JSON，返回行数。`:format<array>`（默认）产出 JSON 数组，
    #| `:format<newline-delimited>` 产出 NDJSON。路径走转义。
    method to-json(Str:D $path, Str:D :$format = 'array' --> Int) {
        Duckula::Write::write-json($!session, $!relation-sql, $path, :$format);
    }

    #| 写成 XLSX，返回行数。有 DuckDB excel 扩展且用默认 sheet 名时直接走
    #| COPY，数据不进 Raku；自定义 sheet 名或没扩展时走纯 Raku 兜底。
    #| rows/names 传 thunk：原生路径不取行，兜底路径才惰性物化，
    #| 避免大结果集为了导出而被整张拉进 Raku 内存。
    method to-excel(Str:D $path, Str:D :$sheet = 'Sheet1' --> Int) {
        Duckula::Write::write-excel($!session, $!relation-sql, $path,
                                    :$sheet,
                                    rows  => -> { self.rows },
                                    names => -> { self.names });
    }

    #| 变成一张真表（`CREATE TABLE ... AS`），返回行数。
    #|
    #| 数据不出库，所以不受沙箱限制，也比落文件快。`:replace` 默认 True
    #| （对齐 pandas 的 `to_sql(if_exists => 'replace')`）；`:temporary` 建
    #| 连接级临时表。
    method to-table(
        Str:D $name,
        Bool:D :$replace = True,
        Bool:D :$temporary = False,
        --> Int
    ) {
        Duckula::Write::create-table($!session, $!relation-sql, $name,
                                     :$replace, :$temporary);
    }

    #| 把本 Frame 写进 SQL 库的表（对标 pandas `DataFrame.to_sql`，v0.29.0）。
    #| 不给 `:$db` 时等价于 `to-table`（写当前库）；给了就 ATTACH 外部库再写。
    #| `:if-exists` 三态 fail / replace（默认）/ append。
    method to-sql(
        Str:D $table,
        Str :$db,
        Str :$alias = 'duckula_ext',
        Str :$schema,
        Str:D :$if-exists = 'replace',
        --> Int
    ) {
        $!session.to-sql(
            $table, self, :$db, :$alias, :$schema, :$if-exists
        );
    }

    #| 把本 Frame 写进 SQLite 的表（v1.1.0）。
    #| `:if-exists` 三态 fail / replace（默认）/ append。
    method to-sqlite(
        Str:D $table,
        Str :$db!,
        Str :$alias = 'duckula_sqlite',
        Str:D :$if-exists = 'replace',
        --> Int
    ) {
        $!session.to-sqlite($table, self, :$db, :$alias, :$if-exists);
    }

    #| 追加到已有表（`INSERT INTO ... SELECT`），返回插入行数。
    #|
    #| 列按位置对齐。表不存在、列数与类型不兼容都让 DuckDB 当场报错 ——
    #| 这里不替它猜。
    method append-to(Str:D $table --> Int) {
        Duckula::Write::insert-into($!session, $!relation-sql, $table);
    }

    #| 在当前 Frame 上执行一段 SQL，`self` 指代它自己。
    #| 绑定方式见 Session.sql-on-frame（临时视图，不是子查询）。
    method sql(Str:D $sql,
               *@args where { @args.all ~~ Any },
               *%named where { %named ~~ Associative },
               Bool :$unsafe = False --> Duckula::Frame) {
        $!session.sql-on-frame(self, $sql, |@args, |%named, :$unsafe);
    }

    #| 由一条 SQL 派生出新 Frame（同会话）。
    #|
    #| 存在的意义是给 `GroupBy` 这类外部模块用：它们握着「上游 Frame」，
    #| 需要造下游 Frame，但不能 `use Duckula::Frame`（会与 Frame 的
    #| `use Duckula::GroupBy` 形成预编译循环）。有了这个方法，它们只要
    #| `$frame.derived($sql)`，一个类型名都不用写。
    method derived(Str:D $sql, List :$index-cols, Hash :$dtype-meta,
                   Mu :$row-index-col --> Duckula::Frame) {
        Duckula::Frame.new(
            session    => $!session,
            relation-sql => $sql,
            index-cols => $index-cols.defined ?? $index-cols !! $!index-cols,
            dtype-meta => $dtype-meta.defined ?? $dtype-meta !! $!dtype-meta,
            row-index-col => $row-index-col.defined ?? $row-index-col !! $!row-index-col,
        );
    }

    #| 给 collect 出来的 Frame 贴上惰性路径声明的 dtype 元数据。
    method with-dtype-meta(Hash:D $meta --> Duckula::Frame) {
        self.derived($!relation-sql, :dtype-meta($meta));
    }

    #| 取一列，返回 Series（ColumnView 的薄包装，零拷贝）。
    #|
    #| **优先复用全表 views**：Session.sql 已经 query 过一次 relation-sql，
    #| rows() / !materialize 缓存了 @!views —— column() 从全量 views 里按
    #| 列名索引挑一列，**零额外查询**。只有物化过（$!result 已 Nil）或 views
    #| 不可用时才退回单列查询 `SELECT "name" FROM (rel)`。
    #|
    #| 要一次取多列，改用 `.select` 取齐，或直接在 SQL 里聚合 —— 聚合结果
    #| 只有一行，进 Raku 也便宜。
    method column(Str:D $name --> Duckula::Series) {
        # 优先复用全表 @!views（rows() / !materialize 留下的）。
        # column-views 是 Result 唯一 reader，但 @!views 一旦缓存就不碰 Result 了 ——
        # 所以只要 views 已经在，这里零查询就能从全量 views 里按索引挑一列。
        self!ensure-names;
        my Int $idx = @!names.first(* eq $name, :k);

        if $idx.defined && !$!materialized {
            self!ensure-views;
            if @!views.elems >= $idx + 1 {
                return Duckula::Series.new(
                    name => $name, view => @!views[$idx], result => $!result, frame => self,
                    dtype => $!dtype-meta{$name},
                );
            }
        }

        # 物化过或没 views：退回单列查询。
        my Str $sql = 'SELECT ' ~ quote-ident($name)
                    ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_col';
        my $res = $!session.conn.query($sql);
        my List $views = $res.column-views.List;

        return Duckula::Series.new(
            name => $name, view => $views[0], result => $res, frame => self,
            dtype => $!dtype-meta{$name},
        );

        CATCH {
            default {
                my $orig = $_;
                my Bool $known = try { self!ensure-names; $!names-known } // False;
                die Duckula::X::Frame.new(
                    reason => "no column named '$name'; available: "
                            ~ (@!names // ()).join(', ')
                ) if $known && $name ∉ @!names.Set;
                $orig.rethrow;
            }
        }
    }

    # ---------------------------------------------------------------- 逻辑索引
    #
    # 不藏一份 pandas 式的 Index 元数据：行号是一列显式数据，跟着行走。
    # 因此 sort / filter / concat 之后不需要「元数据传播」，也不会走丢。
    # 语义细节见 Duckula::Index 与 ARCHITECTURE §8.19。

    #| 显式行号列（Polars 的 with_row_index）。0 基，同名列被覆盖。
    method with-row-index(
        Str:D :$name = 'index',
        Int:D :$offset = 0,
        --> Duckula::Frame
    ) {
        my Bool $replace = $name ∈ self.names.Set;
        self.derived(with-row-index-sql(
            $!relation-sql, $name, :$replace, :$offset,
        ), row-index-col => $name);
    }

    #| 索引值对象（v0.28.0）。无参时返回 IndexLabels：有 key 就是 key 列，
    #| 没有 key 就用 0 基行号充当单 level。旧的 :name/:offset 形态仍返回
    #| raw Series，保持 v0.21.0 以来的用法不变。
    multi method index(--> Duckula::IndexLabels) {
        Duckula::IndexLabels.new(
            frame     => self,
            levels    => $!index-cols.List,
            row-based => $!index-cols.elems == 0,
        );
    }

    multi method index(Str:D :$name!, Int:D :$offset = 0 --> Any) {
        my $src = $name ∈ self.names.Set
            ?? self
            !! self.with-row-index(:$name, :$offset);
        $src.column($name);
    }

    #| 按行号取子集。Int / Range / Positional，负数从末尾算。
    #|
    #| 只有被 `with-row-index` 标记过的列才当作稳定行号复用；数据里恰好有
    #| 一列叫 `index`/`rn` 时按位置重新编号 —— 临时行号列只用于过滤，
    #| 结果里 EXCLUDE 掉（不会多出一列），也不会拿真实数据去过滤。
    #| 列里根本没有 `name` 时则新增这一列，与 Polars 的 with_row_index 一致。
    method iloc(Mu $rows where { $rows ~~ Any },
                Str:D :$name = 'index' --> Duckula::Frame) {
        my @names = self.names;
        my Set $has = @names.Set;
        my Bool $reuse = $!row-index-col.defined
                       && $!row-index-col eq $name
                       && $has{$name};

        # 越界下标以前静默丢行（`iloc([9])` 在 3 行表上得到 0 行），
        # 与 pandas 的 IndexError 相反；这里先按总行数校验一遍。
        # 复用已有行号列时 `:name` 选的是**行号值**不是位置（`filter` 之后
        # 仍要能按原行号取回，见 t/23），不做位置越界校验。
        if !$reuse && ($rows ~~ Int:D || $rows ~~ Positional:D) {
            my Int $total = self.elems;
            # 空表保持旧语义：返回空（t/23 明确断言 head(0).iloc(-1) 为空）。
            if $total > 0 {
                my @want = $rows ~~ Int:D ?? ($rows,) !! $rows.List;
                for @want -> $i {
                    die Duckula::X::Frame.new(
                        reason => "iloc: position $i is out of bounds for $total rows"
                    ) unless $i >= -$total && $i < $total;
                }
            }
        }

        if !$reuse && !$has{$name} {
            my $src = self.with-row-index(:$name);
            return $src.derived(iloc-sql($src.relation-sql, $name, $rows,
                                         $src.names.List));
        }

        my Str $key = $reuse ?? $name
                    !! private-name(@names, '__duckula_iloc_rn');
        my Str $out = iloc-sql(
            ($reuse ?? self !! self.with-row-index(:name($key))).relation-sql,
            $key, $rows, @names, :drop($reuse ?? Str !! $key),
        );

        Duckula::Frame.new(
            session       => $!session,
            relation-sql  => $out,
            index-cols    => $!index-cols,
            dtype-meta    => $!dtype-meta,
            row-index-col => $!row-index-col,
        );
    }

    #| 给 collect 出来的 Frame 补上惰性路径记录的行号列标记。
    method with-row-index-meta(Str:D $name --> Duckula::Frame) {
        self.derived($!relation-sql, row-index-col => $name);
    }

    #| 按列值定位（pandas `.loc` 的单列形态）。多条件可链式。
    #| 值走 Expr 的参数绑定，列名过白名单。
    multi method loc(Str:D $col, Mu $value --> Duckula::Frame) {
        die Duckula::X::Frame.new(
            reason => "loc: no column named '$col'; available: {self.names.join(', ')}"
        ) unless $col ∈ self.names.Set;
        self.filter(col($col) == $value);
    }

    #| pandas 风格的标签定位：单 level 传标量，MultiIndex 传完整标签元组。
    multi method loc(Mu $label --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(
            reason => 'loc(label) needs a key; call set-index first'
        ) unless @keys.elems;
        self.filter(index-loc-expr(@keys, $label));
    }

    #| MultiIndex 横切：按某一层取值过滤，并把该层从索引里摘掉。
    method xs(Mu $value, Mu :$level = 0 --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(reason => 'xs needs a key; call set-index first')
            unless @keys.elems;
        my Int $i = level-index(@keys, $level);
        my @rest = remove-level(@keys, $i);
        my $f = self.filter(col(@keys[$i]) == $value);
        @rest.elems ?? $f.set-index(@rest) !! $f.reset-index;
    }

    #| 按索引 level 排序；多列用 ORDER BY 多键，纯 SQL 不搬数据。
    method sort-index(Bool :$desc = False --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(reason => 'sort-index needs a key; call set-index first')
            unless @keys.elems;
        my Str $order = @keys.map({
            quote-ident($_) ~ ($desc ?? ' DESC' !! ' ASC')
        }).join(', ');
        self.derived('SELECT * FROM (' ~ $!relation-sql
                     ~ ') AS __duckula_sort_index ORDER BY ' ~ $order);
    }

    #| 交换两层的位置，只改元数据，SQL 一行不动。
    method swaplevel(Mu $a = 0, Mu $b = 1 --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(reason => 'swaplevel needs at least two levels')
            unless @keys.elems >= 2;
        self.derived($!relation-sql,
                     index-cols => swap-levels(@keys, $a, $b));
    }

    method droplevel(Mu $level = -1 --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(reason => 'droplevel needs a key; call set-index first')
            unless @keys.elems;
        self.derived($!relation-sql,
                     index-cols => remove-level(@keys, $level));
    }

    method get-level-values(Mu $level --> Duckula::Series) { self.index.get-level-values($level) }

    # ---------------------------------------------------------------- 声明式 key 索引
    #
    # v0.21.0 的行号列是「按位置取」；这里的 key 是「按身份对齐」。
    # key 列的清单随 Frame 派生传播（derived 统一出口），但列本身一直是普通列。

    #| 把若干列声明为逻辑 key（pandas 的 `set_index`）。
    #| 与 pandas 不同：key 列**不从数据里消失**，所以不需要 reset_index 才能取回。
    method set-index(*@cols where { @cols.all ~~ Any },
                     Bool :$append = False,
                     *%extra where { %extra ~~ Associative }
                     --> Duckula::Frame) {
        reject-named(%extra, 'set-index');
        my @flat = flatten-args(@cols);
        my @keys = $append ?? (|$!index-cols.List, |@flat) !! @flat;
        check-index-cols(@keys, self.names, 'set-index');
        self.derived($!relation-sql, index-cols => @keys.List);
    }

    #| 清掉 key 声明。`:drop` 会顺手把 key 列也删掉（key 列本来就是普通列）。
    multi method reset-index(Bool :$drop = False --> Duckula::Frame) {
        my @keys = self.index-cols.List;
        return self unless @keys.elems;
        my $f = self.derived($!relation-sql, index-cols => ());
        $drop ?? $f.drop(@keys) !! $f;
    }

    #| 只摘掉一个 level（MultiIndex），列本身保留。
    multi method reset-index(
        Mu $level,
        Bool :$drop = False,
        --> Duckula::Frame
    ) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(reason => 'reset-index needs a key; call set-index first')
            unless @keys.elems;
        my @rest = remove-level(@keys, $level);
        my $f = self.derived($!relation-sql, index-cols => @rest.List);
        $drop ?? $f.drop((@keys[level-index(@keys, $level)],).List) !! $f;
    }

    #| 按 key 值重排/过滤，对应 pandas 的 `reindex`。
    #|
    #|   $df.set-index('id').reindex(3, 1, 2);      # 单列 key，直接传标量
    #|   $df.set-index(<id g>).reindex((1,'a'), (2,'b'));  # 多列 key
    #|
    #| 给定顺序原样输出；没有对应行的 key 留一行全 NULL（LEFT JOIN）。
    multi method reindex(Mu :$fill = Any --> Duckula::Frame) { self.head(0) }

    multi method reindex(
        +@rows where { @rows ~~ Positional },
        Mu :$fill = Any,
        --> Duckula::Frame
    ) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(
            reason => 'reindex needs a key; call set-index first'
        ) unless @keys.elems;

        my @raw = @rows.elems == 1 && @rows[0] ~~ Positional
            ?? @rows[0].List !! @rows.List;
        my @norm = @raw.map({ ($_ ~~ Positional ?? $_.List !! ($_,).List).item }).List;
        return self.head(0) unless @norm.elems;

        self.derived(reindex-sql(
            $!relation-sql, @keys, @norm, self.names, :$fill,
        ));
    }

    #| 选若干列，返回新的 Frame（SQL 层面只投影这些列）。
    #|
    #| 列名一律过 quote-ident + 白名单（§9.5.3）：
    #|   - quote-ident 保证任何字符都退化成合法标识符；
    #|   - 白名单保证写错的列名当场报错，而不是静默多出一个 NULL 列。
    method select(*@cols where { @cols.all ~~ Any },
                  *%extra where { %extra ~~ Associative }
                  --> Duckula::Frame) {
        reject-named(%extra, 'select');
        my @flat = @cols.elems == 1 && @cols[0] ~~ Positional
            ?? @cols[0].List
            !! @cols.List;

        die Duckula::X::Frame.new(reason => 'select() needs at least one column')
            unless @flat.elems;

        my Set $known = self.names.Set;
        my @picked;
        for @flat -> $c {
            my Str $n = $c.Str;
            die Duckula::X::Frame.new(
                reason => "no column named '$n'; available: {self.names.join(', ')}"
            ) unless $known{$n};
            @picked.push: quote-ident($n);
        }

        self.derived("SELECT {@picked.join(', ')} "
                          ~ "FROM ({$!relation-sql}) AS __duckula_select");
    }

    #| 表达式引用的列必须在 names 里，否则拼错的列名会被 DuckDB 静默当成
    #| 「未知标识符」报错，或者更糟——在外层子查询里意外绑定到别的列。
    method !check-columns(Set $cols, Str:D $op --> Nil) {
        return unless $cols.elems;
        my Set $known = self.names.Set;
        for $cols.keys.sort -> $c {
            die Duckula::X::Frame.new(
                reason => "$op refers to unknown column '$c'; "
                        ~ "available: {self.names.join(', ')}"
            ) unless $known{$c};
        }
    }

    #| 过滤行。表达式版本，列名已在 col() 里过 quote-ident：
    #|
    #|   $df.filter(col('amount') > 100);
    #|   $df.filter((col('city').starts-with('北')) & (col('amount') > 100));
    multi method filter(Duckula::Expr:D $pred --> Duckula::Frame) {
        self!check-columns($pred.columns, 'filter');
        self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_filter "
                          ~ "WHERE {$pred.render}");
    }

    #| 过滤行。SQL 片段版本，值必须走 `?` 绑定：
    #|
    #|   $df.filter('city = ?', $city);
    #|
    #| 片段里的列名是裸写的（这是受信代码入口），但值和语句边界仍然受网关保护：
    #| 不许夹带多条语句，`?` 个数必须与实参一致。
    multi method filter(Str:D $pred,
                        *@args where { @args.all ~~ Any },
                        *%extra where { %extra ~~ Associative }
                        --> Duckula::Frame) {
        reject-named(%extra, 'filter');
        check-fragment($pred, :params(@args.elems));
        my Str $p = @args.elems ?? render-bindings($pred, @args) !! $pred;
        self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_filter "
                          ~ "WHERE $p");
    }

    #| 新增（或覆盖）一列：
    #|
    #|   $df.with-column((col('amount') * 1.1).alias('amount_taxed'));
    #|   $df.with-column(col('city').upper, :name<city_up>);
    #|   $df.with-column(col('amount').sum.over('dept').alias('dept_total'));
    #|
    #| 三种输入各走一条路：
    #|   - 窗口表达式（`.over` / `.cum-sum` / `.rank` …）：原样拼上；
    #|   - 裸聚合（`col('x').sum`）：补 `OVER ()` 变成逐行广播 —— 这是 Polars
    #|     `with_columns(pl.col('x').sum())` 的语义，也是 pandas
    #|     `df['t'] = df['x'].sum()` 的语义。不补的话 DuckDB 会按全表聚合处理，
    #|     整个 frame 当场塌成一行；
    #|   - 聚合混在算术里（`sum(x) / count(*)`）：补不了 OVER，因为 OVER 只能
    #|     跟在一个函数调用后面，所以直接报错并告诉用户怎么写。
    multi method with-column(
        Duckula::Expr:D $e,
        Str :$name,
        --> Duckula::Frame
    ) {
        my $raw = $name // $e.as;
        die Duckula::X::Frame.new(
            reason => 'with-column needs an alias: '
                    ~ 'use .alias("name") on the expression or pass :name<name>'
        ) unless $raw.defined && $raw.Str ne '';
        my Str $n = $raw.Str;

        self!check-columns($e.columns, 'with-column');

        my Str $expr = $e.render;

        if $e.window.defined {
            # 已经是窗口函数，自带 OVER (…)，不用再动。
        } elsif $e.bare-agg {
            $expr ~= ' OVER ()';
        } elsif $e.is-aggregate {
            die Duckula::X::Frame.new(
                reason => "with-column can't use an aggregate inside a larger "
                        ~ "expression ('$expr'); put .over() on each aggregate, "
                        ~ "e.g. (col('x').sum.over / len().over)"
            );
        }

        # 覆盖已有列时必须先把旧列剔掉。`SELECT *, expr AS "v"` 会产出
        # 两个同名的 v，之后 `$df.column('v')` 只拿得到第一个（旧值），
        # 而 gist 里看起来"新值好像生效了"—— 这种静默错最难查。
        # 用显式投影而不是 `* EXCLUDE (...)`：EXCLUDE 会把新列补到末尾，
        # 列序被悄悄改掉（`(a, b, c)` 覆盖 b 变成 `(a, c, b)`）。
        my Set $known = self.names.Set;
        my Bool $replace = $n ∈ $known;

        my Str $rn = '';
        my Str $src;

        if $e.window.defined {
            # 窗口算子会**改变输出行序**：`rank() OVER (ORDER BY v DESC)` 之后
            # DuckDB 直接按 v 降序吐行，`sum() OVER (PARTITION BY g)` 之后按组
            # 聚拢。这违反了 with-column「只加一列、别动别的」的约定（五个
            # 测试用例全挂在这上面）。所以先在内层给每行钉一个扫描序行号，
            # 外层算完窗口再按它排回去。
            $rn = '__duckula_ord';
            $rn ~= '_' while $rn ∈ $known;
            $src = 'FROM (SELECT *, row_number() OVER () AS ' ~ quote-ident($rn)
                 ~ " FROM ({$!relation-sql}) AS __duckula_win_src) AS __duckula_win";
        } else {
            $src = "FROM ({$!relation-sql}) AS __duckula_with";
        }

        my @items = self.names.map(-> $c {
            $replace && $c eq $n
                ?? ($expr ~ ' AS ' ~ quote-ident($n))
                !! quote-ident($c)
        });
        @items.push: $expr ~ ' AS ' ~ quote-ident($n) unless $replace;
        @items.push: quote-ident($rn) if $e.window.defined;

        my Str $sql = 'SELECT ' ~ @items.join(', ') ~ ' ' ~ $src;

        if $e.window.defined {
            $sql = 'SELECT * EXCLUDE (' ~ quote-ident($rn) ~ ') FROM (' ~ $sql
                 ~ ') AS __duckula_win_out ORDER BY ' ~ quote-ident($rn);
        }

        self.derived($sql);
    }

    #| 一次加多列，等价于连续调用 `with-column`（Polars 的 `with_columns`）。
    #|
    #|   $df.with-columns(
    #|       col('amount').sum.over('dept').alias('dept_total'),
    #|       (col('amount') / col('dept_total')).alias('share'),
    #|   );
    #|
    #| 后一个表达式能看到前一个刚加的列。实现上把**互不依赖**的表达式合并进
    #| 同一条 SELECT：连续 N 个 `with-column` 会套 N 层子查询，SQL 长度按平方
    #| 增长（120 列约 5.6 万字符、构建 5.7 秒）；合并后只套一层。依赖关系
    #| （引用或覆盖了同一批里刚产生的列）出现时自动断开、另起一层，因此语义
    #| 与逐个调用完全一致。
    multi method with-columns(*@exprs where { @exprs.all ~~ Any },
                               *%extra where { %extra ~~ Associative }
                               --> Duckula::Frame) {
        reject-named(%extra, 'with-columns');
        my @flat = @exprs.elems == 1 && @exprs[0] ~~ Positional
            ?? @exprs[0].List
            !! @exprs.List;

        my $f = self;
        my @batch;
        my Set $visible = $f.names.Set;
        my Set $added = Set.new;
        my Set $overwritten = Set.new;

        for @flat -> Duckula::Expr $e {
            my Str $n = ($e.as // '').Str;
            my Set $cols = $e.columns.Set;
            my Bool $safe = @batch.elems == 0
                || ($cols ⊆ $visible
                    && ($cols ∩ $added).elems == 0
                    && ($cols ∩ $overwritten).elems == 0
                    && $n ∉ $added
                    && $n ∉ $overwritten);

            if !$safe {
                $f = self!merge-with-columns($f, @batch);
                @batch = ();
                $visible = $f.names.Set;
                $added = Set.new;
                $overwritten = Set.new;
            }

            @batch.push: $e;
            $added = $added ∪ set($n) if $n ne '';
            $overwritten = $overwritten ∪ set($n) if $n ne '' && $n ∈ $visible;
        }

        $f = self!merge-with-columns($f, @batch) if @batch.elems;
        $f;
    }

    #| 把一批互不依赖的表达式一次投影出去。语义与逐个 `with-column` 相同：
    #| 同名覆盖留在原位、`bare-agg` 补 `OVER ()`、窗口表达式统一钉行号再排回。
    method !merge-with-columns(Duckula::Frame:D $f, @exprs --> Duckula::Frame) {
        return $f unless @exprs.elems;

        my Set $known = $f.names.Set;
        my Bool $win = @exprs.first({ $_.window.defined }).defined;

        my Str $rn = '';
        my Str $src;
        if $win {
            $rn = '__duckula_ord';
            $rn ~= '_' while $rn ∈ $known;
            $src = 'FROM (SELECT *, row_number() OVER () AS ' ~ quote-ident($rn)
                 ~ ' FROM (' ~ $f.relation-sql ~ ') AS __duckula_win_src) AS __duckula_win';
        } else {
            $src = 'FROM (' ~ $f.relation-sql ~ ') AS __duckula_with';
        }

        my @out-names = $f.names.List;
        my @items = @out-names.map({ quote-ident($_) });

        for @exprs -> Duckula::Expr $e {
            my Str $n = ($e.as // '').Str;
            die Duckula::X::Frame.new(
                reason => 'with-column needs an alias: '
                        ~ 'use .alias("name") on the expression or pass :name<name>'
            ) unless $n ne '';

            $f!check-columns($e.columns, 'with-column');

            my Str $expr = $e.render;
            if $e.window.defined {
                # 已经是窗口函数，自带 OVER (…)，不用再动。
            } elsif $e.bare-agg {
                $expr ~= ' OVER ()';
            } elsif $e.is-aggregate {
                die Duckula::X::Frame.new(
                    reason => "with-column can't use an aggregate inside a larger "
                            ~ "expression ('$expr'); put .over() on each aggregate, "
                            ~ "e.g. (col('x').sum.over / len().over)"
                );
            }

            my $idx = @out-names.first($n, :k);
            if $idx.defined {
                @items[$idx] = $expr ~ ' AS ' ~ quote-ident($n);
            } else {
                @out-names.push: $n;
                @items.push: $expr ~ ' AS ' ~ quote-ident($n);
            }
        }

        @items.push: quote-ident($rn) if $win;
        my Str $sql = 'SELECT ' ~ @items.join(', ') ~ ' ' ~ $src;
        if $win {
            $sql = 'SELECT * EXCLUDE (' ~ quote-ident($rn) ~ ') FROM (' ~ $sql
                 ~ ') AS __duckula_win_out ORDER BY ' ~ quote-ident($rn);
        }
        $f.derived($sql);
    }

    #| 按列分组，返回中间对象，必须接 `.agg(...)` 或 `.count`：
    #|
    #|   $df.group-by('city').agg(col('amount').sum.alias('total'));
    #|   $df.group-by('city', 'country').agg(len().alias('n'));
    #|   $df.group-by(col('city').upper.alias('city_up')).agg(col('amount').max);
    #|
    #| 列名（含表达式里引用到的列）一律过白名单，拼错当场报错。
    multi method group-by(*@keys where { @keys.all ~~ Any },
                          *%extra where { %extra ~~ Associative }
                          --> Duckula::GroupBy) {
        reject-named(%extra, 'group-by');
        my @flat = @keys.elems == 1 && @keys[0] ~~ Positional
            ?? @keys[0].List
            !! @keys.List;

        my @exprs = @flat.map(-> $k {
            $k ~~ Duckula::Expr ?? $k !! col($k.Str);
        });

        for @exprs -> Duckula::Expr $e {
            self!check-columns($e.columns, 'group-by');
        }

        Duckula::GroupBy.new(frame => self, keys => @exprs);
    }

    #| 全表聚合，不分组：
    #|
    #|   $df.agg(len().alias('n'), col('amount').sum.alias('total'));
    #|
    #| 内部就是「零个分组键的 group-by」，所以两种写法的语义完全一致。
    method agg(*@aggs where { @aggs.all ~~ Any },
               *%extra where { %extra ~~ Associative }
               --> Duckula::Frame) {
        reject-named(%extra, 'agg');
        Duckula::GroupBy.new(frame => self, keys => ()).agg(|@aggs);
    }

    #| 和另一张表连接，返回新 Frame（仍然只是 SQL）。
    #|
    #|   $orders.join($depts, on => 'dept_id');                  # 同名键
    #|   $orders.join($depts, on => <dept_id region>);           # 多个同名键
    #|   $orders.join($depts, on => 'dept_id' => 'did');         # 异名键（Pair）
    #|   $orders.join($depts, on => 'dept_id', :how<left>);
    #|   $orders.join($depts, on => 'dept_id', :how<anti>);
    #|   $orders.join($depts, :how<cross>);                      # 笛卡尔积
    #|
    #| `:how` 取 inner（默认）/ left / right / full（同 outer）/ semi / anti /
    #| cross。semi / anti 只输出左表的列。
    #|
    #| 列名冲突时右侧列自动加 `:suffix`（默认 `_right`），且只在真的撞名时加。
    #| 连接键的右侧列不重复输出（和 SQL 的 `USING` 语义一致）。
    multi method join(
        Duckula::Frame:D $right,
        Mu :$on = Any,
        Str :$how = 'inner',
        Str :$suffix = '_right',
        Str :$validate,
        Bool :$indicator = False,
        --> Duckula::Frame
    ) {
        join-frames(self, $right, :$on, :$how, :$suffix, :$validate, :$indicator);
    }

    #| pandas 风格的近似连接（merge_asof）：按有序键找最近的前/后一行。
    #|
    #|   $left.merge-asof($right, :on<ts>);                    # backward（默认）
    #|   $left.merge-asof($right, :on<ts>, :by<symbol>);       # 分组内匹配
    #|   $left.merge-asof($right, :on<ts>, :direction<nearest>, :tolerance(3));
    #|
    #| backward/forward 下推 DuckDB 原生 ASOF JOIN；nearest 用距离排序取
    #| 第一行（无原生 ASOF 模式，代价更高）。`:how` 取 left（默认）/ inner。
    method merge-asof(
        Duckula::Frame:D $right,
        Mu :$on!, Mu :$by = Any, Str :$direction = 'backward', Str :$how = 'left',
        Mu :$tolerance = Any, Str :$suffix = '_right',
        --> Duckula::Frame
    ) {
        my Str $lk = $on ~~ Pair ?? $on.key.Str
                   !! ($on ~~ Positional ?? $on[0].Str !! $on.Str);
        my $dtype = $!dtype-meta{$lk}.defined
            ?? $!dtype-meta{$lk} !! self.dtype-of($lk);
        my %spec = asof-layout(
            self.names, $right.names,
            :$on, :$by, :$direction, :$how, :$tolerance, :$suffix,
            :key-dtype($dtype),
        );
        self.derived(asof-sql($!relation-sql, $right.relation-sql, %spec));
    }

    #| pandas 的 `pipe`：把当前 Frame 作为第一个参数交给闭包，便于链式复用。
    method pipe(Callable:D $fn,
                *@args where { @args.all ~~ Any },
                *%kw where { %kw ~~ Associative }
                --> Any) { $fn(self, |@args, |%kw) }

    #| 按声明的 key 做 FULL OUTER JOIN，每列左值优先、右值兜底。
    method combine-first(Duckula::Frame:D $other --> Duckula::Frame) {
        my @ka = self.index-cols.List;
        my @kb = $other.index-cols.List;
        die Duckula::X::Frame.new(
            reason => 'combine-first needs matching index keys on both frames'
        ) unless @ka.elems && @ka eqv @kb && $other.session === $!session;
        self.derived(combine-first-sql(
            $!relation-sql, $other.relation-sql, @ka,
            self.names, $other.names,
        ));
    }

    #| 检查声明的 index 是否有重复标签：有就报错，否则 True。
    method verify_integrity(--> Bool) {
        my @keys = self.index-cols.List;
        die Duckula::X::Frame.new(
            reason => 'verify_integrity needs a key; call set-index first'
        ) unless @keys.elems;
        my Str $q = 'SELECT ' ~ @keys.map({ quote-ident($_) }).join(', ')
                  ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_vi '
                  ~ 'GROUP BY ' ~ @keys.map({ quote-ident($_) }).join(', ')
                  ~ ' HAVING count(*) > 1 LIMIT 1';
        die Duckula::X::Frame.new(
            reason => 'index labels are not unique'
        ) if $!session.conn.query($q).arrays.List.elems;
        True;
    }

    #| 按某列排序。列名过 quote-ident + 白名单。
    multi method sort-values(
        Str:D $column,
        Bool :$desc = False,
        --> Duckula::Frame
    ) {
        my Set $known = self.names.Set;
        die Duckula::X::Frame.new(
            reason => "no column named '$column'; available: {self.names.join(', ')}"
        ) unless $known{$column};

        self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_sort "
                          ~ "ORDER BY {quote-ident($column)}" ~ ($desc ?? ' DESC' !! ''));
    }

    # ---------------------------------------------------------------- 清洗与重塑

    #| 纵向拼接若干 Frame（pandas 的 `pd.concat` / Polars 的 `pl.concat`）。
    #|
    #|   $a.concat($b);
    #|   $a.concat($b, $c);
    #|   $a.concat($b, :strict);   # 列名必须完全一致
    #|
    #| 列按**名字**对齐（`UNION ALL BY NAME`）：缺的列补 NULL，列序沿用第一个
    #| Frame 再追加后面新出现的列。这正是 pandas `concat` 的默认行为，等价于
    #| Polars 的 `how="diagonal"`；`:strict` 对应 Polars 的 `how="vertical"`。
    #|
    #| 只认同会话的 Frame 拼接：跨会话拼出来的 SQL 会在错误的连接上执行，
    #| 结果要么报错要么含糊，不如在这里拦住。
    multi method concat(*@others where { @others.all ~~ Any },
                        Bool :$strict = False,
                        *%extra where { %extra ~~ Associative }
                        --> Duckula::Frame) {
        reject-named(%extra, 'concat');
        my @flat = flatten-args(@others);
        die Duckula::X::Frame.new(
            reason => 'concat needs at least one other frame'
        ) unless @flat.elems;

        my @frames;
        @frames.push: self;

        for @flat -> $f {
            die Duckula::X::Frame.new(
                reason => 'concat expects Frames, got ' ~ $f.^name
            ) unless $f ~~ Duckula::Frame;
            die Duckula::X::Frame.new(
                reason => 'concat: every frame must belong to the same session'
            ) unless $f.session === $!session;
            @frames.push: $f;
        }

        if $strict {
            my @sets = @frames.map({ $_.names.List });
            check-same-columns(@sets, 'concat(:strict)');
        }

        self.derived(concat-sql(@frames.map(*.relation-sql).List));
    }

    #| 去重（pandas 的 `drop_duplicates` / Polars 的 `unique`）。
    #|
    #|   $df.unique;                          # 整行相同才算重复
    #|   $df.unique('city');                  # 按 city 去重
    #|   $df.unique(<city dept>, :keep<last>);
    #|   $df.unique('city', :keep<none>);     # 只留 city 出现一次的行
    #|   $df.unique('city', :keep<any>);      # 最省，但不保证行序
    #|
    #| `first` / `last` / `none` 都**保持输入行序**：SQL 没有天然行序，所以
    #| 先钉扫描序行号、去重后再按它排回来（`Duckula::Clean::unique-sql`）。
    multi method unique(*@subset where { @subset.all ~~ Any },
                        Str :$keep = 'first',
                        *%extra where { %extra ~~ Associative }
                        --> Duckula::Frame) {
        reject-named(%extra, 'unique');
        my @names = self.names;
        my @cols = cols-or-all(flatten-args(@subset), @names);
        need-cols(@cols, @names, 'unique');

        self.derived(unique-sql($!relation-sql, @cols, $keep, @names));
    }

    #| 单列频次表（pandas 的 `value_counts`）。
    #|
    #|   $df.value-counts('city');
    #|   # city | count
    #|   # 北京 | 3
    #|   # 上海 | 2
    #|
    #| `:normalize` 再加一列 `proportion`（占比，分母是**非空**行数，同 pandas）；
    #| `:keep-nulls` 让 NULL 也成为一个分组（默认丢，同 pandas）；`:sort(False)`
    #| 关掉按计数降序。
    method value-counts(
        Str:D $column,
        Bool :$sort = True,
        Bool :$normalize = False,
        Bool :$keep-nulls = False,
        --> Duckula::Frame
    ) {
        self.derived(value-counts-sql(
                $!relation-sql, $column, self.names,
                :$sort, :$normalize, :$keep-nulls,
            ));
    }

    #| 改列名（pandas 的 `rename` / Polars 的 `rename`）。
    #|
    #|   $df.rename('amount' => '金额');
    #|   $df.rename('a' => 'b', 'b' => 'c');      # 一次调用里可链式换名
    #|   $df.rename(%( a => 'b' ));
    #|   $df.rename('nope' => 'x', :!strict);     # 忽略陌生列名
    #|
    #| 未改名的列原样保留。新名撞上「没被换走的已有列」直接报错 —— 否则会
    #| 产出两列同名，之后按名取值只拿得到前一个。
    multi method rename(*@maps where { @maps.all ~~ Any },
                        Bool :$strict = True,
                        *%extra where { %extra ~~ Associative }
                        --> Duckula::Frame) {
        reject-named(%extra, 'rename');
        my $map = @maps.elems == 1 ?? @maps[0] !! @maps.List;
        my @items = rename-items(self.names, $map, :$strict);
        my $f = self.derived('SELECT ' ~ @items.join(', ')
                          ~ " FROM ({$!relation-sql}) AS __duckula_rename");
        # key 元数据跟着改名走，不能指向已经不存在的列。
        if $!index-cols.elems {
            my %ren;
            for as-pairs($map, 'rename') -> $p {
                %ren{$p.key.Str} = $p.value.Str;
            }
            my @keys = $!index-cols.List.map({
                %ren{$_}:exists ?? %ren{$_} !! $_
            }).List;
            $f = $f.set-index(@keys);
        }
        $f;
    }

    #| 删列（pandas 的 `drop(columns=…)` / Polars 的 `drop`）。
    #|
    #|   $df.drop('tmp');
    #|   $df.drop(<tmp raw>);
    #|
    #| 想把列删光会报错 —— 零列的 Frame 之后什么都做不了，这通常是笔误。
    multi method drop(*@cols where { @cols.all ~~ Any },
                      *%extra where { %extra ~~ Associative }
                      --> Duckula::Frame) {
        reject-named(%extra, 'drop');
        my @dropped = flatten-args(@cols);
        my @items = drop-items(self.names, @dropped);
        my $f = self.derived('SELECT ' ~ @items.join(', ')
                          ~ " FROM ({$!relation-sql}) AS __duckula_drop");
        # 被删掉的 key 列要一起从元数据里摘掉。
        if $!index-cols.elems {
            my @keys = $!index-cols.List.grep({ $_ ∉ @dropped.Set }).List;
            $f = @keys.elems ?? $f.set-index(@keys) !! $f.reset-index;
        }
        $f;
    }

    #| 删掉含空值的行（pandas 的 `dropna` / Polars 的 `drop_nulls`）。
    #|
    #|   $df.drop-nulls;                        # 任一列为空就丢
    #|   $df.drop-nulls(<city amount>);         # 只看这两列
    #|   $df.drop-nulls(:how<all>);             # 所有列都空才丢
    multi method drop-nulls(*@subset where { @subset.all ~~ Any },
                            Str :$how = 'any',
                            *%extra where { %extra ~~ Associative }
                            --> Duckula::Frame) {
        reject-named(%extra, 'drop-nulls');
        my @names = self.names;
        my @cols = cols-or-all(flatten-args(@subset), @names);
        need-cols(@cols, @names, 'drop-nulls');

        self.derived("SELECT * FROM ({$!relation-sql}) AS __duckula_nn "
                          ~ 'WHERE ' ~ null-predicate(@cols, $how));
    }

    #| 填空值（pandas 的 `fillna` / Polars 的 `fill_null` / `fill_nan`）。
    #|
    #|   $df.fill-nulls(:value(0));                     # 全部列填 0
    #|   $df.fill-nulls('amount', :value(0));
    #|   $df.fill-nulls('amount', :strategy<mean>);     # 用均值填
    #|   $df.fill-nulls('amount', :strategy<ffill>);    # 用上一个非空值填
    #|   $df.fill-nulls('amount', :strategy<bfill>);    # 用下一个非空值填
    #|
    #| `:value` 与 `:strategy` 只能给一个。策略里 `mean` / `median` 是整列聚合，
    #| 与行序无关；`ffill` / `bfill` 需要行序，会先钉一个扫描序行号、填完再按
    #| 它排回去 —— 所以「上一个」指的是**当前 Frame 的行序**，和 Polars 一样。
    #|
    #| 有类型问题时让 DuckDB 报错：`mean` 填 VARCHAR 列、`:value` 与列类型不相容
    #| 都会失败，这里不替它猜 —— 但要注意 Frame 是惰性的，错误会在物化
    #| （`gist` / `rows` / `collect`）时才出现。因此**整帧填同一个值只在列类型
    #| 相容时成立**：`fill-nulls(:value(0))` 碰上 VARCHAR 列会被拒绝，混合类型
    #| 请指定列子集。
    multi method fill-nulls(*@subset where { @subset.all ~~ Any },
                            Mu :$value = Any, Str :$strategy,
                            *%extra where { %extra ~~ Associative }
                            --> Duckula::Frame) {
        reject-named(%extra, 'fill-nulls');
        my @names = self.names;
        my @cols = cols-or-all(flatten-args(@subset), @names);
        need-cols(@cols, @names, 'fill-nulls');

        my Str $mode = fill-mode(:$value, :$strategy);
        my Bool $win = needs-seq($mode);
        my Str $seq = $win ?? private-name(@names, '__duckula_seq') !! '';

        my @items = fill-items(@cols, $mode, :$value, :$seq);

        # 用显式投影按原列序拼回去。以前是 `* EXCLUDE (cols), items...`，
        # 被填的列会被补到末尾（`(a, b, c)` 填 b 变成 `(a, c, b)`）——
        # 静默改列序，`select('a','b')` 之后就对不上了。
        my %new;
        for @cols.keys -> $i { %new{@cols[$i].Str} = @items[$i] }
        my @proj = @names.map({ %new{$_}.defined ?? %new{$_} !! quote-ident($_) });
        @proj.push: quote-ident($seq) if $win;
        my Str $proj = 'SELECT ' ~ @proj.join(', ');

        my Str $src = $win
            ?? '(SELECT *, row_number() OVER () AS ' ~ quote-ident($seq)
             ~ " FROM ({$!relation-sql}) AS __duckula_fill_src) AS __duckula_fill_w"
            !! "({$!relation-sql}) AS __duckula_fill";

        my Str $sql = $proj ~ ' FROM ' ~ $src;

        # 带 ORDER BY 的窗口可能改变输出行序（§8.9 记过），所以外面再按行号
        # 排回去，顺手把辅助列剔掉。
        if $win {
            $sql = 'SELECT * EXCLUDE (' ~ quote-ident($seq) ~ ') FROM (' ~ $sql
                 ~ ') AS __duckula_fill_out ORDER BY ' ~ quote-ident($seq);
        }

        self.derived($sql);
    }

    #| 改列类型（pandas 的 `astype` / Polars 的 `cast`）。
    #|
    #|   $df.cast(%( id => 'VARCHAR', amount => 'DECIMAL(18,4)' ));
    #|   $df.cast('id' => 'BIGINT');
    #|
    #| 没提到的列原样保留。类型名过白名单（见 `Duckula::Clean::check-type-name`）：
    #| `CAST(x AS ...)` 里的类型不能参数绑定，只能拼文本，所以必须校验。
    #| 表达式级的转换用 `col('x').cast('BIGINT')`。
    multi method cast(*@maps where { @maps.all ~~ Any },
                      Bool :$strict = False,
                      *%extra where { %extra ~~ Associative }
                      --> Duckula::Frame) {
        reject-named(%extra, 'cast');
        my @names = self.names;
        my $map = @maps.elems == 1 ?? @maps[0] !! @maps.List;
        my @pairs = as-pairs($map, 'cast');

        die Duckula::X::Frame.new(reason => 'cast needs at least one column')
            unless @pairs.elems;

        my %target;
        for @pairs -> $p {
            my Str $c = $p.key.Str;
            need-cols(($c,), @names, 'cast');
            my $d = as-dtype($p.value);
            %target{$c} = resolve-dtype($!session, $!relation-sql, $c, $d);
            check-dtype-nulls($!session, $!relation-sql, $c, %target{$c}, :$strict);
        }

        my @items = @names.map(-> $c {
            %target{$c}:exists
                ?? cast-expr-for($c, %target{$c}) ~ ' AS ' ~ quote-ident($c)
                !! quote-ident($c) ~ ' AS ' ~ quote-ident($c);
        });

        my %meta = $!dtype-meta.Hash;
        %meta{$_} = %target{$_} for %target.keys;

        self.derived('SELECT ' ~ @items.join(', ')
                          ~ " FROM ({$!relation-sql}) AS __duckula_cast",
                     :dtype-meta(%meta));
    }

    #| pandas 的拼法；语义与 cast 完全一致。
    multi method astype(*@maps where { @maps.all ~~ Any },
                        Bool :$strict = False,
                        *%extra where { %extra ~~ Associative }
                        --> Duckula::Frame) {
        reject-named(%extra, 'astype');
        self.cast(|@maps, :$strict);
    }

    #| 声明式清洗流水线（v2.3.0，对标 etlite 的 `clean`）。
    #|
    #|   $df.clean(
    #|       :trim,                                   # 文本列去首尾空白
    #|       :cast(%( amount => 'DOUBLE' )),          # 逐列转类型
    #|       :coalesce(%( city => '未知' )),          # 逐列填默认值
    #|       :rename(%( city => '城市' )),            # 改名
    #|       :drop-cols('tmp'),                      # 删列
    #|       :drop-null('amount'),                   # 任一指定列为 NULL 则删行
    #|       :dedup('id'),                           # 按键去重（保留首行）
    #|   );
    #|
    #| 顺序固定：trim → cast → coalesce → rename → drop-cols → drop-null → dedup。
    #| `trim` 只作用于文本列；`drop-null` / `dedup` 按**改名后**的输出列名工作。
    #| 本方法不做索引元数据维护（需要保索引语义请改用 rename / drop）。
    multi method clean(
        Bool :$trim = False,
        Mu :$cast = Any,
        Mu :$coalesce = Any,
        Mu :$rename = Any,
        Mu :$drop-cols = Any,
        Mu :$drop-null = Any,
        Mu :$dedup = Any,
        *%extra where { %extra ~~ Associative }
        --> Duckula::Frame
    ) {
        reject-named(%extra, 'clean');
        my @names = self.names;
        my %types = $trim ?? self.dtypes !! %();
        my Str $sql = clean-ops-sql(
            $!relation-sql, @names, %types,
            :$trim, :$cast, :$coalesce, :$rename,
            :$drop-cols, :$drop-null, :$dedup,
        );
        self.derived($sql);
    }

    #| 展开列表列（pandas / Polars 的 `explode`）。
    #|
    #|   $df.explode('tags');
    #|   $df.explode(<x y>);              # 多列按位置展开，长度不齐补 NULL
    #|   $df.explode('tags', :!keep-empty);  # 空列表/NULL 不产生行（DuckDB 原生行为）
    #|
    #| 默认把空列表与 NULL 各替换成 `[NULL]` 再展开，保留一行 NULL —— 与
    #| pandas / Polars 一致。展开列保持原名，之后还能继续 filter / select。
    multi method explode(*@cols where { @cols.all ~~ Any },
                         Bool :$keep-empty = True,
                         *%extra where { %extra ~~ Associative }
                         --> Duckula::Frame) {
        reject-named(%extra, 'explode');
        my @names = self.names;
        my @items = explode-items(@names, flatten-args(@cols), :$keep-empty);

        self.derived(project-sql($!relation-sql, @items, '__duckula_ex'));
    }

    #| 宽表转长表（pandas 的 `melt` / Polars 的 `unpivot`）。
    #|
    #|   $df.unpivot(<q1 q2>, :index<id>);
    #|   #   id | variable | value
    #|   $df.unpivot('q1', :index<id>, :variable-name<quarter>, :value-name<amount>);
    #|
    #| `on` 是要展开的值列，`index` 是保持不动的锚列。新列名撞上已有列时
    #| 自动加下划线（和辅助列同一套规则），不会静默覆盖。
    #|
    #| 值为 NULL 的行默认保留（`INCLUDE NULLS`，与 pandas `melt` 一致）；
    #| `:!keep-nulls` 切回丢 NULL 的旧行为。
    multi method unpivot(*@on where { @on.all ~~ Any },
                         Mu :$index = Any, Str :$variable-name = 'variable',
                         Str :$value-name = 'value',
                         Bool :$keep-nulls = True,
                         *%extra where { %extra ~~ Associative }
                         --> Duckula::Frame) {
        reject-named(%extra, 'unpivot');
        my @names = self.names;
        my @idx = $index.defined ?? flatten-args(($index,)) !! ();
        my @uncols = flatten-args(@on);
        @uncols = @names.grep({ !@idx.Set{$_} }) unless @uncols.elems;
        check-unpivot-columns(@uncols, @idx, @names);

        my Str $var = private-name(@names, $variable-name);
        my Str $val = private-name(@names, $value-name);

        self.derived(unpivot-sql($!relation-sql, @uncols, @idx, $var, $val, :$keep-nulls));
    }

    #| pandas 命名的 `unpivot`：`melt(id-vars => ..., value-vars => ...)`。
    #|
    #| 位置参数的 `@on` 与 `:value-vars` 等价，`:id-vars` 与 `:index` 等价；
    #| 两者同时给时以 `:index` / `:value-vars` 为准（pandas 的命名习惯）。
    multi method melt(*@on where { @on.all ~~ Any },
                      Mu :$index = Any, Mu :$id-vars = Any, Mu :$value-vars = Any,
                      Str :$var-name = 'variable', Str :$value-name = 'value',
                      Bool :$keep-nulls = True,
                      *%extra where { %extra ~~ Associative }
                      --> Duckula::Frame) {
        reject-named(%extra, 'melt');
        my $idx = $index.defined ?? $index !! $id-vars;
        my @un = @on.elems
            ?? @on.List
            !! ($value-vars.defined ?? flatten-args(($value-vars,)) !! ());
        self.unpivot(|@un, :index($idx), :variable-name($var-name),
                     :$value-name, :$keep-nulls);
    }

    #| 长表转宽表（pandas 的 `pivot_table` / Polars 的 `pivot`）。
    #|
    #|   $df.pivot(:on<quarter>, :index<id>, :values<amount>);
    #|   #   id | q1  | q2
    #|   $df.pivot(:on<quarter>, :index<id>, :values<amount>, :agg<count>);
    #|
    #| `on` 的取值决定输出列名，所以调用时要跑一次 `SELECT DISTINCT on`
    #| 拿分组值（这是唯一一个建算子时就读数据的动词，eager/lazy 都如此）。
    #| 聚合函数走白名单，见 `Duckula::Reshape::check-agg`。
    #|
    #| 为什么不用 DuckDB 原生 PIVOT：它被语句分类器判成 MULTI，过不了只读
    #| 守卫；条件聚合达到同样效果，列名还可控（§8.17）。
    method pivot(
        Mu :$on!,
        Mu :$index = Any,
        Mu :$values = Any,
        Str :$agg = 'sum',
        Bool :$keep-nulls = False,
        --> Duckula::Frame
    ) {
        my @names = self.names;
        my @idx = $index.defined ?? flatten-args(($index,)) !! ();
        my @vls = $values.defined ?? flatten-args(($values,)) !! ();
        my @on-cols = flatten-args(($on,));
        need-cols(@on-cols, @names, 'pivot');
        need-cols(@idx, @names, 'pivot');

        my @vals = @vls.elems
            ?? @vls
            !! @names.grep({ $_ ∉ @on-cols.Set && !@idx.Set{$_} }).List;
        need-cols(@vals, @names, 'pivot');
        die Duckula::X::Frame.new(reason => 'pivot: nothing left to aggregate')
            unless @vals.elems;

        # pandas 的默认 aggfunc 叫 'mean'，DuckDB 的聚合函数叫 'avg'。
        my Str $a = check-agg($agg);
        my @keys = pivot-key-tuples($!session.conn, $!relation-sql, @on-cols,
                                    (), :$keep-nulls);

        self.derived(pivot-sql($!relation-sql, @on-cols, @idx, @vals,
                               @keys, $a, :$keep-nulls));
    }

    #| 频率交叉表（pandas.crosstab）。
    #|
    #|   $df.crosstab(:index<gender>, :columns<city>);
    #|   $df.crosstab(:index<gender>, :columns<city>, :normalize<index>);
    #|
    #| `normalize` 接受 'all' / 'index' / 'columns'，True 等价于 'all'，False 等价于 ''。
    #| 给了 `values` 就变成加权表：`aggfunc(values)` 而不是每行计 1。
    method crosstab(
        Mu :$index!,
        Mu :$columns!,
        Mu :$values = Any,
        Str :$agg = 'count',
        Mu :$normalize = '',
        Mu :$fill-value = Any,
        Bool :$keep-nulls = False,
        --> Duckula::Frame
    ) {
        my @names = self.names;
        need-cols(($index,), @names, 'crosstab');
        need-cols(($columns,), @names, 'crosstab');
        need-cols(($values,), @names, 'crosstab') if $values.defined;

        my Str $how = $normalize ~~ Bool:D
            ?? ($normalize ?? 'all' !! '')
            !! ($normalize // '').Str;
        my @keys = pivot-keys($!session.conn, $!relation-sql, $columns.Str,
                              (), :$keep-nulls);
        self.derived(crosstab-sql(
            $!relation-sql, $index.Str, $columns.Str, @keys,
            :normalize($how), :$fill-value, :$values, :$agg,
        ));
    }

    #| 聚合透视表（pandas.pivot_table）。
    #|
    #|   $df.pivot-table(:index<dept>, :columns<quarter>, :values<amount>);
    #|   $df.pivot-table(:index<dept>, :columns<quarter>, :values<amount>,
    #|                  :agg<count>, :fill-value(0), :margins);
    #|
    #| 默认聚合是 `mean`（pandas 的默认值），和 `pivot` 的 `sum` 不同。
    #| `margins` 加一行/一列合计（键名 'All'），走 GROUPING SETS。
    method pivot-table(
        Mu :$index!,
        Mu :$columns!,
        Mu :$values = Any,
        Str :$agg = 'mean',
        Bool :$margins = False,
        Mu :$fill-value = Any,
        Bool :$keep-nulls = False,
        --> Duckula::Frame
    ) {
        my @names = self.names;
        my @idx = flatten-args(($index,));
        my @cols = flatten-args(($columns,));
        need-cols(@idx, @names, 'pivot-table');
        need-cols(@cols, @names, 'pivot-table');

        my @vals = $values.defined
            ?? flatten-args(($values,))
            !! @names.grep({ $_ ∉ @idx.Set && $_ ∉ @cols.Set }).List;
        need-cols(@vals, @names, 'pivot-table');
        die Duckula::X::Frame.new(reason => 'pivot-table: nothing left to aggregate')
            unless @vals.elems;

        # pandas 的默认 aggfunc 叫 'mean'，DuckDB 的聚合函数叫 'avg'。
        my Str $a = check-agg($agg.trim.lc eq 'mean' ?? 'avg' !! $agg);
        my @keys = pivot-key-tuples($!session.conn, $!relation-sql, @cols,
                                    (), :$keep-nulls);
        self.derived(pivot-table-sql(
            $!relation-sql, @idx, @cols, @keys, @vals, $a,
            :$margins, :$fill-value,
        ));
    }

    #| 采样（pandas 的 `sample` / Polars 的 `sample`）。
    #|
    #|   $df.sample(:n(2));                    # 取 2 行（无放回）
    #|   $df.sample(:frac(0.5));               # 每行 50% 概率
    #|   $df.sample(:n(2), :seed(42));         # 可复现
    #|
    #| `n` 走 `RESERVOIR`、`frac` 走 `BERNOULLI`，两者只能给一个。种子走
    #| `REPEATABLE`，同一输入同一种子必得同一批行。
    method sample(Int :$n, Mu :$frac = Any, Int :$seed --> Duckula::Frame) {
        self.derived(sample-sql($!relation-sql, :$n, :$frac, :$seed));
    }

    # ------------------------------------------------------------ 统计（v0.25.0）

    #| 相关矩阵。首列是行标签（真实列，声明为 key），其余列名是原数值列。
    #| pearson / spearman；:$columns 不给时用全部列。
    method corr(
        Str:D :$method = 'pearson',
        Mu :$columns = Any,
        --> Duckula::Frame
    ) {
        self!stats-matrix(:fn<corr>, :$method, :$columns);
    }

    #| 协方差矩阵；:$ddof(0) 改为总体协方差。
    method cov(Int:D :$ddof = 1, Mu :$columns = Any --> Duckula::Frame) {
        self!stats-matrix(:fn(cov-fn(:$ddof)), :$columns);
    }

    method !stats-matrix(Str:D :$fn!, Str:D :$method = 'pearson',
                         :$columns! --> Duckula::Frame) {
        my @cols = norm-stat-cols($columns, self.names, $fn);
        require-numeric(@cols, self.dtypes, $fn);
        # 行标签列不能撞上原列名，否则矩阵里会有两个同名列。
        my Set $taken = self.names.Set;
        my Str $label = 'index';
        $label ~= '_' while $label ∈ $taken;
        my Str $sql = stats-matrix-sql($!relation-sql, @cols,
                                        :$fn, :$method, :$label);
        self.derived($sql).set-index($label);
    }

    #| 每列偏度 / 超额峰度，返回单行 Frame（列名保持原样）。
    method skew(Mu :$columns = Any --> Duckula::Frame) {
        my @cols = norm-stat-cols($columns, self.names, 'skew');
        require-numeric(@cols, self.dtypes, 'skew');
        self.derived(row-stats-sql($!relation-sql, @cols, 'skewness'));
    }
    method kurt(Mu :$columns = Any --> Duckula::Frame) {
        my @cols = norm-stat-cols($columns, self.names, 'kurt');
        require-numeric(@cols, self.dtypes, 'kurt');
        self.derived(row-stats-sql($!relation-sql, @cols, 'kurtosis'));
    }

    #| 按列值取前 / 后 n 行（pandas 的 nlargest / nsmallest）。
    #| $columns 可给一列或多列，不给时按全部列排序；keep 见 Stats 构件层。
    method nlargest(Int:D $n, Mu $columns = Nil,
                    Str:D :$keep = 'first' --> Duckula::Frame) {
        my @by = $columns.defined
            ?? norm-stat-cols($columns, self.names, 'nlargest')
            !! self.names;
        self.derived(top-n-sql($!relation-sql, @by, $n,
                               desc => True, :$keep, known => self.names));
    }
    method nsmallest(Int:D $n, Mu $columns = Nil,
                     Str:D :$keep = 'first' --> Duckula::Frame) {
        my @by = $columns.defined
            ?? norm-stat-cols($columns, self.names, 'nsmallest')
            !! self.names;
        self.derived(top-n-sql($!relation-sql, @by, $n,
                               desc => False, :$keep, known => self.names));
    }

    #| 每列一行的数据概览（DuckDB 的 `SUMMARIZE`）。
    #|
    #| 输出固定 12 列：`column_name` / `column_type` / `min` / `max` /
    #| `approx_unique` / `avg` / `std` / `q25` / `q50` / `q75` / `count` /
    #| `null_percentage`。非数值列的统计量是 NULL（DuckDB 的行为）。
    #|
    #| 和 pandas `describe` 的差别：这里是「每列一行」，pandas 是「每个统计量
    #| 一行」；这里还多出类型、近似唯一值数和空值率 —— 信息量更大。
    method describe(--> Duckula::Frame) {
        self.derived(describe-sql($!relation-sql));
    }

    # =================================================================
    # 特征工程与矩阵化（v2.4.0）
    # =================================================================

    #| 独热编码（pandas 的 `get_dummies`）。
    #|
    #|   $df.get-dummies('city');
    #|   $df.get-dummies('city', :prefix<C>);          # C_北京 / C_上海
    #|   $df.get-dummies(<city color>, :drop-first);   # 每列去掉第一档
    #|   $df.get-dummies(:dummy-na);                   # 给 NULL 补一列 city_nan
    #|
    #| 不给列名时对所有 VARCHAR 列编码，其余列原样带过。输出列序和 pandas
    #| 一致：未编码的列在前（保持原序），哑变量列按「选中列顺序 + 取值升序」
    #| 排在后面。
    #|
    #| 和 pandas 的两处差别：哑变量固定是 INTEGER 0/1（pandas 3.0 起是
    #| bool）；生成的列名撞上已有列时**报错**而不是静默覆盖 —— 覆盖会让
    #| 下游按名取列拿到错的那一列。
    multi method get-dummies(*@cols where { @cols.all ~~ Any },
                             Mu :$prefix = Any, Str :$sep = '_',
                             Bool :$drop-first = False, Bool :$dummy-na = False,
                             *%extra where { %extra ~~ Associative }
                             --> Duckula::Frame) {
        reject-named(%extra, 'get-dummies');
        my List $names = self.names;
        my List $picked = flatten-args(@cols);

        my List $sel;
        if $picked.elems {
            need-cols($picked, $names, 'get-dummies');
            $sel = $picked;
        } else {
            my Hash $types = self.dtypes;
            $sel = $names.grep({
                my Str $t = $types{$_}.Str;
                $t eq 'VARCHAR' || $t.starts-with('ENUM')
            }).List;
            die Duckula::X::Frame.new(
                reason => 'get-dummies: no VARCHAR columns to encode; '
                        ~ 'name the columns explicitly, e.g. .get-dummies(<a b>)'
            ) unless $sel.elems;
        }

        self.derived(get-dummies-sql(
            $!session.conn, $!relation-sql, $names, $sel, :$prefix,
            :$sep, :$drop-first, :$dummy-na,
        ));
    }

    #| 分箱（pandas 的 `cut`）：把一列数值切成若干区间，新增一列区间标签。
    #|
    #|   $df.cut('age', :bins(4));                 # 等宽 4 箱
    #|   $df.cut('age', :bins([0, 18, 35, 60, 100]));
    #|   $df.cut('age', :bins(2), :labels(<未成年 成年>));
    #|   $df.cut('age', :bins(4), :name<年龄段>);
    #|
    #| 默认箱名是 `(lo, hi]`（右端闭，最大值落在最后一箱）。`right=False`
    #| 改成左闭右开，并**额外**把最后一箱的右端也收成闭区间 —— 否则最大值
    #| 会凭空变成 NULL（pandas 在这里就是丢的）。
    #|
    #| 返回的是「原列 + 一列分箱」的 Frame（不是 Series）：这样能直接接
    #| `group-by` / `value-counts`；只要那一列就 `.column('age_bin')`。
    method cut(Str:D $col, Mu :$bins!, Mu :$labels = Any, Bool :$right = True,
               Bool :$include-lowest = False, Str :$name,
               *%extra where { %extra ~~ Associative }
               --> Duckula::Frame) {
        reject-named(%extra, 'cut');
        my List $names = self.names;
        need-cols(($col,), $names, 'cut');

        my Str $out = $name.defined ?? $name !! $col ~ '_bin';
        die Duckula::X::Frame.new(
            reason => "cut: output column '$out' already exists; pass :name to "
                    ~ 'pick another one'
        ) if $out ∈ $names.Set;

        my List $edges = self!bin-edges($col, $bins, 'cut');
        # 等宽分箱的边界是我们自己算的，最小值必须落在第一箱里 —— 不然
        # `:bins(4)` 这种最常见的调用会悄悄丢掉最小值。pandas 靠「把左边界
        # 再减 0.1%」达到同样效果，我们直接把第一箱改成左闭。
        my Bool $inc = $bins ~~ Int ?? True !! $include-lowest;
        my Str $cases = cut-cases($col, $edges, $labels,
                                  :$right, :include-lowest($inc));
        self.derived(
            'SELECT ' ~ $names.map({ quote-ident($_) }).join(', ')
            ~ ', ' ~ $cases ~ ' AS ' ~ quote-ident($out)
            ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_cut'
        );
    }

    #| 等频分箱（pandas 的 `qcut`）：按分位点切，每箱行数尽量相等。
    #|
    #|   $df.qcut('income', :q(4));            # 四分位
    #|   $df.qcut('income', :q(10), :labels(1..10).map(*.Str));
    #|
    #| 分位点重复（同一取值占了多档）时相邻重复边会合并，等价于 pandas 的
    #| `duplicates='drop'`。整列同一个值时无法分箱，直接报错。
    method qcut(Str:D $col, Int :$q = 4, Mu :$labels = Any, Str :$name,
                *%extra where { %extra ~~ Associative }
                --> Duckula::Frame) {
        reject-named(%extra, 'qcut');
        my List $names = self.names;
        need-cols(($col,), $names, 'qcut');

        my Str $out = $name.defined ?? $name !! $col ~ '_qbin';
        die Duckula::X::Frame.new(
            reason => "qcut: output column '$out' already exists; pass :name to "
                    ~ 'pick another one'
        ) if $out ∈ $names.Set;

        my List $edges = qcut-edges($!session.conn, $!relation-sql, $col, $q);
        # qcut 的边界就是实测分位点，第一箱必须把最小值收进来。
        my Str $cases = cut-cases($col, $edges, $labels, :include-lowest(True));
        self.derived(
            'SELECT ' ~ $names.map({ quote-ident($_) }).join(', ')
            ~ ', ' ~ $cases ~ ' AS ' ~ quote-ident($out)
            ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_qcut'
        );
    }

    #| `cut` / `qcut` 共用的边界解析。
    method !bin-edges(Str:D $col, $bins, Str:D $op --> List) {
        my List $names = self.names;

        if $bins ~~ Positional {
            my List $edges = $bins.List;
            die Duckula::X::Frame.new(
                reason => "$op: :bins needs at least two edges"
            ) if $edges.elems < 2;
            for 1 ..^ $edges.elems -> $i {
                die Duckula::X::Frame.new(
                    reason => "$op: :bins edges must increase strictly, but "
                            ~ "{$edges[$i - 1]} >= {$edges[$i]}"
                ) if $edges[$i] <= $edges[$i - 1];
            }
            return $edges;
        }

        die Duckula::X::Frame.new(
            reason => "$op: :bins must be an Int (equal-width bins) or a list "
                    ~ "of edges, got {$bins.^name}"
        ) unless $bins ~~ Int;

        my Hash $types = self.dtypes;
        die Duckula::X::Frame.new(
            reason => "$op: equal-width :bins needs a numeric column, but "
                    ~ "'$col' is {$types{$col}}"
        ) unless is-numeric-type($types{$col}.Str);

        my @mm = $!session.conn.query(
            'SELECT min(' ~ quote-ident($col) ~ '), max(' ~ quote-ident($col)
            ~ ') FROM (' ~ $!relation-sql ~ ') AS __duckula_bins'
        ).arrays[0].List;

        die Duckula::X::Frame.new(
            reason => "$op: column '$col' is empty or all NULL; no bins to cut"
        ) unless @mm[0].defined && @mm[1].defined;

        equal-width-edges(@mm[0], @mm[1], $bins.Int);
    }

    #| 线性插值（pandas 的 `df.interpolate(method='linear')`）。
    #|
    #|   $df.interpolate('price');                     # 所有数值列
    #|   $df.interpolate(<price qty>);
    #|   $df.interpolate('price', :order-by<ts>);      # 按 ts 的顺序插（ts 可数值或时间）
    #|
    #| 语义跟 pandas 的默认一致：只补**中间**的空洞，前导 / 尾随的 NULL 原地
    #| 保留；结果列统一转成 DOUBLE（pandas 也把整数列插成浮点）。
    #| 不给 `:order-by` 时按当前行序（有 `__duckula_seq` 用它，否则用扫描序）。
    multi method interpolate(*@cols where { @cols.all ~~ Any },
                             Str :$order-by,
                             *%extra where { %extra ~~ Associative }
                             --> Duckula::Frame) {
        reject-named(%extra, 'interpolate');
        my List $names = self.names;
        my Hash $types = self.dtypes;
        need-cols(($order-by,), $names, 'interpolate') if $order-by.defined;

        my List $picked = flatten-args(@cols);
        my List $target;
        if $picked.elems {
            need-cols($picked, $names, 'interpolate');
            $target = $picked;
        } else {
            $target = $names.grep({ is-numeric-type($types{$_}.Str) }).List;
            die Duckula::X::Frame.new(
                reason => 'interpolate: no numeric columns; name them explicitly'
            ) unless $target.elems;
        }

        # 注意：这里必须用 `.map` 而不是 `for $target -> $c`。
        # 本版 Rakudo（2026.11）里 `my List $x = …` 之后的 `for $x -> $one`
        # 只迭代一次、把整个 List 当成单个元素交出来（`.map` 正常）。
        # 踩过一次：类型检查拿整个 List 去查类型表，静默通过。
        $target.map(-> $c {
            die Duckula::X::Frame.new(
                reason => "interpolate: '$c' is {$types{$c}}, not numeric"
            ) unless is-numeric-type($types{$c}.Str);
        });

        my Str $pos = private-name($names, '__duckula_i');
        my Str $pos-sql;
        if $order-by.defined {
            my Str $ot = $types{$order-by}.Str;
            $pos-sql = $ot ~~ /^ [ 'DATE' | 'TIMESTAMP' ] /
                ?? 'CAST(epoch_ms(' ~ quote-ident($order-by) ~ ') AS DOUBLE)'
                !! quote-ident($order-by);
            die Duckula::X::Frame.new(
                reason => "interpolate: :order-by '$order-by' must be numeric "
                        ~ "or a date/timestamp, got $ot"
            ) unless is-numeric-type($ot) || $ot ~~ /^ [ 'DATE' | 'TIMESTAMP' ] /;
        } else {
            my Str $anchor = $names.Set{'__duckula_seq'}
                ?? 'ORDER BY ' ~ quote-ident('__duckula_seq') !! '';
            $pos-sql = 'row_number() OVER (' ~ $anchor ~ ')';
        }

        my Set $fill = $target.Set;
        my Str $quoted-pos = quote-ident($pos);
        my @items = $names.map({
            $fill{$_}
                ?? interp-expr($_, $quoted-pos) ~ ' AS ' ~ quote-ident($_)
                !! quote-ident($_)
        }).List;

        my Hash $meta = self.dtypes;
        $target.map({ $meta{$_} = 'DOUBLE' });

        self.derived(
            'SELECT ' ~ @items.join(', ')
            ~ ' FROM (SELECT *, ' ~ $pos-sql ~ ' AS ' ~ $quoted-pos
            ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_interp_src'
            ~ ') AS __duckula_interp',
            :dtype-meta($meta),
        );
    }

    #| 行列互换（pandas 的 `df.T` / `transpose`）。
    #|
    #| 列名变成第一列 `index`，原来的行变成列；所有值统一成 VARCHAR ——
    #| pandas 的 `transpose` 也是「一切都变 object」。
    #|
    #| 转置要把行数变成列数，**必须知道有多少行**，所以这里会物化数据。
    #| 默认最多 1000 行，超了直接报错（真要转大表请先 `head`/`filter`）。
    #| 惰性路径请先 `.collect`。
    method transpose(Int :$max-rows = 1000 --> Duckula::Frame) {
        my List $names = self.names;
        my Int $cap = $max-rows >= 1 ?? $max-rows !! 1;
        my List $rows = self.head($cap + 1).rows.List.map({ $_.List }).List;

        die Duckula::X::Frame.new(
            reason => "transpose: the frame has more than $cap rows; "
                    ~ 'transpose materialises the data, so pick a smaller '
                    ~ 'frame first (or raise :max-rows)'
        ) if $rows.elems > $cap;

        # 列标签优先用行索引列的真实值，没有索引就用 0..n-1。
        my List $labels;
        my Int $idx = $!row-index-col.defined
            ?? $names.first($!row-index-col, :k) !! Nil;
        if $idx.defined && $idx >= 0 {
            $labels = $rows.map({ my $v = $_[$idx]; $v.defined ?? $v.Str !! 'NULL' }).List;
        } else {
            $labels = (0 ..^ $rows.elems).map(*.Str).List;
        }

        # 标签必须唯一：重复的列名之后取不到。
        my %seen;
        my @uniq = $labels.map(-> $l {
            my Str $base = $l;
            my Str $cand = $base;
            my Int $k = 2;
            $cand = $base ~ '_' ~ $k++ while %seen{$cand};
            %seen{$cand} = True;
            $cand;
        }).List;

        my List $cols = ('index', |@uniq).List;
        # 行要摊平：('id', 1, 2, 3) —— 第二个元素如果是 List，values-sql 会
        # 把它当成「一个格子」交给 sql-literal，渲成 "[1, 2, 3]"。
        my List $out = $names.pairs.map(-> $p {
            my Int $ci = $p.key;
            ($p.value.Str,
             |$rows.map({ my $v = $_[$ci]; $v.defined ?? $v !! Nil })).List
        }).List;

        my Hash $meta = $cols.map({ $_ => 'VARCHAR' }).Hash;
        self.derived(values-sql($cols, $out, :types($meta)), :dtype-meta($meta));
    }

    #| 每列的唯一值个数（pandas 的 `df.nunique()`），返回 `列名 => 个数`。
    #|
    #|   $df.nunique;
    #|   $df.nunique(:!dropna);     # NULL 也算一个「值」
    #|
    #| 计数在数据库里做完，只回一行。返回 Hash 而不是 Series：这是一张
    #| 「每列一个数」的汇总，下一步通常是打印或断言，不是继续算。
    method nunique(Bool :$dropna = True --> Hash) {
        my List $names = self.names;
        my @items = $names.map({
            my Str $q = quote-ident($_);
            my Str $agg = 'count(DISTINCT ' ~ $q ~ ')';
            $agg = 'CAST(' ~ $agg ~ ' AS BIGINT) + CASE WHEN count(*) FILTER '
                 ~ '(WHERE ' ~ $q ~ ' IS NULL) > 0 THEN 1 ELSE 0 END'
                 unless $dropna;
            'CAST(' ~ $agg ~ ' AS VARCHAR) AS ' ~ $q
        }).List;

        my List $row = $!session.conn.query(
            'SELECT ' ~ @items.join(', ') ~ ' FROM (' ~ $!relation-sql
            ~ ') AS __duckula_nunique'
        ).arrays[0].List;

        my %out;
        for $names.kv -> $i, $n {
            %out{$n.Str} = $row[$i].Int;
        }
        %out;
    }

    #| 按名字加/覆盖列（pandas 的 `assign`）。
    #|
    #|   $df.assign('double' => col('x') * 2);
    #|   $df.assign('tag' => 'a', 'n' => 1);
    #|   $df.assign(%( a => col('b') + 1 ));
    #|
    #| 值是 Expr 就按表达式算，是普通值就当一个常量（走 sql-literal）。
    #| 覆盖已有列时保持原列序（同 `with-column`）。
    multi method assign(*@pairs where { @pairs.all ~~ Any },
                        *%named where { %named ~~ Associative }
                        --> Duckula::Frame) {
        # `assign(c => 7)` 在 Raku 里是**具名参数**，`assign(('c' => 7))` 才是
        # 位置 Pair；两种都收（对应 pandas `df.assign(**kwargs)`）。
        my @all = @pairs.List;
        for %named.kv -> $k, $v { @all.push: ($k => $v) }
        die Duckula::X::Frame.new(reason => 'assign: no columns given')
            unless @all.elems;

        my @exprs = @all.map(-> $p {
            my Str $name = $p.key.Str;
            my $v = $p.value;
            $v = $v(self) if $v ~~ Callable;   # pandas 风格的 lambda df: ...
            $v ~~ Duckula::Expr
                ?? $v.alias($name)
                !! Duckula::Expr.new(sql => sql-literal($v), columns => Set.new)
                               .alias($name);
        }).List;

        self.with-columns(@exprs);
    }

    #| 渲染成 Markdown 表格（pandas 的 `to_markdown`），默认取前 20 行。
    #|
    #|   say $df.to-markdown;
    #|   say $df.to-markdown(:limit(5));
    #|
    #| 数字列右对齐（分隔行写成 `---:`），其余左对齐；`|` 与换行会被转义，
    #| 免得把表格撑破。要完整表格先 `.head(n)` 再给够 `:limit`。
    method to-markdown(Int :$limit = 20 --> Str) {
        my Int $n = $limit >= 0 ?? $limit !! 0;
        my List $names = self.names;
        my List $rows = $n ?? self.head($n).rows.List.map({ $_.List }).List !! ().List;

        my sub cell($v --> Str) {
            return '' unless $v.defined;
            my Str $s = $v ~~ Bool ?? ($v ?? 'true' !! 'false') !! $v.Str;
            $s.trans(['|' => '\|', "\n" => ' ', "\r" => '']).Str;
        }

        my @numeric = $names.map(-> $c {
            my Int $i = $names.first($c, :k);
            my @vals = $rows.map({ $_[$i] }).grep(*.defined).List;
            @vals.elems && @vals.all ~~ Numeric;
        }).List;

        my Str $out = '| ' ~ $names.map({ cell($_) }).join(' | ') ~ " |\n";
        $out ~= '| ' ~ @numeric.map({ $_ ?? '---:' !! '---' }).join(' | ') ~ " |\n";
        $rows.map(-> $r {
            $out ~= '| ' ~ $r.map({ cell($_) }).join(' | ') ~ " |\n";
        });
        $out;
    }

    # =================================================================
    # 常用属性与函数式 API（v0.27.0）
    # =================================================================

    #| 列名 → DuckDB 类型名（来自 `DESCRIBE`，只问 schema 不搬数据）。
    method dtypes(--> Hash) {
        my $res = $!session.conn.query(
            'DESCRIBE SELECT * FROM (' ~ $!relation-sql ~ ') AS __duckula_dtypes'
        );
        my %out;
        for $res.arrays.List -> $row {
            %out{$row[0].Str} = $row[1].Str;
        }
        %out;
    }

    #| 列名 → Duckula::Dtype（v0.30.0）。`.dtypes` 仍是原始 DuckDB 类型串，
    #| 这里补上 nullable / categories 这些逻辑语义；没有被 cast 声明过的列
    #| 按物理类型反查一个 dtype。
    method schema(--> Hash) {
        my %out;
        for self.dtypes.kv -> $c, $t {
            my Str $name = $c.Str;
            %out{$name} = $!dtype-meta{$name}.defined
                ?? $!dtype-meta{$name}
                !! dtype-from-sql($t.Str);
        }
        %out;
    }

    #| 单列的 dtype，列名走白名单。
    method dtype-of(Str:D $name --> Duckula::Dtype) {
        need-cols(($name,), self.names, 'dtype-of');
        self.schema{$name};
    }

    #| 一页文字摘要，形状接近 pandas 的 `DataFrame.info()`。
    #| 返回 Str（不直接打印），`say $df.info` 即可。每列的非空计数在
    #| 同一条 SELECT 里算完，只有类型来自额外的 DESCRIBE。
    method info(--> Str) {
        my List $names = self.names;
        # count() 是 nullable BIGINT，rakupp 上 DB::DuckDB 的 bitmap 解码有
        # 既有缺陷（见 §8.29 的 list-dbs）；转成 VARCHAR 再 .Int 两端都稳。
        my @counts = $names.kv.map(-> $i, $n {
            'CAST(count(' ~ quote-ident($n) ~ ') AS VARCHAR) AS '
              ~ quote-ident("__nn_$i")
        });
        my Str $q = 'SELECT CAST(count(*) AS VARCHAR) AS '
                  ~ quote-ident('__duckula_n')
                  ~ (@counts.elems ?? ', ' ~ @counts.join(', ') !! '')
                  ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_info';
        my @row = $!session.conn.query($q).arrays.List[0].List;
        my Int $n = @row[0].Int;
        my Hash $types = self.dtypes;

        my @lines = "Duckula::Frame: $n rows × {$names.elems} columns",
                    '#   Column  Non-Null Count  Dtype';
        for $names.kv -> $i, $name {
            my Int $non-null = @row[$i + 1].Int;
            @lines.push: sprintf('%-3d %-8s %-5d non-null      %s',
                                 $i, $name, $non-null, $types{$name} // '?');
        }
        @lines.join("\n");
    }

    #| pandas 的 `DataFrame.size`：元素总数 = 行数 × 列数。
    method size(--> Int) { self.elems * self.names.elems }

    #| pandas 的 `DataFrame.empty`：没有行或没有列。
    #|
    #| 行有无只需要**存在性**，不需要那个数字 —— 所以这里不数整张表，而是把
    #| 关系截成 `LIMIT 1` 探一行：扫到第一行就停（Parquet 读一个 row group、
    #| CSV 读一个 chunk），而 `elems` 的 `count(*)` 在 CSV 上是要扫完的。
    #| 已经物化过的 Frame 直接看内存里的行。
    method empty(--> Bool) {
        return True if self.names.elems == 0;
        return @!rows.elems == 0 if $!materialized;

        my Str $q = 'SELECT 1 AS ' ~ quote-ident('__duckula_one')
                  ~ ' FROM (' ~ $!relation-sql ~ ') AS __duckula_probe LIMIT 1';
        $!session.conn.query($q).arrays.elems == 0;
    }

    #| where / mask 共用的逐列条件替换。条件为 Expr 时走列名白名单；
    #| 为字符串片段时走 Guard；为 Series 时要求来自同一个 Frame。
    method !fill-frame($cond, $other, @args, Bool:D :$mask --> Duckula::Frame) {
        my Str $c;
        my Set $cols;
        my Str $source = $!relation-sql;
        if $cond ~~ Duckula::Series {
            my $cf = $cond.frame;
            die Duckula::X::Frame.new(
                reason => 'condition Series must come from the same session'
            ) unless $cf.defined && $cf.session === $!session;
            die Duckula::X::Frame.new(
                reason => 'condition Series must have the same columns as this Frame'
            ) unless Set.new($cf.names) eqv self.names.Set;
            die Duckula::X::Frame.new(
                reason => "no condition column named '{$cond.name}'"
            ) unless $cond.name ∈ $cf.names.Set;
            # row_number() OVER () 的序号依赖扫描顺序。两边关系行数不同时，
            # 序号相同但对应的行完全不同 —— JOIN 之后静默错位。
            # with-column 这类「纯列添加」派生 Frame 行数相同、扫描序一致，
            # JOIN 后序号能对上；但 filter / group-by 改变了行数时，必须拒绝。
            die Duckula::X::Frame.new(
                reason => 'condition Series must have the same row count as '
                        ~ 'this Frame for row_number alignment; '
                        ~ 'got {$cf.elems} vs {self.elems}. '
                        ~ 'Express the condition as an Expr or SQL string instead.'
            ) unless $cf.elems == self.elems;

            # 布尔 Series 通常是 self 的派生 Frame（那一列已变成 true/false）。
            # 直接用它的 SQL 当源会把原列也换成布尔值，所以按扫描序 JOIN
            # 回 self：数据列取 self 的原值，条件列取派生后的布尔值。
            my Set $known = self.names.Set;
            my Str $ord = '__duckula_ord';
            my Str $cc  = '__duckula_cond';
            $ord ~= '_' while $ord ∈ $known;
            $cc  ~= '_' while $cc ∈ $known || $cc eq $ord;
            $source =
                'SELECT __duckula_self.*, __duckula_cond.'
              ~ quote-ident($cond.name) ~ ' AS ' ~ quote-ident($cc)
              ~ ' FROM (SELECT *, row_number() OVER () AS ' ~ quote-ident($ord)
              ~ ' FROM (' ~ $!relation-sql ~ ') AS __src_self) AS __duckula_self'
              ~ ' LEFT JOIN (SELECT row_number() OVER () AS ' ~ quote-ident($ord)
              ~ ', ' ~ quote-ident($cond.name) ~ ' FROM (' ~ $cf.relation-sql
              ~ ') AS __src_cond) AS __duckula_cond USING (' ~ quote-ident($ord) ~ ')';
            $c = col($cc).render;
            $cols = Set.new;
        } else {
            ($c, $cols) = normalize-condition($cond, @args);
        }
        self!check-columns($cols, $mask ?? 'mask' !! 'where');

        my Hash $types = self.dtypes;
        my @exprs = self.names.map(-> $n {
            fill-expression($n, $c, $other, :$mask, type => $types{$n})
                ~ ' AS ' ~ quote-ident($n)
        });
        self.derived('SELECT ' ~ @exprs.join(', ')
                     ~ ' FROM (' ~ $source ~ ') AS __duckula_fill');
    }

    #| 条件为真的位置保留原值，其余替换为 `$other`（默认 NULL）。
    method where(Mu $cond where { $cond ~~ Str | Duckula::Expr | Duckula::Series },
                 Mu $other = Any,
                 *@args where { @args.all ~~ Any },
                 *%extra where { %extra ~~ Associative }
                 --> Duckula::Frame) {
        reject-named(%extra, 'where');
        self!fill-frame($cond, $other, @args, :!mask);
    }

    #| 条件为真的位置替换为 `$other`，其余保留原值。
    method mask(Mu $cond where { $cond ~~ Str | Duckula::Expr | Duckula::Series },
                Mu $other = Any,
                *@args where { @args.all ~~ Any },
                *%extra where { %extra ~~ Associative }
                --> Duckula::Frame) {
        reject-named(%extra, 'mask');
        self!fill-frame($cond, $other, @args, :mask);
    }

    #| pandas 的 `query`：就是 SQL 片段过滤，`and/or/not` 都能用；
    #| 值走 `?` 绑定（`$df.query('amount > ?', 100)`）。
    method query(Str:D $expr,
                 *@args where { @args.all ~~ Any },
                 *%extra where { %extra ~~ Associative }
                 --> Duckula::Frame) {
        reject-named(%extra, 'query');
        self.filter($expr, |@args);
    }

    #| 把 Raku 闭包作用在指定列上，返回整张 Frame（该列被替换）。
    #| 闭包作用于每个非 NULL 元素；NULL 原样保留。
    method map(Callable:D $fn, Str:D :$column! --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => "no column named '$column'")
            unless $column ∈ self.names.Set;
        my @vals = self.column($column).to-list(:typed)
                       .map(-> $v { $v.defined ?? $fn($v) !! $v }).List;
        self.derived(replace-column-sql(
            $!relation-sql, $column, @vals, self.names));
    }

    #| 函数式 apply。`:axis(0)` 逐列把闭包作用到每个元素（等价于对每列
    #| 调 `.map`）；`:axis(1)` 逐行把闭包作用到一行 Array，结果写成新列
    #| `__duckula_apply`（同名时自动加下划线）。
    #|
    #| 与 pandas 的区别：pandas 的 axis=0 是把**整列 Series** 交给闭包；
    #| 这里按元素调用，更好预测，也避免把计算搬出 DuckDB 之后还要重建
    #| Series。需要整列语义时直接写 `$df.column('x')` 再交给闭包。
    method apply(Callable:D $fn, Int:D :$axis = 0 --> Duckula::Frame) {
        die Duckula::X::Frame.new(reason => 'apply axis must be 0 or 1')
            unless $axis == 0 || $axis == 1;

        if $axis == 0 {
            my $f = self;
            $f = $f.map($fn, :column($_)) for self.names;
            return $f;
        }

        my @vals = self.rows.map(-> $row { $fn($row) }).List;
        my Str $col = '__duckula_apply';
        $col ~= '_' while $col ∈ self.names.Set;
        self.derived(add-column-sql(
            $!relation-sql, $col, @vals, self.names));
    }

    #| pandas 的 `DataFrame.applymap`：逐元素映射，等价于 apply(:axis(0))。
    method applymap(Callable:D $fn --> Duckula::Frame) { self.apply($fn, :axis(0)) }

    #| 时间重采样。`$df.resample('15min', :on<ts>).agg(col('v').sum.alias('s'))`。
    #| 先按规则把时间列换成桶起点，再走 group-by，所以聚合语义、列名
    #| 白名单和自动命名都与 group-by 一致；结果按时间升序。
    method resample(Str:D $rule, Str:D :$on! --> Duckula::Resample) {
        die Duckula::X::Frame.new(reason => "no column named '$on'")
            unless $on ∈ self.names.Set;
        Duckula::Resample.new(
            frame  => self,
            column => $on,
            bucket => resample-bucket-sql($rule, $on),
        );
    }

    #| pandas 风格的取列，但用的是 Raku 的 `{}` 而不是 `[]`：
    #|
    #|   $df{'amount'}          -> Series
    #|   $df<amount>            -> 同上
    #|   $df{'city', 'amount'}  -> 两个 Series 的 List（Raku 多值下标语义）
    #|   $df[0]                 -> 第 0 列的 Series（按位置）
    #|
    #| **为什么不是 `$df["amount"]`**：Raku 的 `[ ]` 把下标当位置索引，
    #| 传字符串会先被强转成 Int 而失败（实测 `Cannot convert string to number`）。
    #| 这不是 Duckula 的选择，是语言的 postcircumfix 语义。
    multi method AT-KEY(Str:D $name --> Duckula::Series) {
        self.column($name);
    }

    multi method AT-POS(Int:D $i --> Duckula::Series) {
        my List $names = self.names;
        die Duckula::X::Frame.new(
            reason => "column index $i out of range 0..{$names.elems - 1}"
        ) unless 0 <= $i < $names.elems;
        self.column($names[$i]);
    }

    #| 表格预览（REPL 里 `say $df` 走这里）。
    #|
    #| **不搬整张表**：`LIMIT` 下推到 SQL，86 万行的表也只解码前几行。
    #| 规则照 pandas 的 `_repr_`：
    #|   - 行数 ≤ 60（pandas 的 `display.max_rows`）→ 全显示；
    #|   - 超过 → 前 5 行 + `… N more rows`，末尾永远给 `[N rows x M columns]`。
    #| 想多看点：`$df.gist(20)`（显式行数，不做小表豁免）。
    #|
    #| 总数 `N` 只在真被截断时才多跑一次 `count(*)`；小表直接用取到的行数。
    method gist(Int $rows? --> Str) {
        my Int $head   = $rows // 5;
        my Int $exempt = $rows.defined ?? $head !! 60;
        die Duckula::X::Frame.new(
            reason => "gist() needs a non-negative row count, got $head"
        ) if $head < 0;

        my Int $limit = ($head max $exempt) + 1;   # 多取一行只为判断「还有没有」
        my List $cols;
        my List $data;
        my Int $total = 0;
        my Bool $truncated = False;

        if $!materialized {
            $cols = @!names.List;
            $truncated = @!rows.elems > $exempt;
            $data = $truncated ?? @!rows.head($head).List !! @!rows.List;
            $total = @!rows.elems;
        } else {
            my $res = $!session.conn.query(
                'SELECT * FROM (' ~ $!relation-sql ~ ') AS __duckula_gist'
                ~ ' LIMIT ' ~ $limit
            );
            $cols = $res.names.List;

            my @views = ();
            @views = $res.column-views.List if $res.can('column-views');
            my List $got = (@views.elems && @views.elems == $cols.elems)
                ?? self!rows-from-views(@views)
                !! $res.arrays.List;

            $truncated = $got.elems > $exempt;
            $data = $truncated ?? $got.head($head).List !! $got;
            $total = $truncated ?? self.elems !! $got.elems;
        }

        return '(empty frame)' unless $cols.elems;

        my @cells = $data.map(-> @r { @r.map({ $_.defined ?? $_.Str !! 'NULL' }) });
        my @width = $cols.map({ $_.chars });
        for @cells -> @r {
            for ^$cols.elems -> $i {
                my $w = (@r[$i] // '').chars;
                @width[$i] = $w if $w > @width[$i];
            }
        }

        my Str $out = '';
        $out ~= ($cols Z @width).map({ .[0].fmt("%-{.[1]}s") }).join(' | ') ~ "\n";
        $out ~= (@width.map({ '-' x $_ })).join('-+-') ~ "\n";
        for @cells -> @r {
            $out ~= (@r Z @width).map({ (.[0] // '').fmt("%-{.[1]}s") }).join(' | ') ~ "\n";
        }
        $out ~= '… ' ~ ($total - $head) ~ " more rows\n" if $truncated;
        $out ~= '[' ~ $total ~ ' rows x ' ~ $cols.elems ~ " columns]\n";
        $out;
    }
}
