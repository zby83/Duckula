use v6.d;
use Duckula::SQL;
use Duckula::X::Frame;
use Duckula::Clean;

#| 重塑与概览（阶段 11 第二批）的 SQL 构件。
#|
#| 与 `Duckula::Clean` 同为纯函数层：只把参数译成 SQL 片段，不碰 Frame 类型，
#| eager / lazy 两条路径共用同一份语义。
#|
#| =head2 为什么 pivot 不用 DuckDB 原生的 PIVOT
#|
#| DuckDB 的 `PIVOT ... USING ...` 语法很好用，但它被自己的语句分类器判成
#| **MULTI**（`duckdb_extract_statements` 把 PIVOT 重写成多条内部语句）。
#| 我们的只读守卫（§9.5）拒绝一切 MULTI，且不能为 PIVOT 开口子 —— 一旦允许
#| MULTI，"只读"的保证就形同虚设（`statement 1: SELECT; statement 2: DELETE`）。
#| 所以这里用**条件聚合**手搓 pivot：`sum(CASE WHEN k = 'v' THEN x END)`。
#| 代价是要先跑一次 `SELECT DISTINCT k` 拿分组值；好处是列名由我们控制、
#| 聚合函数可以任意组合、且不引入新的攻击面。
#|
#| UNPIVOT 则被判成 SELECT，可以直接用原生语法。
#|
#| =head2 列表展开的空行
#|
#| `unnest(list)` 遇到空列表/NULL 会**不产生行**（DuckDB 的语义），但 pandas /
#| Polars 的 `explode` 会保留一行 NULL。为了贴合 DataFrame 语义，`explode`
#| 默认把空列表与 NULL 都替换成 `[NULL]` 再展开（`:!keep-empty` 可切回
#| DuckDB 原生行为）。多列展开写在同一个 SELECT 列表里，天然按位置 zip，
#| 长度不齐时短的补 NULL。
unit module Duckula::Reshape;

#| 允许出现在 pivot 里的聚合函数白名单。
#|
#| 与 `cast` 的类型名同理：函数名没法参数绑定，只能拼文本。用白名单把
#| `sum` 之类固定下来，不让调用方传进任意 SQL 片段。
#| `count` 用 `count(CASE WHEN ... THEN x END)`：只数 x 非空的行，
#| 与其他聚合函数一致地忽略空值。
my constant %AGG = (
    sum      => True,
    avg      => True,
    min      => True,
    max      => True,
    first    => True,
    last     => True,
    count    => True,
    median   => True,
    stddev   => True,
    variance => True,
    product  => True,
);
my constant $AGG-HINT = 'sum, avg, min, max, first, last, count, median, '
                      ~ 'stddev, variance or product';

#| 校验 pivot 的聚合函数名，返回其规范化小写形式。
our sub check-agg(Str:D $agg --> Str) is export {
    my Str $a = $agg.trim.lc;
    die Duckula::X::Frame.new(
        reason => "pivot: unknown aggregate '$agg'; expected $AGG-HINT"
    ) unless %AGG{$a};
    $a;
}

#| 去重 column list：保持顺序、去掉重复（pivot 的分组值 / explode 的列）。
our sub distinct-list(@xs where { @xs.all ~~ Any } --> List) is export {
    my %seen;
    @xs.grep({ %seen{$_}++ == 0 }).List;
}

# ------------------------------------------------------------------ explode

#| `explode` 的投影列表。
#|
#| 未展开的列原样 `"c" AS "c"`；展开的列写成
#| `unnest(CASE WHEN "x" IS NULL OR len("x") = 0 THEN [NULL] ELSE "x" END) AS "x"`。
#| 保持列名不变，这样展开后还能接着 `filter('x > ?', 5)`。
our sub explode-items(@names where { @names.all ~~ Any },
                      @cols where { @cols.all ~~ Any },
                      Bool:D :$keep-empty = True --> List) is export {
    need-cols(@cols, @names, 'explode');
    die Duckula::X::Frame.new(reason => 'explode needs at least one column')
        unless @cols.elems;

    my Set $gone = @cols.Set;
    my @items = @names.map(-> $c {
        if $gone{$c} {
            my Str $q = quote-ident($c);
            my Str $src = $keep-empty
                ?? "CASE WHEN $q IS NULL OR len($q) = 0 THEN [NULL] ELSE $q END"
                !! $q;
            "unnest($src) AS $q";
        } else {
            quote-ident($c) ~ ' AS ' ~ quote-ident($c);
        }
    });
    @items.List;
}

#| 把投影列表包成一条完整的 SELECT。
our sub project-sql(Str:D $rel,
                    @items where { @items.all ~~ Any },
                    Str:D $alias = '__duckula_rs' --> Str) is export {
    'SELECT ' ~ @items.join(', ') ~ ' FROM (' ~ $rel ~ ') AS ' ~ $alias;
}

# ------------------------------------------------------------------ unpivot

