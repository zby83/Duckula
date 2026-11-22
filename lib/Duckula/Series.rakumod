use v6.d;
use Duckula::SQL;
use Duckula::Clean;
use Duckula::Expr;
use Duckula::X::Series;

#| 一列数据：DB::DuckDB::ColumnView 的薄包装 + Frame 算子的代理。
#|
#| 两层职责（v0.19.0 起）：
#|   1. **读值/聚合**直接代理 ColumnView —— 零计算开销，走向量内存；
#|   2. **变换/运算**代理回来源 Frame 的算子或 Expr，再取回同名列。
#|
#| 第 2 层是刻意的：Duckula 不写计算引擎（ARCHITECTURE 设计边界）。在 Series
#| 里遍历 ColumnView 逐元素算，会重新实现 NULL 传播、类型提升、DECIMAL 精度，
#| 还绕开 SQL-first。代理回 Frame 后，API 像 pandas，执行仍在 DuckDB。
#|
#| **生命周期（最容易出悬垂指针的地方）**
#| ColumnView 的指针属于 `duckdb_result`，不是属于 view。所以 Series 必须
#| 同时持有 result 的引用，否则 view 还活着、result 已被 GC，读到的就是野内存。
#| `$!result` 这个属性唯一的作用就是"钉住" result。
#|
#| **$!frame 的作用**
#| 变换时要重跑 SQL。Frame 的 `.column` 本来就会重跑一次 relation-sql 拿新
#| result（见 Frame 的注释），所以 Series 的每个变换都走
#| `$frame.<算子>.column($!name)`，拿回的仍是 raw ColumnView，聚合照常可用。
class Duckula::Series does Iterable {
    has Str $.name = '';
    has $!view;
    has $!result;
    has $!frame;

    submethod BUILD(Str :$!name = '', :$!view!, :$!result, :$!frame) { }

    #| 变换类操作要求 Series 有来源 Frame。手工构造的裸 Series（没有 frame）
    #| 只能读值，不能变换 —— 报清楚，别让它静默返回旧值。
    method !source-frame() {
        my $f = $!frame;
        die Duckula::X::Series.new(
            reason => "this Series has no source Frame; only value access "
                    ~ "(at / to-list / sum / ...) is available"
        ) unless $f.defined;
        $f;
    }

    #| 把一个 Expr 作用在本列上，结果写回同名列，再取回 Series。
    #|
    #| 用 `with-column(...alias($!name))` 而不是自己拼 SELECT：Frame 已经处理了
    #| 覆盖同名列要 EXCLUDE、窗口函数会改变行序要按扫描序排回去（§8.9）这两件
    #| 最容易出错的事。这里沾现成的光。
    method !apply-expr(Duckula::Expr:D $e --> Duckula::Series) {
        my $f = self!source-frame;
        $f.with-column($e.alias($!name)).column($!name);
    }

    #| 造一个「函数调用」Expr：fn("col", 参数...)。
    #| 参数走 sql-literal，不走绑定 —— Expr 渲染的是一段可以嵌进任何 SQL 的
    #| 片段，没有位置可绑。字面量生成器已经处理了引号与 NaN/Inf。
    method !func-expr(Str:D $fn, *@args --> Duckula::Expr) {
        my Str $head = $fn ~ '(' ~ col($!name).render;
        $head ~= ', ' ~ @args.map({ sql-literal($_) }).join(', ') if @args.elems;
        Duckula::Expr.new(sql => $head ~ ')', columns => Set.new($!name));
    }

    # ============================================================
    # 读值与聚合（原始职责，直接代理 ColumnView）
    # ============================================================

    #| 元素个数（含 NULL）。
    method elems(--> Int) { $!view.elems }

    #| 非 NULL 的个数。
    method count(--> Int) { $!view.count }

    #| 整列取成 List。`:typed` 会把日期类还原成 Date / DateTime。
    #| 注意这是分配路径，批量计算请用聚合方法。
    method to-list(Bool :$typed = False --> List) { $!view.to-list(:$typed) }

    #| SUM，跳过 NULL。整数列返回 Int，浮点列返回 Num。
    method sum(--> Mu) { $!view.sum }

    method min(--> Mu) { $!view.min }

    method max(--> Mu) { $!view.max }

    #| sum / count，全 NULL 时返回 Any。
    method mean(--> Mu) { $!view.mean }

    #| 第 $i 个值（0 基），越界返回 Any，NULL 也是 Any。
    method at(Int $i --> Mu) { $!view.at($i) }

    # ============================================================
    # Raku 基本协议（v0.19.0）
    # ============================================================

