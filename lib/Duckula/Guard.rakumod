use v6.d;
use Duckula::SQL;
use Duckula::X::Guard;

#| 查询网关：SQL 送进 DuckDB 之前的最后一道检查。
#|
#| 三层防线的落点（ARCHITECTURE.md §9.5）：
#|   L1 值 -> 参数绑定（由调用方保证，这里校验 ? 的个数与参数个数一致）
#|   L2 标识符 -> quote-ident（在 Duckula::SQL）
#|   L3 整条 SQL -> 本模块：单语句 / 只读 / 无外部访问
unit module Duckula::Guard;

#| 校验一条即将执行的 SQL。
#|
#|   $params       期望绑定的参数个数（位置参数 ? 的个数）
#|   :$strict      是否强制只读语义，默认 True
#|   :$allow-multi 是否允许多语句，默认 False
our sub check-sql(
    Str:D $sql,
    Int :$params = 0,
    Bool :$strict = True,
    Bool :$allow-multi = False,
    --> Nil
) is export {
    my Bool $has-content = so $sql.trim.chars;
    die Duckula::X::Guard.new(reason => 'empty SQL statement')
        unless $has-content;

    my Int $stmts = statement-count($sql);
    if !$allow-multi && $stmts > 1 {
        die Duckula::X::Guard.new(
            reason => "multiple statements are not allowed (found $stmts); "
                    ~ "split them and call again"
        );
    }

    if $strict && !is-readonly-sql($sql) {
        die Duckula::X::Guard.new(
            reason => 'statement is not read-only; pass :!strict or use a write API'
        );
    }

    my Int $found = placeholder-count($sql);
    if $found != $params {
        die Duckula::X::Guard.new(
            reason => "placeholder mismatch: SQL has $found '?' but $params "
                    ~ 'parameter(s) were bound; pass values as bind parameters '
                    ~ 'instead of interpolating them into the SQL text'
        );
    }
}

#| 给连接打开沙箱。切断 DuckDB 的文件读写、网络访问与扩展安装：
#|   read_csv('/etc/passwd') / COPY ... TO / ATTACH 'http://...' / INSTALL ...
our sub apply-sandbox($conn, Bool :$allow-external = False --> Nil) is export {
    return if $allow-external;
    $conn.execute('SET enable_external_access=false');
}