#| 宽转长，用 SQL 标准的表因子写法：
#| `FROM rel UNPIVOT [INCLUDE NULLS] (value FOR name IN (...))`。
#|
#| 不用 DuckDB 的 `UNPIVOT ... ON ... INTO NAME ... VALUE ...` 语句形式：它
#| 在 DuckDB 2.x 里不接受 `INCLUDE NULLS`（`Parser Error: syntax error at or
#| near "NULLS"`），并且默认静默丢掉值为 NULL 的行，与 pandas `melt` 不一致。
#| `:$keep-nulls` 默认 True（NULL 行保留），`:!keep-nulls` 切回丢 NULL。
#|
#| `:$on` 是要展开的列（值列），`:$index` 是保持不动的列。`on` 不能为空：
#| 全展开没有锚列，得到的 `(name, value)` 行无法回溯到原行，通常不是想要的。
our sub unpivot-sql(
    Str:D $rel,
    @on where { @on.all ~~ Any },
    @index where { @index.all ~~ Any },
    Str:D $var,
    Str:D $val,
    Bool:D :$keep-nulls = True
    --> Str
) is export {
    die Duckula::X::Frame.new(reason => 'unpivot needs at least one column to unpivot')
        unless @on.elems;

    my Str $cols = @on.map({ quote-ident($_) }).join(', ');
    my Str $nulls = $keep-nulls ?? 'INCLUDE NULLS ' !! '';
    my Str $sql = 'SELECT * FROM (' ~ $rel ~ ') UNPIVOT ' ~ $nulls
                ~ '(' ~ quote-ident($val) ~ ' FOR ' ~ quote-ident($var)
                ~ ' IN (' ~ $cols ~ ')) AS __duckula_up';
    $sql;
}

#| 校验 `on` 与 `index` 不重叠 —— UNPIVOT 里同一列不能既展开又保留。
our sub check-unpivot-columns(@on where { @on.all ~~ Any },
                              @index where { @index.all ~~ Any },
                              @names where { @names.all ~~ Any } --> Nil) is export {
    need-cols(@on, @names, 'unpivot');
    need-cols(@index, @names, 'unpivot');

    my Set $idx = @index.Set;
    my @both = @on.grep({ $idx{$_} });
    die Duckula::X::Frame.new(
        reason => 'unpivot: columns cannot be both in :on and :index ('
                ~ @both.join(', ') ~ ')'
    ) if @both.elems;
}

# ------------------------------------------------------------------ pivot

#| 先取一遍分组值（DISTINCT），供条件聚合生成列名。
#|
#| 这是 reshape 里唯一一个**建算子时就查询数据**的地方 —— 列名必须由数据
#| 决定，没法只靠 schema。eager / lazy 都走这里，所以两边看到的列集合一致。
#| 参数（`?`）原样绑定，不拼进 SQL 文本。
#|
#| v0.60.0 起支持多键：一个键是一列（`List` 里一个元素），多键是一组列值。
our sub pivot-key-tuples(
    Mu $conn,
    Str:D $rel,
    @on where { @on.all ~~ Any },
    @params where { @params.all ~~ Any } = (),
    Bool :$keep-nulls = False
    --> List
) is export {
    my @cols = @on.List;
    die Duckula::X::Frame.new(reason => 'pivot: need at least one :on column')
        unless @cols.elems;

    my Str $sel = @cols.map({ quote-ident($_) }).join(', ');
    my Str $sql = 'SELECT DISTINCT ' ~ $sel ~ ' FROM (' ~ $rel ~ ') AS __duckula_pv';
    $sql ~= ' WHERE ' ~ @cols.map({ quote-ident($_) ~ ' IS NOT NULL' }).join(' AND ')
        unless $keep-nulls;
    $sql ~= ' ORDER BY ' ~ $sel;

    my $res = $conn.query($sql, |@params);
    $res.arrays.List.map({ .Array }).List;
}

#| 单键版本的便捷入口（crosstab 和旧的单列 pivot 用）。
our sub pivot-keys(
    Mu $conn,
    Str:D $rel,
    Str:D $on,
    @params where { @params.all ~~ Any } = (),
    Bool :$keep-nulls = False
    --> List
) is export {
    pivot-key-tuples($conn, $rel, ($on,), @params, :$keep-nulls)
        .map({ .[0] }).List;
}

#| 单列的聚合片段：`agg(CASE WHEN <pred> THEN "x" END) AS "v"`。
#|
#| `$pred` 是已经渲染好、含列名的谓词（单键是 `"k" = 'v'`，多键是
#| `"k1" = 'a' AND "k2" = 'b'`），`$name` 是输出列名。
our sub pivot-item(
    Str:D $pred,
    Str:D $value,
    Str:D $agg,
    Str:D $name
    --> Str
) is export {
    "{$agg}(CASE WHEN $pred THEN " ~ quote-ident($value) ~ ' END) AS '
    ~ quote-ident($name);
}

