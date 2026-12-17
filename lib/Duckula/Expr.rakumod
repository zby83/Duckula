use v6.d;
use Duckula::SQL;
use Duckula::Guard;
use Duckula::Clean;
use Duckula::TimeSeries;
use Duckula::X::Frame;

#| 聚合函数名 → 自动命名用的后缀。
#| `avg` 的后缀是 `mean`，这样 `col('amount').sum` 叫 `amount_sum`、
#| `.mean` 叫 `amount_mean`，和 Series 的方法名一致。
#|
#| 必须声明在 `class Duckula::Expr` **之前**：方法体里引用一个文件后面才
#| 声明的 lexical 常量，会让 Raku 的 resolver 内部崩掉
#| （`Use of Nil in string context` + `Cannot unbox a type object (Nil) to a str`），
#| 而不是给个正常的 "undeclared" 报错。同 §8.4 里记的前向引用坑。
my constant %AGG-SUFFIX = (
    sum    => 'sum',
    avg    => 'mean',
    min    => 'min',
    max    => 'max',
    count  => 'count',
    median => 'median',
);

#| 累积窗口的帧子句。
#|
#| 为什么不直接依赖 SQL 的默认帧：`sum(x) OVER (ORDER BY id)` 的默认帧是
#| `RANGE UNBOUNDED PRECEDING`，**同值的行会被当成一个 peer group**，排序键
#| 有重复时多行拿到同一个累积值。显式写 `ROWS` 严格按行推进，才和 Polars 的
#| `cum_sum()` 语义一致。
my constant $CUM-FRAME = 'ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW';

#| 排名方法名 → DuckDB 窗口函数。
#| `min` 是 SQL 的 `rank()`（并列跳号），`dense` 不跳号，`ordinal` 不并列。
my constant %RANK-FN = (
    min     => 'rank()',
    rank    => 'rank()',
    max     => 'rank()',
    dense   => 'dense_rank()',
    ordinal => 'row_number()',
    row     => 'row_number()',
);

#| 全角 ASCII（U+FF01..U+FF5E）加全角空格（U+3000）→ 半角。
my constant $FW-FROM = (0xFF01..0xFF5E).map(*.chr).join ~ (0x3000).chr;
my constant $FW-TO   = (0x21..0x7E).map(*.chr).join ~ ' ';

#| 常见零宽字符：ZWSP / ZWNJ / ZWJ / WORD JOINER / BOM。
my constant $ZW-CHARS =
    (0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF).map(*.chr).join;

#| `to-number` 要剥掉的千分位/空白/货币符号。
my constant $NUM-JUNK = q{'[,\s¥$€£￥]'};

#| 一段 SQL 表达式的包装：持有已渲染的 SQL 片段，以及它引用到的列名集合。
#|
#| 为什么自带 `$.columns`：Duckula 的防注入模型里，列名必须过白名单（§9.5.3）。
#| 但表达式是拼出来的，Frame 拿到的只是一段字符串，没法再反解出列名——
#| 所以让每个 Expr 在构造时就记住自己引用了哪些列，Frame 执行前拿这个集合
#| 去和 `names` 对账。
#|
#| 渲染本身不做任何校验：`col("x")` 里的 x 已经在构造时过了 quote-ident，
#| 哪怕叫 `a"; DROP TABLE t; --` 也只会退化成一个合法标识符。
class Duckula::Expr {
    has Str $.sql is required;
    has Set $.columns = Set.new;
    has Str $.as;

    #| 自动命名用的候选名：`col('amount').sum` → `amount_sum`。
    #| 只有「单个列引用」及其「一层聚合」能推出名字，其余为 Str 类型对象。
    has Str $.label;

    #| 这个表达式的顶层是否是聚合函数（sum/avg/min/max/count/len）。
    #| `agg` 靠它拒绝 `agg(col('city'))` 这种会在 GROUP BY 里炸掉的写法。
    has Bool $.is-aggregate = False;

    #| 窗口子句的完整文本，例如 `OVER (PARTITION BY "g" ORDER BY "id" DESC)`。
    #| 非窗口表达式是 Str 类型对象（`.defined` 为 False）。
    #|
    #| 单独存一份而不去 grep SQL 文本：`with-column` 要靠它判断「该不该补
    #| `OVER ()`」，`agg` 要靠它拒绝窗口函数 —— 都属于不该靠字符串猜测的判断。
    has Str $.window;

    #| 顶层是不是一个**裸**聚合调用（`sum("v")` 外面没套任何算术）。
    #|
    #| 只有裸聚合才能在 `with-column` 里安全地补一个 `OVER ()` 变成广播。
    #| `(sum("v") / count(*))` 这种复合表达式补在末尾会变成
    #| `(sum("v") / count(*)) OVER ()` —— 语法错误，因为 OVER 只能跟在一个
    #| 函数调用后面。所以复合情形要让用户自己给每个聚合加 `.over()`。
    has Bool $.bare-agg = False;

    #| 裸聚合的函数名（`sum` / `avg` / `min` / `max` / `count`），非聚合为 Str。
    #| 聚合下推/空集语义需要知道"这是不是 sum"（空表 sum 要补 0）。
    has Str $.agg-fn;

