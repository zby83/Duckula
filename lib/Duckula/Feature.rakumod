use v6.d;
use Duckula::SQL;
use Duckula::Clean;
use Duckula::X::Frame;

#| 特征工程与「把人摆弄得像矩阵」的 SQL 构件（v2.4.0）。
#|
#| 与 `Duckula::Reshape` / `Duckula::GroupOps` 同样是纯字符串层：不引用
#| Frame 类型（前向引用会让 resolver 崩），只把参数译成 SQL。eager 与 lazy
#| 两条路径共用同一份语义。
#|
#| 与它们不同的是：这里的几个算子**必须先看一眼数据**才能生成 SQL ——
#| `get-dummies` 要知道每列有哪些取值（列名来自数据），`cut` 的等宽分箱要
#| 知道 min/max，`qcut` 要算分位点。所以下面有几个 `$conn` 参数：调用方把
#| 连接交进来，构件自己发只读查询。这和 `pivot-key-tuples` 是同一套做法。
#|
#| 三条贯穿全模块的约定：
#|   1. 列名一律过 `quote-ident`，数据值一律过 `sql-literal` —— 延续 §9 的
#|      防注入模型；
#|   2. 分箱/哑变量产生的「列名来自数据」的列，重名时**报错而不是悄悄改
#|      名**：静默改名会让下游 `group-by('x_1')` 拿不到列；
#|   3. 输出一律是显式投影（`SELECT a, b, expr AS c`），不用 `* EXCLUDE`：
#|      EXCLUDE 会把新列甩到末尾，列序被悄悄改掉。
unit module Duckula::Feature;

#| 线性插值要的两个窗口帧子句。
#| 默认帧是 `RANGE`，同值行会被当成 peer group 一起取；插值要的是「严格按
#| 行推进」，必须显式 `ROWS`。
constant $INTERP-FWD = 'ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW';
constant $INTERP-BWD = 'ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING';

#| 列的类型名里算「可插值」的那几个。
#| HUGEINT 也算：`sum(bigint)` 出来的就是它。
my constant %NUMERIC-TYPE = set <
    TINYINT SMALLINT INTEGER INT BIGINT HUGEINT UTINYINT USMALLINT UINTEGER
    UBIGINT UHUGEINT FLOAT REAL DOUBLE DECIMAL NUMERIC
>;

#| 这一列能不能插值。`DECIMAL(18,3)` 这种带参数的按前缀认。
our sub is-numeric-type(Str:D $type --> Bool) is export {
    my Str $t = $type.trim.uc;
    my Str $base = $t.split('(')[0].trim;
    so %NUMERIC-TYPE{$base};
}

#| 一个值在 SQL 里该怎么「说」它是哪一列的取值。
#| 数字用它本身，字符串用单引号字面量 —— 都走 sql-literal，这里只做分流。
our sub edge-literal(Mu $v --> Str) is export { sql-literal($v) }

#| 分箱边界怎么显示在标签里。
#| pandas 用 `(0.994, 3.0]`；我们让 Raku 的 `.Str` 说话：整数不带小数点
#| （`3` 而不是 `3.0`），小数保留最短往返表示（`3.25`、`0.994`）。
our sub fmt-edge(Mu $v --> Str) is export {
    given $v {
        when Int { $v.Str }
        when Num { $v == $v.Int ?? $v.Int.Str !! $v.Str }
        default  { $v.Str }
    }
}

#| 一列的取值清单（去 NULL，按值排序）。
#|
#| 排序是**语义的一部分**：pandas 的 `get_dummies` 按取值排序出列，我们跟
#| 它保持一致，否则同一份数据两次跑出来的列序不同，diff 起来很难看。
our sub distinct-values(Mu $conn, Str:D $src, Str:D $col --> List) is export {
    $conn.query(
        'SELECT DISTINCT ' ~ quote-ident($col) ~ ' AS v FROM (' ~ $src
        ~ ') AS __duckula_dv WHERE ' ~ quote-ident($col) ~ ' IS NOT NULL ORDER BY 1'
    ).arrays.map({ $_[0] }).List;
}

#| 这一列有没有 NULL。
our sub has-nulls(Mu $conn, Str:D $src, Str:D $col --> Bool) is export {
    my $n = $conn.query(
        'SELECT count(*) FROM (' ~ $src ~ ') AS __duckula_hn WHERE '
        ~ quote-ident($col) ~ ' IS NULL'
    ).arrays[0][0];
    $n.Int > 0;
}