#| 生成 pivot 的列集合 + SQL。
#|
#| `@keys` 是上一步 DISTINCT 出来的键（单键是标量，多键是 List）；`@values` 是
#| 要聚合的列。单值列时输出列叫分组值（多键用 `_` 拼平，如 `q1_BJ`）；多值列时
#| 叫 `<值列>_<分组值>`，避免两个值列的同名聚合撞在一起。重名加 `_2` 后缀。
#|
#| 输出始终按 `index` 排序 —— 条件聚合本身不保证组顺序，和 `value-counts`
#| 同理，不补这一刀 eager/lazy 两次跑出的行序可能不同。
our sub pivot-sql(
    Str:D $rel,
    @on where { @on.all ~~ Any },
    @index where { @index.all ~~ Any },
    @values where { @values ~~ Positional },
    @keys where { @keys.all ~~ Any },
    Str:D $agg,
    Bool :$keep-nulls = False
    --> Str
) is export {
    my @cols = @on.List;
    my %taken = @index.map({ $_ => True });
    my @items = @index.map({ quote-ident($_) ~ ' AS ' ~ quote-ident($_) });

    sub add-name(Str:D $name --> Str) {
        my Str $out = $name;
        my Int $n = 2;
        while %taken{$out} {
            $out = $name ~ '_' ~ $n++;
        }
        %taken{$out} = True;
        $out;
    }

    for @keys -> $k {
        my @key-vals = $k ~~ Positional ?? $k.List !! ($k,);
        my @preds;
        my @key-names;
        for @cols Z @key-vals -> ($c, $v) {
            @preds.push: quote-ident($c) ~ ' '
                ~ ($v.defined ?? ('= ' ~ sql-literal($v)) !! 'IS NULL');
            @key-names.push: $v.defined ?? $v.Str !! 'NULL';
        }
        my Str $pred = @preds.join(' AND ');
        my Str $key-name = @key-names.join('_');

        for @values -> $v {
            my Str $name = @values.elems == 1
                ?? $key-name
                !! "{$v}_{$key-name}";
            @items.push: pivot-item($pred, $v, $agg, add-name($name));
        }
    }

    my Str $sql = 'SELECT ' ~ @items.join(', ')
                ~ ' FROM (' ~ $rel ~ ') AS __duckula_pv_src';
    if @index.elems {
        $sql ~= ' GROUP BY ' ~ @index.map({ quote-ident($_) }).join(', ')
              ~ ' ORDER BY ' ~ @index.map({ quote-ident($_) }).join(', ');
    }
    $sql;
}

# ------------------------------------------------------------------ sample

#| 采样：`USING SAMPLE`。
#|
#| 两种取法：
#|   - `:$n`（行数）→ `RESERVOIR (n ROWS)`；`n ROWS REPEATABLE (seed)` 不被
#|     DuckDB 接受（实测 parser error），必须写 RESERVOIR 形式；
#|   - `:$frac`（0<frac<=1）→ `BERNOULLI (p PERCENT)`，抽样比例可复现。
#|
#| `:$seed` 走 `REPEATABLE`，同一份输入 + 同一个种子必得同一批行 —— 测试能
#| 钉住结果，文档示例也能复现。
our sub sample-sql(
    Str:D $rel,
    Int :$n,
    Mu :$frac = Any,
    Int :$seed
    --> Str
) is export {
    my Bool $has-n = $n.defined;
    my Bool $has-frac = $frac.defined;

    die Duckula::X::Frame.new(
        reason => 'sample: pass exactly one of :n(...) or :frac(...)'
    ) if $has-n == $has-frac;

    my Str $spec;
    if $has-n {
        die Duckula::X::Frame.new(reason => 'sample: :n must be positive')
            unless $n > 0;
        $spec = "RESERVOIR ($n ROWS)";
    } else {
        die Duckula::X::Frame.new(
            reason => 'sample: :frac must be a number in (0, 1]'
        ) unless $frac ~~ Numeric && 0 < $frac <= 1;
        $spec = 'BERNOULLI (' ~ ($frac * 100).Str ~ ' PERCENT)';
    }

    die Duckula::X::Frame.new(reason => 'sample: :seed must be non-negative')
        if $seed.defined && $seed < 0;
    $spec ~= " REPEATABLE ($seed)" if $seed.defined;

    'SELECT * FROM (' ~ $rel ~ ') AS __duckula_sp USING SAMPLE ' ~ $spec;
}

# ------------------------------------------------------------------ describe

#| 概览：`SUMMARIZE`，每列一行，给出 min/max/分位数/均值/标准差/空值率。
#|
#| DuckDB 把 SUMMARIZE 分类为 SELECT，包成子查询后仍然只读，可以直接进
#| 计划树。输出列固定 12 个，所以 eager / lazy 两条路径的 schema 天然一致。
our sub describe-sql(Str:D $rel --> Str) is export {
    'SELECT * FROM (SUMMARIZE ' ~ $rel ~ ') AS __duckula_desc';
}