    #| 给表达式起别名，供 `with-column` / `select` 使用。
    method alias(Str:D $name --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => $!sql,
            columns      => $!columns,
            as           => $name,
            label        => $!label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
            bare-agg     => $!bare-agg,
            agg-fn       => $!agg-fn,
        );
    }

    method render(--> Str) { $!sql }

    #| 输出名：显式别名优先，其次可以从表达式推出的名字。
    method out-name(--> Str) { $!as // $!label }

    #| 聚合，供 group-by 的 agg 使用。单独用在 with-column 里会变成全表聚合。
    method sum(--> Duckula::Expr)   { self!aggregate('sum') }
    method mean(--> Duckula::Expr)  { self!aggregate('avg') }
    method min(--> Duckula::Expr)   { self!aggregate('min') }
    method max(--> Duckula::Expr)   { self!aggregate('max') }
    method count(--> Duckula::Expr) { self!aggregate('count') }
    method median(--> Duckula::Expr) { self!aggregate('median') }

    #| 逐元素函数。窗口/聚合标志照常传播：`sum(:v).abs` 仍是聚合，
    #| `rank().abs` 仍是窗口，`with-column` 的锚定判断不受影响。
    method abs(--> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => "abs({$!sql})",
            columns      => $!columns,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    method round(Int $digits = 0 --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => "round({$!sql}, {$digits.Int})",
            columns      => $!columns,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    #| 空值判定。`col('x').is-null` 得到布尔 Expr，可直接进 `filter`。
    #|
    #| `is-aggregate` / `window` 一并带过去：`sum(v).is-null` 仍是聚合，
    #| `rank().is-null` 仍是窗口（v0.57.0 起；以前这两个标志被丢掉，
    #| `agg(col('v').sum.is-null)` 会被当成非聚合拒绝，`with-column` 也不给
    #| 窗口表达式钉行序锚点）。
    method is-null(--> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => "({$!sql} IS NULL)",
            columns      => $!columns,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    method is-not-null(--> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => "({$!sql} IS NOT NULL)",
            columns      => $!columns,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    #| 布尔取反：`col('flag').not`
    method not(--> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => "(NOT {$!sql})",
            columns      => $!columns,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }
    # 字符串方法：直接挂在 Expr 上，不做 `.str` 二级对象。
    # 二级对象会引入跨类前向引用（`Duckula::Expr` 引用后面定义的
    # `Duckula::ExprStr`），Raku 在这上面会崩 resolver，所以改成扁平方法。
    # 用起来也更短：`col('city').starts-with('北')` 而不是 `.str.starts-with('北')`。

    method starts-with($prefix --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => "starts_with({$!sql}, {sql-literal($prefix)})",
            columns => $!columns,
        );
    }

    method contains($needle --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => "contains({$!sql}, {sql-literal($needle)})",
            columns => $!columns,
        );
    }

    method upper(--> Duckula::Expr) {
        Duckula::Expr.new(sql => "upper({$!sql})", columns => $!columns);
    }

    method lower(--> Duckula::Expr) {
        Duckula::Expr.new(sql => "lower({$!sql})", columns => $!columns);
    }

    method length(--> Duckula::Expr) {
        Duckula::Expr.new(sql => "length({$!sql})", columns => $!columns);
    }

    # ---- 字符串裁剪（v0.57.0）
    # Series 侧早就有 `$s.str.strip` / `lstrip` / `rstrip`，但 Frame 级派生列
    # 以前只能在 `sql-expr` 里手拼 `trim(...)`。这里补齐同名能力。

    #| 去掉两端空白。SQL 的 `trim` 默认只去**空格**（不含 Tab / 换行），
    #| 与 `$s.str.strip` 一致，也是 pandas `str.strip()` 的默认行为。
    #| 传字符集时只去这些字符（可多个）：`col('code').trim('_')` 生成
    #| `trim("code", '_')`，`col('s').trim('_ ')` 生成 `trim("s", '_ ')`。
    method trim(*@chars --> Duckula::Expr)  { self!str-trim('trim', |@chars) }
    method ltrim(*@chars --> Duckula::Expr) { self!str-trim('ltrim', |@chars) }
    method rtrim(*@chars --> Duckula::Expr) { self!str-trim('rtrim', |@chars) }

    method !str-trim(Str:D $fn, *@raw --> Duckula::Expr) {
        my @flat = @raw.elems == 1 && @raw[0] ~~ Positional
            ?? @raw[0].List
            !! @raw.List;
        # 字符集作为字符串字面量拼进 SQL（`sql-literal` 已处理引号转义）；
        # 空字符集等价于不过滤字符，直接省掉第二个参数。
        my Str $chars = @flat.map(*.Str).join;
        my Str $extra = $chars.chars ?? ', ' ~ sql-literal($chars) !! '';
        Duckula::Expr.new(
            sql     => $fn ~ '(' ~ $!sql ~ $extra ~ ')',
            columns => $!columns,
        );
    }

    #| 字符串拼接（pandas 的 `Series.str.cat` / Polars 的 `pl.concat_str`）：
    #|   col('province').str-cat('/').str-cat(col('city'))
    #|   col('code').str-cat(col('name'), :sep('-'))
    #| 空值按空串处理（DuckDB `concat` / `concat_ws` 语义），不像 `||`
    #| 那样一遇 NULL 整个结果就是 NULL。
    method str-cat(*@others, Str :$sep = '' --> Duckula::Expr) {
        concat-str(self, |@others, :$sep);
    }

    # ==================================================================
    # 常用清洗函数（v2.2.0）
    # ==================================================================
    # 全部只拼 SQL、不执行；通过 `!unary` 保留列白名单、标签、聚合与窗口
    # 标志，因此 eager Frame / LazyFrame / Series 三条路径行为一致。

    #| 把 SQL 片段包成新 Expr，保留列集合、标签、聚合与窗口标志。
    method !unary(Str:D $sql --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => $sql,
            columns      => $!columns,
            label        => $!label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    #| 空白归一：全角空格转半角，连续空白压成一个空格，并去掉首尾空白。
    method normalize-space(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("trim(regexp_replace(replace($s, chr(12288), ' '), '\\s+', ' ', 'g'))");
    }

    #| 删除所有空白（含 Tab、换行、全角空格），不保留分隔。
    method remove-whitespace(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("regexp_replace(replace($s, chr(12288), ''), '\\s', '', 'g')");
    }

    #| 全角 ASCII / 全角空格转半角；全角数字也会变成半角。
    method normalize-fullwidth(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("translate($s, {sql-literal($FW-FROM)}, {sql-literal($FW-TO)})");
    }

    #| 删除常见零宽字符（ZWSP / ZWNJ / ZWJ / WORD JOINER / BOM）。
    method remove-zero-width(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("translate($s, {sql-literal($ZW-CHARS)}, '')");
    }

    #| 只保留 0-9；手机号、证件号、卡号清洗的第一步。
    method normalize-digits(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("regexp_replace($s, '[^0-9]', '', 'g')");
    }

    #| 空白/空串/哨兵值转 NULL。
    #|   col('name').null-if-blank
    #|   col('name').null-if-blank('N/A', 'NULL', '-', '未知')
    #| 哨兵值按大小写不敏感、去掉首尾空白后匹配。
    method null-if-blank(*@raw --> Duckula::Expr) {
        my @flat = @raw.elems == 1 && @raw[0] ~~ Positional
            ?? @raw[0].List
            !! @raw.List;
        my @sent = @flat.map({ $_.Str.trim.lc }).grep(*.chars).unique;
        my Str $norm = "trim(regexp_replace(replace(CAST({$!sql} AS VARCHAR), chr(12288), ' '), '\\s+', ' ', 'g'))";
        my Str $sent = @sent.elems
            ?? ' OR lower(' ~ $norm ~ ') IN (' ~ @sent.map({ sql-literal($_) }).join(', ') ~ ')'
            !! '';
        self!unary(
            'CASE WHEN (' ~ $!sql ~ ' IS NULL OR ' ~ $norm ~ " = ''" ~ $sent
            ~ ') THEN NULL ELSE ' ~ $!sql ~ ' END'
        );
    }

    #| 脱敏：保留前 `keep-left` 和后 `keep-right` 位，中间替换成 `char`。
    #|   col('phone').mask                              # 138****8000
    #|   col('id').mask(:keep-left(6), :keep-right(4))  # 110101********1234
    method mask(
        Int:D :$keep-left = 3,
        Int:D :$keep-right = 4,
        Str:D :$char = '*',
        --> Duckula::Expr
    ) {
        die Duckula::X::Frame.new(reason => 'mask: keep-left must be >= 0')
            if $keep-left < 0;
        die Duckula::X::Frame.new(reason => 'mask: keep-right must be >= 0')
            if $keep-right < 0;
        die Duckula::X::Frame.new(reason => 'mask: char must not be empty')
            unless $char.chars;

        my Str $s = "CAST({$!sql} AS VARCHAR)";
        my @parts;
        @parts.push("left($s, {$keep-left.Int})") if $keep-left > 0;
        @parts.push(
            "repeat({sql-literal($char)}, greatest(length($s) - {$keep-left.Int} - {$keep-right.Int}, 0))"
        );
        @parts.push("right($s, {$keep-right.Int})") if $keep-right > 0;

        self!unary("CASE WHEN {$!sql} IS NULL THEN NULL ELSE " ~ @parts.join(' || ') ~ ' END');
    }

    #| 安全类型转换：非法值转 NULL，而不是让整条查询报错。
    method try-cast(Str:D $type --> Duckula::Expr) {
        self!unary("TRY_CAST({$!sql} AS {check-type-name($type)})");
    }

    #| 文本数字转 DOUBLE：剥掉千分位逗号、空白和常见货币符号。
    #|   '1,234.5' → 1234.5，'￥1,200' → 1200.0，'abc' → NULL
    method to-number(--> Duckula::Expr) {
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("TRY_CAST(regexp_replace($s, $NUM-JUNK, '', 'g') AS DOUBLE)");
    }

    #| 按格式解析日期，失败转 NULL。
    #|   col('d').to-date('%Y-%m-%d')
    method to-date(Str:D $format --> Duckula::Expr) {
        die Duckula::X::Frame.new(reason => 'to-date: format must not be empty')
            unless $format.chars;
        my Str $s = "CAST({$!sql} AS VARCHAR)";
        self!unary("TRY_CAST(try_strptime($s, {sql-literal($format)}) AS DATE)");
    }

    #| 值级映射（不是列名重命名）：
    #|   col('gender').map-values({ '男' => 1, '女' => 0 }, :default(-1))
    #| 未命中的值默认保留原值；给出 `:default` 则用默认值。
    method map-values(%map, :$default --> Duckula::Expr) {
        die Duckula::X::Frame.new(reason => 'map-values: mapping must not be empty')
            unless %map.elems;

        my Str $s = "CAST({$!sql} AS VARCHAR)";
        my @arms = %map.pairs.map(-> $p {
            'WHEN ' ~ $s ~ ' = CAST(' ~ sql-literal($p.key) ~ ' AS VARCHAR) THEN '
            ~ sql-literal($p.value)
        });
        my Str $else = $default.defined ?? sql-literal($default) !! $!sql;

        self!unary(
            'CASE WHEN ' ~ $!sql ~ ' IS NULL THEN NULL '
            ~ @arms.join(' ') ~ ' ELSE ' ~ $else ~ ' END'
        );
    }

    #| 数值截断到 [$lo, $hi]，NULL 保持 NULL。
    method clip($lo, $hi --> Duckula::Expr) {
        die Duckula::X::Frame.new(reason => 'clip: bounds must be defined')
            unless $lo.defined && $hi.defined;
        die Duckula::X::Frame.new(reason => 'clip: lower bound must be <= upper bound')
            if $lo > $hi;
        self!unary(
            'CASE WHEN ' ~ $!sql ~ ' IS NULL THEN NULL ELSE least(greatest('
            ~ $!sql ~ ', ' ~ sql-literal($lo) ~ '), ' ~ sql-literal($hi) ~ ') END'
        );
    }

    # ---- 时区与 Period（v0.29.0）：让 with-column 也能用
    method tz-localize(Str:D $tz --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::tz-localize-sql($!sql, $tz),
            columns => $!columns,
        );
    }
    method tz-convert(Str:D $tz --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::tz-convert-sql($!sql, $tz),
            columns => $!columns,
        );
    }
    method tz-offset(Str:D $tz --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::tz-offset-sql($!sql, $tz),
            columns => $!columns,
        );
    }
    method to-period(Str:D $freq --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::period-start-sql($!sql, $freq),
            columns => $!columns,
        );
    }
    method period-end(Str:D $freq --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::period-end-sql($!sql, $freq),
            columns => $!columns,
        );
    }
    method period-ordinal(Str:D $freq --> Duckula::Expr) {
        Duckula::Expr.new(
            sql     => Duckula::TimeSeries::period-ordinal-sql($!sql, $freq),
            columns => $!columns,
        );
    }

    #| 类型转换（pandas 的 `astype` / Polars 的 `cast`）：
    #|
    #|   col('id').cast('VARCHAR')
    #|   col('amount').cast('DECIMAL(18,4)')
    #|
    #| 类型名过白名单（`Duckula::Clean::check-type-name`）：`CAST(x AS ?)` 不成立，
    #| 类型只能拼进文本，所以它和列名一样必须由我们保证合法 —— 带分号、引号、
    #| 注释符的一律拒绝，免得 CAST 之后的文本变成另一条语句。
    method cast(Str:D $type --> Duckula::Expr) {
        # `is-aggregate` / `window` 必须一起带过去：`sum(v).cast('DOUBLE')`
        # 仍然含聚合（agg 要认它），`rank().cast('VARCHAR')` 仍然含窗口
        # （with-column 要给它钉行序锚点）。
        Duckula::Expr.new(
            sql          => "CAST({$!sql} AS {check-type-name($type)})",
            columns      => $!columns,
            label        => $!label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    #| 年 / 月 / 日：先转 DATE，再调 DuckDB 的 `year` / `month` / `day`。
    #| 文本日期（如 SQLite 的 `TEXT`）也能直接用。
    #|
    #|   col('出生日期').year.alias('出生年')
    #|   col('ts').month.alias('月')
    method year(--> Duckula::Expr)  { self!date-part('year') }
    method month(--> Duckula::Expr) { self!date-part('month') }
    method day(--> Duckula::Expr)   { self!date-part('day') }

    method !date-part(Str:D $fn --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => $fn ~ "(CAST({$!sql} AS DATE))",
            columns      => $!columns,
            label        => $!label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    #| 周岁：按参考日期（默认今天）计算整年数，生日没到会减 1。
    #| 内部用 `date_part('year', age(ref, birth))`，文本日期也能直接用。
    #|
    #|   col('出生日期').age.alias('年龄')
    #|   col('出生日期').age(Date.new(2025, 1, 1)).alias('年龄_2025')
    method age($as-of = Date.today --> Duckula::Expr) {
        my Str $ref = "CAST(" ~ sql-literal($as-of) ~ " AS DATE)";
        Duckula::Expr.new(
            sql          => "date_part('year', age($ref, CAST({$!sql} AS DATE)))",
            columns      => $!columns,
            label        => $!label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
        );
    }

    # ============================================================
    # 窗口（window functions）
    # ============================================================
    #
    # 所有窗口方法最终都汇到 `!make-window`，它只干一件事：拼出
    #   `<函数调用> OVER (<PARTITION BY …> <ORDER BY …> <帧>)`
    # 顺手把分区键 / 排序键引用到的列并进 $.columns —— 这样 Frame 的列名
    # 白名单（§9.5.3）也能看见它们，`over('custmer')` 这种拼错当场报错，
    # 而不是等 DuckDB 在运行时抛 Binder Error。

    #| 把 `over('g')` / `over(<a b>)` / `over(col('x').upper)` 规整成 Expr 列表。
    #| 裸字符串按列名处理，和 `col()` 一样过 quote-ident。
    method !keys(*@raw --> List) {
        my @flat = @raw.elems == 1 && @raw[0] ~~ Positional
            ?? @raw[0].List
            !! @raw.List;

        @flat.map(-> $k {
            $k ~~ Duckula::Expr
                ?? $k
                !! Duckula::Expr.new(
                    sql     => quote-ident($k.Str),
                    columns => Set.new($k.Str),
                    label   => $k.Str,
                );
        }).List;
    }

    method !make-window(
        Str:D $fn-sql,
        List $by,
        List $order-by,
        Bool $desc,
        Str $frame,
        --> Duckula::Expr
    ) {
        my Set $cols = $!columns;
        my @spec;

        if $by.elems {
            @spec.push: 'PARTITION BY ' ~ $by.map(*.render).join(', ');
            for $by.list -> $e { $cols = $cols ∪ $e.columns }
        }
        if $order-by.elems {
            @spec.push: 'ORDER BY '
                      ~ $order-by.map({ $_.render ~ ($desc ?? ' DESC' !! '') }).join(', ');
            for $order-by.list -> $e { $cols = $cols ∪ $e.columns }
        }
        @spec.push: $frame if $frame ne '';

        my Str $w = 'OVER (' ~ @spec.join(' ') ~ ')';

        Duckula::Expr.new(
            sql      => $fn-sql ~ ' ' ~ $w,
            columns  => $cols,
            label    => $!label,
            window   => $w,
        );
    }

    #| 给聚合表达式加上窗口子句（Polars 的 `over`）：
    #|
    #|   col('amount').sum.over('dept');                    # 每个 dept 的总额
    #|   col('amount').sum.over('dept', :order-by('day'));  # 部门内按天累计
    #|   col('amount').mean.over();                         # 全表均值
    #|
    #| 注意 `.over()` 之后 `is-aggregate` 变成 False：它已经是**逐行**的窗口
    #| 值，不再是会折叠行的聚合，所以能安全地放进 `with-column`。
    method over(
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'over');
        die Duckula::X::Frame.new(
            reason => "'{$!sql}' already has a window clause; "
                    ~ 'apply .over() once, on the aggregate itself'
        ) if $!window.defined;

        # `"amount" OVER (...)` / `1 OVER (...)` 都不是合法 SQL。OVER 只能跟在
        # 函数调用后面，用「有没有括号」做一次廉价的前置检查，比让 DuckDB
        # 报 Binder Error 更好读。
        die Duckula::X::Frame.new(
            reason => ".over() applies a window to a function call, but '{$!sql}' "
                    ~ "is not one; try col('x').sum.over(...) or .cum-sum / .rank"
        ) unless $!sql.contains('(');

        self!make-window(
            $!sql,
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            '',
        );
    }

    #| 累积求和（Polars 的 `cum_sum`）：
    #|
    #|   $df.with-column(col('amount').cum-sum.alias('running'));
    #|   $df.with-column(col('amount').cum-sum('dept', :order-by<day>).alias('running'));
    #|
    #| 不给 `order-by` 时按扫描顺序推进（和 Polars 依赖 frame 行序一个意思）。
    method cum-sum(
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'cum-sum');
        self!cumulative('sum', |@by, :$order-by, :$desc);
    }

    method cum-max(
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'cum-max');
        self!cumulative('max', |@by, :$order-by, :$desc);
    }

    method cum-min(
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'cum-min');
        self!cumulative('min', |@by, :$order-by, :$desc);
    }

    #| 累积计数（数非 NULL）。相当于 Polars 的 `cum_count`。
    method cum-count(
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'cum-count');
        self!cumulative('count', |@by, :$order-by, :$desc);
    }

    method !cumulative(
        Str:D $fn,
        *@by,
        :$order-by,
        Bool :$desc = False,
        --> Duckula::Expr
    ) {
        # `len()` 的 SQL 本身就是 `count(*)`，再包一层会变成 `count(count(*))`。
        my Str $base = $!sql.starts-with('count(')
            ?? $!sql
            !! $fn ~ '(' ~ $!sql ~ ')';

        my $e = self!make-window(
            $base,
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            $CUM-FRAME,
        );

        $e.clone-with(label => $!label.defined ?? "{$!label}_cum_{%AGG-SUFFIX{$fn} // $fn}" !! Str);
    }

    #| 前后挪一行（Polars 的 `shift`）：正数取前一行，负数取后一行。
    #| 没有 order-by 时按扫描顺序，和 `cum-sum` 一致。
    method shift(
        Int $n = 1,
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'shift');
        die Duckula::X::Frame.new(reason => 'shift() needs a non-zero offset')
            if $n == 0;

        my Str $fn = $n < 0 ?? 'lead' !! 'lag';
        my $e = self!make-window(
            $fn ~ '(' ~ $!sql ~ ', ' ~ $n.abs ~ ')',
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            '',
        );

        $e.clone-with(label => $!label.defined ?? "{$!label}_shift" !! Str);
    }

    #| 与前一行的差（Polars 的 `diff`）：`x - lag(x, n)`。
    method diff(
        Int $n = 1,
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'diff');
        my $lag = self.shift($n, |@by, :$order-by, :$desc);

        Duckula::Expr.new(
            sql    => '(' ~ $!sql ~ ' - ' ~ $lag.sql ~ ')',
            columns => $lag.columns,
            label  => $!label.defined ?? "{$!label}_diff" !! Str,
            window => $lag.window,
        );
    }

    #| 排名（Polars 的 `rank`）：默认升序，`:desc` 反序。
    #|
    #|   col('score').rank;                 # rank() OVER (ORDER BY "score")
    #|   col('score').rank(:desc);          # 从大到小
    #|   col('score').rank(:method<dense>); # 并列不跳号
    #|
    #| 默认 `min` 走 SQL 的 `rank()`（并列跳号，1,1,3），和 pandas 的
    #| `rank(method='min')` 一致；`ordinal` 走 `row_number()`（1,2,3）。
    method rank(
        Bool :$desc = False,
        Str :$method = 'min',
        *@by,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'rank');
        my Str $fn = %RANK-FN{$method} // '';
        die Duckula::X::Frame.new(
            reason => "unknown rank method '$method'; "
                    ~ "use one of {%RANK-FN.keys.sort.join(', ')}"
        ) if $fn eq '';

        my $e = self!make-window($fn, self!keys(|@by), (self,), $desc, '');

        $e.clone-with(label => $!label.defined ?? "{$!label}_rank" !! Str);
    }

    #| 以「当前行和前 w-1 行」为窗口的滚动求和（Polars 的 `rolling_sum`）。
    #|
    #| 窗口不满时按现有的行算（就是 `min_periods = 1` 的语义），这也是
    #| SQL 帧 `ROWS BETWEEN w-1 PRECEDING AND CURRENT ROW` 的默认行为。
    method rolling-sum(
        Int $w,
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'rolling-sum');
        self!rolling('sum', $w, |@by, :$order-by, :$desc);
    }

    method rolling-mean(
        Int $w,
        *@by,
        :$order-by,
        Bool :$desc = False,
        *%extra,
        --> Duckula::Expr
    ) {
        reject-named(%extra, 'rolling-mean');
        self!rolling('avg', $w, |@by, :$order-by, :$desc);
    }

    method !rolling(
        Str:D $fn,
        Int $w,
        *@by,
        :$order-by,
        Bool :$desc = False,
        --> Duckula::Expr
    ) {
        die Duckula::X::Frame.new(reason => "rolling window must be >= 1, got $w")
            if $w < 1;

        my $e = self!make-window(
            $fn ~ '(' ~ $!sql ~ ')',
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            'ROWS BETWEEN ' ~ ($w - 1) ~ ' PRECEDING AND CURRENT ROW',
        );

        $e.clone-with(label => $!label.defined ?? "{$!label}_rolling_{%AGG-SUFFIX{$fn}}" !! Str);
    }

    #| 通用窗口聚合（v0.27.0）：rolling / expanding 共用的骨架。
    #| `min-periods > 1` 时用同一个帧的 count(*) 做门槛，不足的行给 NULL；
    #| CASE 包住窗口后仍把 `window` 传下去，Frame.with-column 据此锚定行序。
    method !window-agg(
        Str:D $fn,
        Str:D $frame,
        Int:D $min-periods,
        List $by,
        List $order-by,
        Bool:D $desc,
        Str:D $suffix,
        --> Duckula::Expr
    ) {
        my $e = self!make-window(
            $fn ~ '(' ~ $!sql ~ ')', $by, $order-by, $desc, $frame);

        if $min-periods > 1 {
            my $c = self!make-window(
                'count(' ~ $!sql ~ ')', $by, $order-by, $desc, $frame);
            $e = Duckula::Expr.new(
                sql     => 'CASE WHEN ' ~ $c.sql ~ ' >= ' ~ $min-periods
                           ~ ' THEN ' ~ $e.sql ~ ' ELSE NULL END',
                columns => $e.columns ∪ $c.columns,
                label   => $e.label,
                window  => $e.window,
            );
        }

        $e.clone-with(
            label => $!label.defined ?? "{$!label}_{$suffix}" !! Str);
    }

    #| `$s.rolling(3).mean` 这类调用落到这里的 Expr 版本。
    #| fn 走白名单（pandas 名 → DuckDB 名），窗口帧由 TimeSeries 生成。
    method rolling(
        Str:D $fn,
        Int:D $w,
        *@by,
        :$order-by,
        Bool :$desc = False,
        Bool :$center = False,
        Int :$min-periods = 1,
        --> Duckula::Expr
    ) {
        self!window-agg(
            check-roll-fn($fn),
            Duckula::TimeSeries::rolling-frame($w, :$center),
            $min-periods,
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            "rolling_{$fn}",
        );
    }

    #| 从头累积到当前行（pandas 的 expanding）。
    method expanding(
        Str:D $fn,
        *@by,
        :$order-by,
        Bool :$desc = False,
        Int :$min-periods = 1,
        --> Duckula::Expr
    ) {
        self!window-agg(
            check-roll-fn($fn),
            Duckula::TimeSeries::expanding-frame(),
            $min-periods,
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            "expanding_{$fn}",
        );
    }

    #| 百分比变化：`x / lag(x, periods) - 1`。
    #| 分母用 NULLIF 挡住除零 —— DuckDB 的 1/0 是 Inf，pandas 是 NaN。
    method pct-change(
        Int:D $periods = 1,
        *@by,
        :$order-by,
        Bool :$desc = False,
        --> Duckula::Expr
    ) {
        die Duckula::X::Frame.new(
            reason => "pct-change periods must be >= 1, got $periods"
        ) if $periods < 1;

        my $lag = self!make-window(
            'lag(' ~ $!sql ~ ', ' ~ $periods ~ ')',
            self!keys(|@by),
            $order-by.defined ?? self!keys($order-by) !! (),
            $desc,
            '',
        );
        Duckula::Expr.new(
            sql     => '((' ~ $!sql ~ ') / NULLIF(' ~ $lag.sql ~ ', 0) - 1)',
            columns => $lag.columns,
            label   => $!label.defined ?? "{$!label}_pct" !! Str,
            window  => $lag.window,
        );
    }

    #| 换一个 label 造一份新 Expr（内部用，避免十处重复写全字段构造）。
    method clone-with(Str :$label --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => $!sql,
            columns      => $!columns,
            as           => $!as,
            label        => $label,
            is-aggregate => $!is-aggregate,
            window       => $!window,
            bare-agg     => $!bare-agg,
        );
    }

    method !aggregate(Str:D $fn --> Duckula::Expr) {
        # 注意别写成 "$fn({$!sql})" —— 插值会把 $fn(...) 当成函数调用。
        my $base = $!label;
        Duckula::Expr.new(
            sql          => $fn ~ '(' ~ $!sql ~ ')',
            columns      => $!columns,
            label        => $base.defined ?? "{$base}_{%AGG-SUFFIX{$fn}}" !! Str,
            is-aggregate => True,
            bare-agg     => True,
            agg-fn       => $fn,
        );
    }

    method gist(--> Str) { $!sql }

    method raku(--> Str) { "col-expr({$!sql.raku})" }
}

