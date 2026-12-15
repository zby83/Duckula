use v6.d;
use Duckula::SQL;
use Duckula::Clean;
use Duckula::X::Frame;

#| 读侧文件源的 SQL 构件（JSON / Excel）。
#|
#| 与 `Duckula::Write` 对称：路径永远作为绑定参数 `?` 交给 DuckDB，
#| 只有选项进 SQL 文本，而且选项一律走白名单 + sql-literal。
#|
#| 为什么不把整条 `read_json_auto('path')` 拼好再传进去：那样文件名里
#| 一个单引号就是注入点。现在 `Session.sql` 收到的 SQL 里只有 `?`，
#| `relation-sql` 里的字面量是 `render-bindings` 事后固化的，二者不是一回事。
unit module Duckula::IO;

my constant JSON-FORMATS = <auto newline_delimited array unstructured>.Set;
my constant JSON-RECORDS = <auto true false>.Set;

#| 上面白名单里的选项一一对应到 csv-source-sql 的具名参数。
#| 键名就是 DuckDB 的参数名（不是 pandas 名），避免一层隐式翻译。
#| 字符串里出现的不是合法标识符，是文档备注，不参与分派。

#| 把列名 => 类型名的 Hash 渲染成 DuckDB 的 STRUCT 字面量，类型名逐个
#| 过 check-type-name；列名走 sql-literal（中文/空格列名安全）。
sub csv-types-literal($types --> Str) {
    die Duckula::X::Frame.new(reason => 'types must be a Hash of column => type') unless $types ~~ Associative;
    my @pairs = $types.kv.map(-> $k, $v {
        sql-literal($k.Str) ~ ': ' ~ sql-literal(check-type-name($v.Str))
    });
    '{' ~ @pairs.join(', ') ~ '}';
}

#| `read_csv(...)` 的来源 SQL，路径留一个 `?`。
#|
#|   csv-source-sql(:delim<;>, :skip(1), :types({ amount => 'INTEGER' }))
#|   # SELECT * FROM read_csv(?, delim = ';', skip = 1, types = {'amount': 'INTEGER'})
#|
#| 选项一律白名单 + sql-literal；`types` 的类型名过形态校验，
#| 不接受 SQL 片段。`names` 是列名列表，每项按字符串字面量渲染。
#| 零选项时继续走 `read_csv_auto`（自动嗅探分隔符/类型）以保持行为兼容；
#| 给了任一选项才走 `read_csv`，因为 `read_csv` 的默认分隔符是逗号，
#| 不给 delim 会改变对分号/制表符文件的既有行为。
our sub csv-source-sql(
    Str :$delim, Str :$quote, Str :$escape, Str :$comment, Str :$nullstr,
    Str :$new-line, Str :$dateformat, Str :$timestampformat, Str :$encoding,
    Bool :$header, Bool :$all-varchar, Bool :$ignore-errors, Bool :$null-padding,
    Bool :$normalize-names, Bool :$filename, Bool :$union-by-name,
    Bool :$hive-partitioning, Bool :$allow-quoted-nulls,
    Int :$skip, Int :$maximum-line-size, Int :$sample-size,
    Mu :$names = Any, Mu :$types = Any,
    --> Str
) is export {
    # 零选项 -> 保持老行为（自动嗅探）。给一个选项就走显式 read_csv。
    my @given = $delim, $quote, $escape, $comment, $nullstr, $new-line,
                $dateformat, $timestampformat, $encoding, $header, $all-varchar,
                $ignore-errors, $null-padding, $normalize-names, $filename,
                $union-by-name, $hive-partitioning, $allow-quoted-nulls,
                $skip, $maximum-line-size, $sample-size, $names, $types;
    return 'SELECT * FROM read_csv_auto(?)' unless @given.first(*.defined);

    my @args = '?';
    # 逐项拼装；选项名写在签名里，天然白名单，值一律走字面量/数值渲染。
    @args.push('delim = ' ~ sql-literal($delim)) if $delim.defined;
    @args.push('quote = ' ~ sql-literal($quote)) if $quote.defined;
    @args.push('escape = ' ~ sql-literal($escape)) if $escape.defined;
    @args.push('comment = ' ~ sql-literal($comment)) if $comment.defined;
    @args.push('nullstr = ' ~ sql-literal($nullstr)) if $nullstr.defined;
    @args.push('new_line = ' ~ sql-literal($new-line)) if $new-line.defined;
    @args.push('dateformat = ' ~ sql-literal($dateformat)) if $dateformat.defined;
    @args.push('timestampformat = ' ~ sql-literal($timestampformat)) if $timestampformat.defined;
    @args.push('encoding = ' ~ sql-literal($encoding)) if $encoding.defined;
    @args.push('header = ' ~ sql-literal($header)) if $header.defined;
    @args.push('all_varchar = ' ~ sql-literal($all-varchar)) if $all-varchar.defined;
    @args.push('ignore_errors = ' ~ sql-literal($ignore-errors)) if $ignore-errors.defined;
    @args.push('null_padding = ' ~ sql-literal($null-padding)) if $null-padding.defined;
    @args.push('normalize_names = ' ~ sql-literal($normalize-names)) if $normalize-names.defined;
    @args.push('filename = ' ~ sql-literal($filename)) if $filename.defined;
    @args.push('union_by_name = ' ~ sql-literal($union-by-name)) if $union-by-name.defined;
    @args.push('hive_partitioning = ' ~ sql-literal($hive-partitioning)) if $hive-partitioning.defined;
    @args.push('allow_quoted_nulls = ' ~ sql-literal($allow-quoted-nulls)) if $allow-quoted-nulls.defined;
    @args.push("skip = {$skip}") if $skip.defined;
    @args.push("maximum_line_size = {$maximum-line-size}") if $maximum-line-size.defined;
    @args.push("sample_size = {$sample-size}") if $sample-size.defined;
    if $names.defined {
        die Duckula::X::Frame.new(reason => 'names must be a list of column names') unless $names ~~ Positional;
        @args.push('names = [' ~ $names.map({ sql-literal($_.Str) }).join(', ') ~ ']');
    }
    @args.push('types = ' ~ csv-types-literal($types)) if $types.defined;
    'SELECT * FROM read_csv(' ~ @args.join(', ') ~ ')';
}