    #| 逐值迭代协议。Raku 的 scalar 变量天然 itemize：`for $s -> $v` 只会把
    #| 整个 Series 当一个元素交出去（`for $list` 对普通 List 也一样）。
    #| 正确拼法是 `for $s.list -> $v` 或 `for |$s -> $v`；这里提供 iterator
    #| 与下面的小写 `.list` 让这两种写法都拿到逐值语义。
    #|
    #| 走 to-list 是分配路径 —— 迭代本身就是逐值访问，没有零拷贝的迭代形式。
    method iterator(--> Iterator) { self.to-list.iterator }

    #| 小写 `.list` 才是 `for $s.list` 调用的入口；大写 `.List` 是显式转换。
    method list(--> List) { self.to-list }

    #| `$s[0]` / `$s[-1]`（负数从末尾算）。
    #| 原来的 `.at` 保留，因为它是 0 基严格索引，越界/负数都交 ColumnView 判。
    multi method AT-POS(Int:D $i --> Mu) {
        my Int $n = $!view.elems;
        self.at($i < 0 ?? $n + $i !! $i);
    }

    #| Raku 编译期就禁掉字面 `$s[-1]`（要求写 `$s[*-1]`），所以「从末尾数」
    #| 的正规拼法是 WhateverCode。它拿到的是「最后一个下标」，交给它算即可。
    multi method AT-POS(WhateverCode:D $i --> Mu) {
        self.at($i($!view.elems - 1).Int);
    }

    #| 与 List / Array 互转。注意 `.Array` 是新数组，改动它不影响 Series。
    method List(--> List) { self.to-list }
    method Array(--> Array) { self.to-list.Array }

    #| `if $s` 的真假 = 是否非空。Raku 没有 pandas 那种「Series 真值歧义」，
    #| 但让 Series 能自然出现在条件里还是方便的。
    method Bool(--> Bool) { $!view.elems > 0 }

    # ============================================================
    # 切片
    # ============================================================

    #| 取前 $n 个值。
    #|
    #| 走来源 Frame 的 SQL LIMIT，而不是 ColumnView.slice —— 因为 slice 返回的是
    #| 重新解码出来的 view（`.raw` 为 False），`!agg` 对它直接返回 Any，聚合就废了。
    #| 重新走 SQL 多一次查询，但拿到的仍是 raw 列，`.sum` / `.mean` 照常可用。
    method head(Int $n = 5 --> Duckula::Series) {
        die Duckula::X::Series.new(reason => "head() needs a non-negative count, got $n")
            if $n < 0;

        return $!frame.head($n).column($!name) if $!frame.defined;

        Duckula::Series.new(
            name   => $!name,
            view   => $!view.slice(0, $n),
            result => $!result,        # 继续钉住同一个 result
        );
    }

    #| 取末尾 $n 个值（Polars 的 `tail`）。复用 Frame.tail 的单扫描实现。
    method tail(Int $n = 5 --> Duckula::Series) {
        die Duckula::X::Series.new(reason => "tail() needs a non-negative count, got $n")
            if $n < 0;
        self!source-frame.tail($n).column($!name);
    }

    #| 反转行序。SQL 没有天然行序，这里和 Frame.tail / Expr.cum-sum 一样用
    #| `row_number() OVER ()` 钉扫描序，再按它倒排。辅助列名走 private-name，
    #| 撞上真实列名会自动加下划线。
    method reverse(--> Duckula::Series) {
        my $f = self!source-frame;
        my Str $rn = private-name($f.names, '__duckula_rn');
        my Str $sql =
              'SELECT * EXCLUDE (' ~ quote-ident($rn) ~ ') FROM ('
            ~ 'SELECT *, row_number() OVER () AS ' ~ quote-ident($rn)
            ~ " FROM ({$f.relation-sql}) AS __duckula_rev_src"
            ~ ') AS __duckula_rev ORDER BY ' ~ quote-ident($rn) ~ ' DESC';
        $f.derived($sql).column($!name);
    }

    # ============================================================
    # 单列变换（v0.19.0）：全部代理回 Frame
    # ============================================================

    #| 去重，语义同 `Frame.unique` 的单列版。`:keep` 取 first / last / none / any。
    method unique(Str :$keep = 'first' --> Duckula::Series) {
        self!source-frame.unique($!name, :$keep).column($!name);
    }

    #| 频次表。**返回 Frame 而不是 Series**：有两列（原列 + count），
    #| 而 Series 的定义就是单列。这也正是 Polars `Series.value_counts()`
    #| 返回 DataFrame 的形态；pandas 返回带 index 的 Series，Duckula 没有
    #| index 概念，硬塞进单列 Series 只会把值丢掉。
    method value-counts(
        Bool :$sort = True,
        Bool :$normalize = False,
        Bool :$keep-nulls = False,
    ) {
        self!source-frame.value-counts(
            $!name, :$sort, :$normalize, :$keep-nulls,
        );
    }