#| 造一个列引用。列名在这里就过 quote-ident，之后怎么拼都安全。
sub col(Str:D $name --> Duckula::Expr) is export {
    Duckula::Expr.new(sql => quote-ident($name), columns => Set.new($name), label => $name);
}

#| 造一个字面量表达式（给需要显式包一层的场景用）。
sub lit($value --> Duckula::Expr) is export {
    Duckula::Expr.new(sql => sql-literal($value));
}

#| 行数：`count(*)`。group-by 之后用它数每组的行数，比 `col('x').count` 更准
#| （后者不数 x 为 NULL 的行）。对应 Polars 的 `pl.len()`。
sub len(--> Duckula::Expr) is export {
    Duckula::Expr.new(
        sql          => 'count(*)',
        label        => 'len',
        is-aggregate => True,
        bare-agg     => True,
        agg-fn       => 'count',
    );
}

my sub coerce($v --> Duckula::Expr) {
    $v ~~ Duckula::Expr ?? $v !! Duckula::Expr.new(sql => sql-literal($v));
}

my sub binop(Str:D $op, $a, $b --> Duckula::Expr) {
    my Duckula::Expr $l = coerce($a);
    my Duckula::Expr $r = coerce($b);
    # window 必须传播：`rank() OVER (...) + 0` 里仍然含窗口函数，with-column
    # 要靠这个标志走行序锚定，否则整列的算完之后行序会被 DuckDB 重排。
    my Str $w = $l.window // $r.window;
    Duckula::Expr.new(
        sql          => '(' ~ $l.sql ~ ' ' ~ $op ~ ' ' ~ $r.sql ~ ')',
        columns      => $l.columns ∪ $r.columns,
        is-aggregate => $l.is-aggregate || $r.is-aggregate,
        window       => $w,
    );
}