#| 哑变量列的列名：`prefix + sep + 取值`。
our sub dummy-label(Str:D $prefix, Str:D $sep, Mu $value --> Str) is export {
    $prefix ~ $sep ~ $value.Str;
}

#| 一列可能有的前缀：`%prefix<col>` 优先，其次全局 `$prefix`，最后用列名。
our sub dummy-prefix(Mu $prefix, Str:D $col --> Str) is export {
    given $prefix {
        when Associative { ($prefix{$col} // $col).Str }
        when Str         { $prefix }
        default          { $col }
    }
}

#| `get-dummies` 的投影列表。
#|
#| 返回一串 SQL 项：未选中的列原样在前（保持原列序），哑变量列按选中列
#| 的顺序、每列内按取值升序排在后面 —— 与 pandas 的列序一致。
our sub dummy-items(
    Mu $conn, Str:D $src,
    @names where { @names.all ~~ Any },
    @cols where { @cols.all ~~ Any },
    Mu :$prefix = Any,
    Str :$sep = '_',
    Bool :$drop-first = False,
    Bool :$dummy-na = False,
    --> List
) is export {
    my Set $sel = @cols.Set;
    my @items = @names.grep({ !$sel{$_} }).map({ quote-ident($_) }).List;
    my Set $seen = @names.Set;

    for @cols -> $c {
        my Str $q = quote-ident($c);
        my Str $pfx = dummy-prefix($prefix, $c);
        my @vals = distinct-values($conn, $src, $c);

        die Duckula::X::Frame.new(
            reason => "get-dummies: column '$c' has no non-null values; "
                    ~ "pass :dummy-na to keep a NULL indicator column"
        ) if !@vals.elems && !$dummy-na;

        my @pairs = @vals.map({ (dummy-label($pfx, $sep, $_), $_) }).List;
        @pairs = @pairs.skip(1).List if $drop-first;

        for @pairs -> $p {
            my Str $label = $p[0];
            die Duckula::X::Frame.new(
                reason => "get-dummies: dummy column '$label' collides with an "
                        ~ "existing column; use :prefix or :sep to disambiguate"
            ) if $seen{$label};
            $seen = $seen ∪ Set.new($label);
            @items.push: 'CASE WHEN ' ~ $q ~ ' = ' ~ sql-literal($p[1])
                       ~ ' THEN 1 ELSE 0 END AS ' ~ quote-ident($label);
        }

        # pandas 的 dummy_na=True 无论有没有 NULL 都会加一列（全 0）。
        if $dummy-na {
            my Str $label = dummy-label($pfx, $sep, 'nan');
            die Duckula::X::Frame.new(
                reason => "get-dummies: dummy column '$label' collides with an "
                        ~ "existing column; use :prefix or :sep to disambiguate"
            ) if $seen{$label};
            $seen = $seen ∪ Set.new($label);
            @items.push: 'CASE WHEN ' ~ $q ~ ' IS NULL THEN 1 ELSE 0 END AS '
                       ~ quote-ident($label);
        }
    }

    @items.List;
}

our sub get-dummies-sql(
    Mu $conn, Str:D $src,
    @names where { @names.all ~~ Any },
    @cols where { @cols.all ~~ Any },
    Mu :$prefix = Any,
    Str :$sep = '_',
    Bool :$drop-first = False,
    Bool :$dummy-na = False,
    --> Str
) is export {
    'SELECT ' ~ dummy-items($conn, $src, @names, @cols, :$prefix,
                            :$sep, :$drop-first, :$dummy-na).join(', ')
    ~ ' FROM (' ~ $src ~ ') AS __duckula_dummies';
}

#| 一个分箱的 CASE 表达式。
#|
#| 区间约定（写进文档，别猜）：
#|   - `right=True`（默认）：`(lo, hi]`，所有箱右端闭 —— 最大值落在最后一箱；
#|   - `right=False`：`[lo, hi)`，但**最后一箱的上界仍按闭区间**处理，
#|     否则最大值会凭空变成 NULL（pandas 在这里会把它丢掉，是个坑）；
#|   - `include-lowest`：第一箱的左端改成闭区间（等宽分箱时把 min 收进来）。
our sub cut-cases(
    Str:D $col,
    @edges where { @edges.all ~~ Any },
    Mu $labels,
    Bool :$right = True,
    Bool :$include-lowest = False,
    --> Str
) is export {
    my Str $q = quote-ident($col);
    my Int $n = @edges.elems - 1;

    die Duckula::X::Frame.new(
        reason => 'cut: need at least two bin edges, got '
                ~ @edges.elems
    ) if $n < 1;

    if $labels.defined && $labels.elems != $n {
        die Duckula::X::Frame.new(
            reason => "cut: :labels must have {@edges.elems - 1} entries "
                    ~ "(one per bin), got {$labels.elems}"
        );
    }

    my @when;
    for 0 ..^ $n -> $i {
        my $lo = @edges[$i];
        my $hi = @edges[$i + 1];
        my Str $lo-op = (!$right || ($i == 0 && $include-lowest)) ?? '>=' !! '>';
        my Str $hi-op = ($right || $i == $n - 1) ?? '<=' !! '<';
        my Str $cond = '(' ~ $q ~ ' ' ~ $lo-op ~ ' ' ~ sql-literal($lo)
                     ~ ' AND ' ~ $q ~ ' ' ~ $hi-op ~ ' ' ~ sql-literal($hi) ~ ')';
        my Str $label = $labels.defined
            ?? sql-literal($labels[$i])
            !! sql-literal(
                   ($right
                       ?? (($i == 0 && $include-lowest) ?? '[' !! '(')
                       !! '[')
                   ~ fmt-edge($lo) ~ ', ' ~ fmt-edge($hi)
                   ~ ($right ?? ']' !! ($i == $n - 1 ?? ']' !! ')'))
               );
        @when.push: 'WHEN ' ~ $cond ~ ' THEN ' ~ $label;
    }

    'CASE ' ~ @when.join(' ') ~ ' ELSE NULL END';
}

#| 等宽分箱的边界：`$n` 个箱就是 `$n + 1` 条边。
our sub equal-width-edges(Mu $min, Mu $max, Int:D $n --> List) is export {
    die Duckula::X::Frame.new(reason => 'cut: :bins must be at least 1')
        if $n < 1;
    die Duckula::X::Frame.new(
        reason => "cut: cannot split a constant column into $n bins "
                ~ '(all values are equal); pass explicit :bins edges'
    ) if $min == $max;

    my $step = ($max - $min) / $n;
    (0 .. $n).map({ $min + $step * $_ }).List;
}

#| `qcut` 的分位边界：`$q` 等分就是 `$q + 1` 个分位点。
#| 分位点可能重复（例如大量相同的值），这里做**相邻去重** —— 等价于 pandas
#| 的 `duplicates='drop'`：重复的边合并成一箱，而不是报错。
our sub qcut-edges(
    Mu $conn,
    Str:D $src,
    Str:D $col,
    Int:D $q,
    --> List
) is export {
    die Duckula::X::Frame.new(reason => 'qcut: :q must be at least 1')
        if $q < 1;

    my @items = (0 .. $q).map({
        'quantile_cont(' ~ quote-ident($col) ~ ', ' ~ ($_ / $q) ~ ') AS q' ~ $_
    }).List;
    my @vals = $conn.query(
        'SELECT ' ~ @items.join(', ') ~ ' FROM (' ~ $src ~ ') AS __duckula_qc'
    ).arrays[0].List;

    die Duckula::X::Frame.new(
        reason => 'qcut: every value in the column is NULL'
    ) unless @vals.grep(*.defined).elems;

    my @edges;
    for @vals -> $v {
        next unless $v.defined;
        next if @edges.elems && $v == @edges[*-1];
        @edges.push: $v;
    }

    die Duckula::X::Frame.new(
        reason => "qcut: column '$col' is constant; cannot split into $q bins"
    ) if @edges.elems < 2;

    # pandas 的 qcut 在分位点重合时直接报 "Bin edges must be unique"；
    # 静默少切几箱会让调用方以为真的切了 q 箱。
    die Duckula::X::Frame.new(
        reason => "qcut: quantiles are not unique; column '$col' has fewer "
                ~ "than $q distinct values (use fewer bins)"
    ) if @edges.elems < $q + 1;

    @edges.List;
}

#| 线性插值表达式（按行位置推进，pandas 的默认 `method='linear'`）。
#|
#| 语义与 pandas 一致的两点：
#|   - 前导 / 尾随的 NULL **不补**（pandas 默认 `limit_direction='forward'`，
#|     只向前填中间的空洞）；
#|   - 结果转成 DOUBLE（pandas 也会把整数列插成浮点）。
our sub interp-expr(Str:D $col, Str:D $pos --> Str) is export {
    my Str $c = quote-ident($col);
    my Str $pv = "last_value($c IGNORE NULLS) OVER (ORDER BY $pos $INTERP-FWD)";
    my Str $pi = "last_value(CASE WHEN $c IS NOT NULL THEN $pos END IGNORE NULLS) "
               ~ "OVER (ORDER BY $pos $INTERP-FWD)";
    my Str $nv = "first_value($c IGNORE NULLS) OVER (ORDER BY $pos $INTERP-BWD)";
    my Str $ni = "first_value(CASE WHEN $c IS NOT NULL THEN $pos END IGNORE NULLS) "
               ~ "OVER (ORDER BY $pos $INTERP-BWD)";

    # 分母是「两个已知点之间的行距」，同一行不会既是 pi 又是 ni，所以不为 0。
    'CASE WHEN ' ~ $c ~ ' IS NOT NULL THEN ' ~ $c
    ~ ' WHEN ' ~ $pi ~ ' IS NULL OR ' ~ $ni ~ ' IS NULL THEN NULL'
    ~ ' ELSE (' ~ $pv ~ ' + (' ~ $nv ~ ' - ' ~ $pv ~ ') * (' ~ $pos ~ ' - ' ~ $pi
    ~ ') / (' ~ $ni ~ ' - ' ~ $pi ~ '))::DOUBLE END';
}

#| 一列 Raku 值（或哈希）推断出的 DuckDB 类型。
#| 只用于「从 Raku 造表」与 `transpose`，不参与查询结果的类型映射。
our sub infer-type(Mu $v --> Str) is export {
    return 'VARCHAR' unless $v.defined;
    given $v {
        when Bool     { 'BOOLEAN' }
        when Int      { 'BIGINT' }
        when Rat|Num  { 'DOUBLE' }
        when Date     { 'DATE' }
        when DateTime { 'TIMESTAMP' }
        when Instant  { 'TIMESTAMP' }
        when Blob     { 'BLOB' }
        default       { 'VARCHAR' }
    }
}

#| 从 Raku 的行数据造一张 `VALUES` 表。
#|
#|   $d.frame(<a b>, [[1, 'x'], [2, 'y']]);
#|   $d.frame(<a b>, [[1, 'x']], :types(a => 'INTEGER'));
#|
#| 每一格都显式 `CAST` 成列类型：DuckDB 对 `VALUES` 的类型推断是「按行合并」，
#| 一行 `1` 一行 `'x'` 会直接报错 —— 显式 cast 让报错落在那一个值上，也
#| 让 `%types` 覆盖能生效。空行数据用 `WHERE 1 = 0` 造一个带类型的空表。
our sub values-sql(@names where { @names.all ~~ Any },
                   @rows where { @rows ~~ Positional },
                   :%types where { %types ~~ Associative } --> Str) is export {
    my @cols = @names.map({ $_.Str }).List;

    my @types = @cols.map({
        %types{$_}:exists ?? %types{$_}.Str !! 'VARCHAR'
    }).List;

    # 没给类型时，用第一个非空值推断（列级推断，逐值推断会让同一列一半
    # 是 BIGINT 一半是 VARCHAR）。
    for @cols.kv -> $i, $c {
        next if %types{$c}:exists;
        for @rows -> $r {
            my $v = $r[$i];
            next unless $v.defined;
            @types[$i] = infer-type($v);
            last;
        }
    }

    my Str $shape = @cols.map({ quote-ident($_) }).join(', ');

    return 'SELECT ' ~ @cols.pairs.map(-> $p {
        'CAST(NULL AS ' ~ @types[$p.key] ~ ') AS ' ~ quote-ident($p.value)
    }).join(', ') ~ ' WHERE 1 = 0' unless @rows.elems;

    my Str $tuples = @rows.map(-> $r {
        '(' ~ @cols.pairs.map(-> $p {
            my $v = $r[$p.key];
            $v.defined
                ?? 'CAST(' ~ sql-literal($v) ~ ' AS ' ~ @types[$p.key] ~ ')'
                !! 'CAST(NULL AS ' ~ @types[$p.key] ~ ')'
        }).join(', ') ~ ')'
    }).join(', ');

    'SELECT * FROM (VALUES ' ~ $tuples ~ ') AS __duckula_values(' ~ $shape ~ ')';
}
