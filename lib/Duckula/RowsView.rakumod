use v6.d;
use DB::DuckDB;

#| RowsView 的 pull iterator —— 逐行调 row-at()，一次只解一行。
class Duckula::RowsView::Iterator does Iterator {
    has $!rows-view;
    has Int $!i;
    has Int $!n;

    submethod BUILD(:$rows-view, Int :$n) {
        $!rows-view = $rows-view;
        $!i = 0;
        $!n = $n;
    }

    method pull-one() {
        return IterationEnd if $!i >= $!n;
        $!rows-view.row-at($!i++)
    }
}

#| 惰性行视图：持有 Result + ColumnViews，但**不预先解码**任何列。
#|
#| 设计意图：`$df.rows` 未物化时返回这个对象 —— 它实现了 List 协议
#| （elems / AT-POS / iterator / Array / raku / gist），但取值发生在
#| **访问时**而非构造时。
#|
#| 这样：
#|   - $df.rows[0]       # 只解一行  ← 极快
#|   - $df.rows.head(5)  # 只解 5 行 ← 快
#|   - $df.rows.elems    # 零成本（ColumnView.elems 是元数据）
#|   - $df.rows.Array    # 强制全量解码 ← 和以前一样
#|
#| 关键约束：ColumnView 的指针属于 Result，所以 RowsView 必须持有
#| Result 引用防止 GC 掉后悬垂。DB::DuckDB 要求 column-views 只能是
#| Result 的「第一个 reader」，调过一次 Result 就被消耗 —— 所以
#| Frame 只在 rows 第一次被调用时拿 column-views，之后一直复用缓存的 views。
#|
#| 类型还原：DB::DuckDB 1.3.1 的 ColumnView.at() / to-list() 对 HUGEINT
#| 和 DECIMAL 仍返回字符串（补码扩展只修了内部表示）。RowsView 在构造时
#| 扫一遍 view.type 记住哪些列需要 Rat、哪些需要 Int，!row() 里逐元素
#| 按类型转换 —— 和 Frame.!decode-column 逻辑一致。
class Duckula::RowsView does Positional does Iterable {
    has $!result;
    has @!views;
    has Int $!n;
    #| 每列的解码目标：0=原样，1=Int，2=Rat
    has @!col-decode;

    submethod BUILD(:$!result, :@!views, Int :$!n) {
        # 预先扫描每列的 type，决定解码目标：0=原样，1=Int，2=Rat
        @!col-decode = @!views.map(-> $v {
            my Str $t = ($v.type // '').Str.uc;

            if $t.starts-with('DECIMAL') || $t.starts-with('NUMERIC') {
                2   # Rat
            } elsif $t.starts-with('UHUGEINT') || $t.starts-with('UBIGINT')
                   || $t.starts-with('UINTEGER') || $t.starts-with('USMALLINT')
                   || $t.starts-with('UTINYINT')
                   || $t eq 'HUGEINT' || $t eq 'BIGINT' || $t eq 'INTEGER'
                   || $t eq 'INT4' || $t eq 'SMALLINT' || $t eq 'TINYINT' {
                1   # Int（整数族）
            } else {
                0   # 原样（VARCHAR / TIMESTAMP / BOOLEAN / DOUBLE / ...）
            }
        });
    }

    #| 行数 —— 直接从 ColumnView 的元数据拿，不碰数据。
    method elems(--> Int) { $!n }

    #| 按位置取一行（Array）。
    multi method AT-POS(Int:D $i) { self!row($i) }
    multi method AT-POS(WhateverCode:D $w) {
        my Int $i = $w($!n);
        die "RowsView.index($i) out of range (0..$!n)"
            if $i < 0 || $i >= $!n;
        self!row($i);
    }

    #| Range 切片 —— 逐行 pull iterator，不预解码。
    multi method AT-POS(Range:D $r) {
        my Int $from = $r.minmax[0].Int;
        my Int $to   = $r.minmax[1].Int;
        # WhateverCode 处理负索引
        $from = $from < 0 ?? $!n + $from !! $from;
        $to   = $to   < 0 ?? $!n + $to   !! $to;
        $from = max($from, 0);
        $to   = min($to,   $!n - 1);
        return () if $from > $to;
        gather for $from..$to -> $i { take self!row($i) }
    }

    #| 全量解码成 Array of Array。只有 Array / List / .to-list / raku / gist 才触发。
    method Array(--> Array) {
        my @out;
        for ^$!n -> $i {
            @out.push: self!row($i);
        }
        @out;
    }

    method List(--> List) { self.Array.List }
    method to-list(--> List) { self.Array.List }
    method list(--> List) { self.Array.List }

    #| 逐行 pull iterator —— 一次只解一行。
    method iterator() returns Iterator {
        Duckula::RowsView::Iterator.new(rows-view => self, n => $!n)
    }

    #| raku / gist —— 表现得像 List，触发一次全量解码。
    method raku(--> Str) { self.List.raku }
    method gist(--> Str) { self.List.gist }

    method Bool(--> Bool) { $!n > 0 }

    #| 组装一行：逐列 view.at($i) + 按列类型转换。
    #| Iterator 类通过公开方法调它（!row 是私有，跨类不可见）。
    method row-at(Int $i --> Array) { self!row($i) }

    method !row(Int $i --> Array) {
        return [] unless @!views.elems;
        my @r;
        for @!views.kv -> Int $ci, $v {
            my $raw = $v.at($i);
            @r.push: self!decode-val($raw, @!col-decode[$ci]);
        }
        @r.Array;
    }

    #| 单元素解码：0=原样，1=Int，2=Rat
    method !decode-val($raw, $kind) {
        return $raw unless $raw.defined;
        return $raw unless $kind.defined && $kind ~~ Int;
        return $raw if $kind == 0;
        return $raw if $raw !~~ Str;  # 已经是 Raku 原生类型（BIGINT at() 返回 Int）

        if $kind == 2 {
            # Rat：DECIMAL 字符串
            $raw ~~ /^ '-'? \d+ ['.' \d+]? $/ ?? $raw.Rat !! $raw
        } else {
            # Int：HUGEINT 等整数类字符串
            $raw ~~ /^ '-'? \d+ $/ ?? $raw.Int !! $raw
        }
    }
}