# ============================================================
# 算术
# ============================================================

multi sub infix:<+>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('+', $a, $b) }
multi sub infix:<+>(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('+', $a, $b) }
multi sub infix:<+>(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('+', $a, $b) }

multi sub infix:<->(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('-', $a, $b) }
multi sub infix:<->(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('-', $a, $b) }
multi sub infix:<->(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('-', $a, $b) }

multi sub infix:<*>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('*', $a, $b) }
multi sub infix:<*>(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('*', $a, $b) }
multi sub infix:<*>(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('*', $a, $b) }

multi sub infix:</>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('/', $a, $b) }
multi sub infix:</>(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('/', $a, $b) }
multi sub infix:</>(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('/', $a, $b) }

multi sub prefix:<->(Duckula::Expr:D $a --> Duckula::Expr) is export {
    Duckula::Expr.new(
        sql          => "(-{$a.sql})",
        columns      => $a.columns,
        is-aggregate => $a.is-aggregate,
        window       => $a.window,
    );
}

# ============================================================
# 比较（返回布尔表达式，喂给 filter）
# ============================================================

multi sub infix:<==>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('=', $a, $b) }
multi sub infix:<==>(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('=', $a, $b) }
multi sub infix:<==>(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('=', $a, $b) }

multi sub infix:<!=>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<>', $a, $b) }
multi sub infix:<!=>(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('<>', $a, $b) }
multi sub infix:<!=>(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<>', $a, $b) }

multi sub infix:«>»(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('>', $a, $b) }
multi sub infix:«>»(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('>', $a, $b) }
multi sub infix:«>»(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('>', $a, $b) }

multi sub infix:«<»(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<', $a, $b) }
multi sub infix:«<»(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('<', $a, $b) }
multi sub infix:«<»(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<', $a, $b) }

multi sub infix:«>=»(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('>=', $a, $b) }
multi sub infix:«>=»(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('>=', $a, $b) }
multi sub infix:«>=»(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('>=', $a, $b) }

multi sub infix:«<=»(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<=', $a, $b) }
multi sub infix:«<=»(
    Duckula::Expr:D $a,
    Any:D $b,
    --> Duckula::Expr
) is export { binop('<=', $a, $b) }
multi sub infix:«<=»(
    Any:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('<=', $a, $b) }

# ============================================================
# 逻辑
# ============================================================

multi sub infix:<&>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('AND', $a, $b) }
multi sub infix:<|>(
    Duckula::Expr:D $a,
    Duckula::Expr:D $b,
    --> Duckula::Expr
) is export { binop('OR', $a, $b) }

# `prefix:<!>` 不能重载（Raku 报 "Too many symbols provided for categorical of
# type prefix; needs only 1"），所以取反走方法：`col('flag').not`。

# ============================================================
# 表达式 helpers（v0.33.0）
# ============================================================
# 目标：让 SQL 片段进入 Expr 时仍带上列白名单与窗口锚定信息，
# 不再让调用方手写 `Duckula::Expr.new(...)` 然后忘记 `columns` / `window`。
# 仍然保持"翻译层"定位：这些 helper 只拼 SQL 文本，不执行任何计算。

#| 把一段受信任的 SQL 片段包成 Expr。列名要显式给出，供 Frame 做白名单校验；
#| 片段里若含窗口函数，除了把 `OVER (...)` 写进 $sql，还要传 :window，
#| 这样 with-column 才会走窗口锚定（否则 DuckDB 报 window functions not supported here）。
sub sql-expr(
    Str:D $sql,
    *@cols,
    Str :$window,
    Str :$label,
    --> Duckula::Expr
) is export {
    die Duckula::X::Frame.new(reason => 'sql-expr needs a non-empty SQL fragment')
        unless so $sql.trim.chars;
    Duckula::Expr.new(
        sql     => $sql,
        columns => Set.new(@cols.map(*.Str)),
        |(($window.defined ?? (window => $window) !! ())),
        |(($label.defined  ?? (label  => $label)  !! ())),
    );
}

my sub func-list(Str:D $fn, *@vals, Int:D :$min! --> Duckula::Expr) {
    die Duckula::X::Frame.new(reason => "$fn() needs at least $min argument(s)")
        if @vals.elems < $min;
    my @e = @vals.map({ coerce($_) });
    my Set $cols = Set.new;
    my Str $w;
    my Bool $agg = False;
    for @e -> $e {
        $cols = $cols ∪ $e.columns;
        $agg = True if $e.is-aggregate;
        $w = $e.window if !$w.defined && $e.window.defined;
    }
    Duckula::Expr.new(
        sql          => $fn ~ '(' ~ @e.map(*.render).join(', ') ~ ')',
        columns      => $cols,
        is-aggregate => $agg,
        window       => $w,
    );
}

#| 调用已注册的 SQL 宏或 DuckDB 函数，返回可组合的 Expr。
#|
#|   $s.register-macro('norm_phone', :params<s>,
#|       body => q{regexp_replace(trim(s), '[^0-9]', '', 'g')});
#|   $df.with-column(udf('norm_phone', col('phone')).alias('phone2'));
#|
#| 函数名走标识符白名单；参数可以是 Expr 或字面量。
sub udf(Str:D $name, *@args, Str :$label --> Duckula::Expr) is export {
    die Duckula::X::Frame.new(
        reason => "udf: '$name' is not a valid function name"
    ) unless $name ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _]>* $/;

    my Duckula::Expr $e = func-list($name, |@args, :min(0));
    Duckula::Expr.new(
        sql          => $e.sql,
        columns      => $e.columns,
        is-aggregate => $e.is-aggregate,
        window       => $e.window,
        |($label.defined ?? (label => $label) !! ()),
    );
}

#| SQL CASE 表达式。两种写法都支持：
#|   case-when($cond1, $val1, $cond2, $val2, :else($v))
#|   case-when([($cond1, $val1), ($cond2, $val2)], :else($v))
#| cond 可以是 Expr 或受信任的 SQL 片段字符串。
sub case-when(*@raw, :$else --> Duckula::Expr) is export {
    my Bool $wrapped = @raw.elems > 0
        && so [&&] @raw.map({ $_ ~~ Positional && $_.elems == 2 });
    die Duckula::X::Frame.new(
        reason => 'case-when needs condition/value pairs (got an odd number of arguments)'
    ) if !$wrapped && @raw.elems % 2;

    my @arms = $wrapped ?? @raw.List !! @raw.rotor(2);

    die Duckula::X::Frame.new(reason => 'case-when needs at least one WHEN arm')
        unless @arms.elems;

    my @parts;
    my Set $cols = Set.new;
    my Str $w;
    my Bool $agg = False;
    for @arms -> $arm {
        die Duckula::X::Frame.new(
            reason => 'each case-when arm must be a two-element list: (condition, value)'
        ) unless $arm ~~ Positional && $arm.elems == 2;

        my ($c, $v) = $arm.List;
        my Duckula::Expr $cond = $c ~~ Duckula::Expr ?? $c !! sql-expr($c.Str);
        my Duckula::Expr $val  = coerce($v);
        @parts.push: 'WHEN ' ~ $cond.render ~ ' THEN ' ~ $val.render;
        $cols = $cols ∪ $cond.columns ∪ $val.columns;
        for ($cond, $val) -> $e {
            $agg = True if $e.is-aggregate;
            $w = $e.window if !$w.defined && $e.window.defined;
        }
    }
    if $else.defined {
        my $e = coerce($else);
        @parts.push: 'ELSE ' ~ $e.render;
        $cols = $cols ∪ $e.columns;
        $agg = True if $e.is-aggregate;
        $w = $e.window if !$w.defined && $e.window.defined;
    }
    Duckula::Expr.new(
        sql          => 'CASE ' ~ @parts.join(' ') ~ ' END',
        columns      => $cols,
        is-aggregate => $agg,
        window       => $w,
    );
}

#| `ibis.least` / `ibis.greatest` 的直接对应；参数可以是 Expr 或字面量。
sub least(*@vals --> Duckula::Expr) is export   { func-list('least', |@vals, :min(2)) }
sub greatest(*@vals --> Duckula::Expr) is export { func-list('greatest', |@vals, :min(2)) }

#| `coalesce(a, b, ...)`；比起 Frame.fill-nulls 更适合嵌在别的表达式里。
sub coalesce(*@vals --> Duckula::Expr) is export { func-list('coalesce', |@vals, :min(1)) }

#| 拼接字符串（v0.57.0）：`concat-str(col('a'), '-', col('b'))`。
#|
#| 对应 pandas 的 `Series.str.cat` / Polars 的 `pl.concat_str`。名字**不叫
#| `cat`**：`Series.cat` 已经是分类（Categorical）访问器，同名会误导。
#|
#| 为什么不用 SQL 的 `||`：`'a' || NULL` 的结果是 NULL，打标签时一个空字段
#| 会把整条备注吞掉。DuckDB 的 `concat`（无分隔符）/ `concat_ws`（有分隔符）
#| 都把 NULL 当空串，语义更像 pandas 的 `str.cat(na_rep='')`。
#| 分隔符本身是受信任的字面量（走 `sql-literal` 转义）。
sub concat-str(*@parts, Str :$sep = '' --> Duckula::Expr) is export {
    # 允许 `cat((col('a'), col('b')))` 这种位置化列表写法，和 least/greatest 一致。
    my @flat = @parts.elems == 1 && @parts[0] ~~ Positional
        ?? @parts[0].List
        !! @parts.List;
    die Duckula::X::Frame.new(reason => 'concat-str() needs at least one argument')
        unless @flat.elems;

    my @e = @flat.map({ coerce($_) });
    my Set $cols = Set.new;
    my Str $w;
    my Bool $agg = False;
    for @e -> $e {
        $cols = $cols ∪ $e.columns;
        $agg = True if $e.is-aggregate;
        $w = $e.window if !$w.defined && $e.window.defined;
    }
    my Str $sql = $sep.chars
        ?? 'concat_ws(' ~ sql-literal($sep) ~ ', ' ~ @e.map(*.render).join(', ') ~ ')'
        !! 'concat(' ~ @e.map(*.render).join(', ') ~ ')';
    Duckula::Expr.new(
        sql          => $sql,
        columns      => $cols,
        is-aggregate => $agg,
        window       => $w,
    );
}

#| 随机 UUID（DuckDB `uuid()`，v4 语义）。
#|
#| **只在执行时生成**：派生 Frame 未物化时每次执行（`.rows` / `.to-csv` …）
#| 都会重跑 SQL，于是拿到不同的 id。要稳定的主键先 `to-table` 物化一次。
sub uuid(--> Duckula::Expr) is export {
    Duckula::Expr.new(sql => 'uuid()', label => 'uuid');
}

#| 时间有序的 UUIDv7（DuckDB `uuidv7()`）：前缀是毫秒时间戳，大体按生成
#| 顺序递增，做聚簇主键比 v4 友好。依赖 DuckDB 版本支持（1.4.x 实测可用）。
sub uuid-v7(--> Duckula::Expr) is export {
    Duckula::Expr.new(sql => 'uuidv7()', label => 'uuid');
}

#| `expr IN (SELECT ...)`。子查询作为受信任片段传入（走 Guard 的单语句 / 占位符检查），
#| 左侧列的白名单照常保留。
sub isin-subquery($value, Str:D $subquery --> Duckula::Expr) is export {
    check-fragment($subquery);
    my Duckula::Expr $v = coerce($value);
    Duckula::Expr.new(
        sql          => $v.render ~ ' IN (' ~ $subquery ~ ')',
        columns      => $v.columns,
        is-aggregate => $v.is-aggregate,
        window       => $v.window,
    );
}

#| ibis 的 `lag(n, default)`：Duckula 的 `.shift` 没有 default 参数，
#| 这里直接生成 coalesce(lag(...) OVER (...), default)，并保留窗口锚定属性。
sub lag-default(
    $value,
    Int:D $offset = 1,
    *@by,
    Str :$order-by,
    Bool :$desc = False,
    :$default = 0,
    --> Duckula::Expr
) is export {
    my Duckula::Expr $base = $value ~~ Duckula::Expr ?? $value !! col($value.Str);
    my Duckula::Expr $shifted = $order-by.defined
        ?? $base.shift($offset, |@by, :$order-by, :$desc)
        !! $base.shift($offset, |@by, :$desc);
    my Duckula::Expr $def = coerce($default);
    Duckula::Expr.new(
        sql     => 'coalesce(' ~ $shifted.render ~ ', ' ~ $def.render ~ ')',
        columns => $shifted.columns ∪ $def.columns,
        window  => $shifted.window,
        label   => $shifted.label,
    );
}