    #| 排序。默认升序，`:desc` 反序。NULL 的位置交给 DuckDB。
    method sort(Bool :$desc = False --> Duckula::Series) {
        self!source-frame.sort-values($!name, :$desc).column($!name);
    }

    #| 丢掉 NULL 行。
    method drop-nulls(--> Duckula::Series) {
        self!source-frame.drop-nulls($!name).column($!name);
    }

    #| 填空值，语义同 `Frame.fill-nulls`：
    #|   $s.fill-nulls(:value(0));
    #|   $s.fill-nulls(:strategy<ffill>);
    method fill-nulls(:$value, Str :$strategy --> Duckula::Series) {
        self!source-frame.fill-nulls($!name, :$value, :$strategy).column($!name);
    }

    #| 改类型（pandas 的 `astype` / Polars 的 `cast`）。
    method cast(Str:D $type --> Duckula::Series) {
        self!source-frame.cast($!name => $type).column($!name);
    }

    #| `astype` 是 pandas 的拼法，`cast` 是 Polars 的；两个都留。
    method astype(Str:D $type --> Duckula::Series) { self.cast($type) }

    #| 四舍五入到 $digits 位（DuckDB 的 round）。
    method round(Int $digits = 0 --> Duckula::Series) {
        self!apply-expr(self!func-expr('round', $digits));
    }

    #| 绝对值。
    method abs(--> Duckula::Series) { self!apply-expr(self!func-expr('abs')) }

    #| 截到 [$lo, $hi] 区间（DuckDB 的 greatest / least 嵌套）。
    #|
    #| 必须显式保护 NULL：DuckDB 的 greatest/least 会**忽略** NULL 参数，
    #| `least(NULL, 5)` 给 5，`greatest(5, 0)` 给 5 —— 一个空值被静默变成
    #| 上界，pandas 的 `clip` 却是 NULL 原样保留。CASE 挡一下才对齐。
    method clip($lo, $hi --> Duckula::Series) {
        my Str $q = col($!name).render;
        my Str $sql = 'CASE WHEN ' ~ $q ~ ' IS NULL THEN NULL ELSE greatest(least('
                    ~ $q ~ ', ' ~ sql-literal($hi) ~ '), ' ~ sql-literal($lo)
                    ~ ') END';
        self!apply-expr(Duckula::Expr.new(sql => $sql, columns => Set.new($!name)));
    }

    # ---- 窗口算子：Expr 已有，这里只做一行代理 ----

    #| 排名。`:method` 取 min / rank / max / dense / ordinal / row。
    method rank(Bool :$desc = False, Str :$method = 'min' --> Duckula::Series) {
        self!apply-expr(col($!name).rank(:$desc, :$method));
    }

    #| 前后挪一行：正数为前一行，负数为后一行。
    method shift(Int $n = 1 --> Duckula::Series) {
        self!apply-expr(col($!name).shift($n));
    }

    #| 与前一行的差。
    method diff(Int $n = 1 --> Duckula::Series) {
        self!apply-expr(col($!name).diff($n));
    }

    method cum-sum(--> Duckula::Series) { self!apply-expr(col($!name).cum-sum) }
    method cum-max(--> Duckula::Series) { self!apply-expr(col($!name).cum-max) }
    method cum-min(--> Duckula::Series) { self!apply-expr(col($!name).cum-min) }
    method cum-count(--> Duckula::Series) { self!apply-expr(col($!name).cum-count) }

    method rolling-sum(Int $w --> Duckula::Series) {
        self!apply-expr(col($!name).rolling-sum($w));
    }
    method rolling-mean(Int $w --> Duckula::Series) {
        self!apply-expr(col($!name).rolling-mean($w));
    }

    # ============================================================
    # 展示
    # ============================================================

    method gist(--> Str) {
        my Int $n = $!view.elems;
        my Int $show = $n < 5 ?? $n !! 5;
        my @vals = $!view.slice(0, $show).to-list;
        my Str $body = @vals.map({ defined($_) ?? $_.Str !! 'NULL' }).join(', ');
        $body ~= ', ...' if $n > $show;

        my Str $head = $!name eq '' ?? 'Series' !! $!name;
        "$head ($n elems)\n[$body]";
    }

    method raku(--> Str) {
        "Duckula::Series.new(name => {$!name.raku}, elems => {$!view.elems})";
    }
}