#| `read_parquet(...)` 的来源 SQL。路径留 `?`。
our sub parquet-source-sql(
    Bool :$union-by-name, Bool :$hive-partitioning, Bool :$filename,
    --> Str
) is export {
    my @args = '?';
    @args.push('union_by_name = ' ~ sql-literal($union-by-name)) if $union-by-name.defined;
    @args.push('hive_partitioning = ' ~ sql-literal($hive-partitioning)) if $hive-partitioning.defined;
    @args.push('filename = ' ~ sql-literal($filename)) if $filename.defined;
    'SELECT * FROM read_parquet(' ~ @args.join(', ') ~ ')';
}

#| `read_json_auto(...)` 的来源 SQL，路径留一个 `?`。
#|
#|   json-source-sql(:format<array>, :ignore-errors)
#|   # SELECT * FROM read_json_auto(?, format = 'array', ignore_errors = true)
#|
#| `format` / `records` 必须是白名单里的字符串，不能是任意 SQL 片段。
our sub json-source-sql(
    Str :$format,
    Str :$records,
    Int :$maximum-depth,
    Bool :$ignore-errors,
    --> Str
) is export {
    if $format.defined {
        die Duckula::X::Frame.new(
            reason => "unknown JSON format '{$format}'; expected one of "
                    ~ JSON-FORMATS.keys.sort.join(', ')
        ) unless JSON-FORMATS{$format};
    }
    if $records.defined {
        die Duckula::X::Frame.new(
            reason => "JSON records must be auto/true/false, got '{$records}'"
        ) unless JSON-RECORDS{$records};
    }
    if $maximum-depth.defined && $maximum-depth < 1 {
        die Duckula::X::Frame.new(reason => 'maximum-depth must be positive');
    }

    my @args = '?';
    @args.push('format = ' ~ sql-literal($format)) if $format.defined;
    @args.push('records = ' ~ sql-literal($records)) if $records.defined;
    @args.push("maximum_depth = {$maximum-depth}") if $maximum-depth.defined;
    @args.push('ignore_errors = ' ~ sql-literal($ignore-errors))
        if $ignore-errors.defined;
    'SELECT * FROM read_json_auto(' ~ @args.join(', ') ~ ')';
}

#| `read_xlsx(...)` 的来源 SQL，路径留一个 `?`。
#|
#| 注意参数名是 `sheet`（DuckDB v2.x），不是 `sheet_name`。
our sub excel-source-sql(
    Str :$sheet,
    Bool:D :$header = True,
    Bool:D :$all-varchar = False,
    --> Str
) is export {
    my @args = '?';
    @args.push('sheet = ' ~ sql-literal($sheet)) if $sheet.defined;
    @args.push('header = ' ~ sql-literal($header));
    @args.push('all_varchar = ' ~ sql-literal($all-varchar));
    'SELECT * FROM read_xlsx(' ~ @args.join(', ') ~ ')';
}

#| 这个连接能不能用 DuckDB 的 `read_xlsx`。
#|
#| 优先 LOAD（已经装过就不需要联网），失败再试 INSTALL + LOAD。
#| 沙箱会话不尝试联网安装，直接判定不可用。整段不抛异常：调用方据此
#| 决定走 SQL 路径还是 Raku 解码兜底。
our sub excel-available(Mu $session --> Bool) is export {
    return False if $session.sandboxed;

    my $conn = $session.conn;
    my Bool $loaded = False;
    try {
        $loaded = $conn.query(
            "SELECT coalesce(bool_and(loaded), false) AS ok "
            ~ "FROM duckdb_extensions() WHERE extension_name = 'excel'"
        ).value.Bool;
        CATCH { default { $loaded = False } }
    }
    return True if $loaded;

    try {
        $conn.execute('LOAD excel');
        return True;
        CATCH { default { } }
    }

    # Windows 的 mingw 构建在官方仓库里没有 excel 扩展，INSTALL 会 404；
    # 这里只是"再试一次"，失败后安静交给 Raku 解码兜底。
    try {
        $conn.execute('INSTALL excel');
        $conn.execute('LOAD excel');
        return True;
        CATCH { default { } }
    }
    False;
}
