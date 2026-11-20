use v6.d;
use Duckula::SQL;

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

    #| 给表达式起别名，供 `with-column` / `select` 使用。
    method alias(Str:D $name --> Duckula::Expr) {
        Duckula::Expr.new(sql => $!sql, columns => $!columns, as => $name);
    }

    method render(--> Str) { $!sql }

    #| 聚合，供 group-by 的 agg 使用。单独用在 with-column 里会变成全表聚合。
    method sum(--> Duckula::Expr)   { self!aggregate('sum') }
    method mean(--> Duckula::Expr)  { self!aggregate('avg') }
    method min(--> Duckula::Expr)   { self!aggregate('min') }
    method max(--> Duckula::Expr)   { self!aggregate('max') }
    method count(--> Duckula::Expr) { self!aggregate('count') }

    #| 布尔取反：`col('flag').not`
    method not(--> Duckula::Expr) {
        Duckula::Expr.new(sql => "(NOT {$!sql})", columns => $!columns);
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

    method !aggregate(Str:D $fn --> Duckula::Expr) {
        # 注意别写成 "$fn({$!sql})" —— 插值会把 $fn(...) 当成函数调用。
        Duckula::Expr.new(sql => $fn ~ '(' ~ $!sql ~ ')', columns => $!columns);
    }

    method gist(--> Str) { $!sql }

    method raku(--> Str) { "col-expr({$!sql.raku})" }
}

#| 造一个列引用。列名在这里就过 quote-ident，之后怎么拼都安全。
sub col(Str:D $name --> Duckula::Expr) is export {
    Duckula::Expr.new(sql => quote-ident($name), columns => Set.new($name));
}

#| 造一个字面量表达式（给需要显式包一层的场景用）。
sub lit($value --> Duckula::Expr) is export {
    Duckula::Expr.new(sql => sql-literal($value));
}

my sub coerce($v --> Duckula::Expr) {
    $v ~~ Duckula::Expr ?? $v !! Duckula::Expr.new(sql => sql-literal($v));
}

my sub binop(Str:D $op, $a, $b --> Duckula::Expr) {
    my Duckula::Expr $l = coerce($a);
    my Duckula::Expr $r = coerce($b);
    Duckula::Expr.new(
        sql     => '(' ~ $l.sql ~ ' ' ~ $op ~ ' ' ~ $r.sql ~ ')',
        columns => $l.columns ∪ $r.columns,
    );
}

# ============================================================
# 算术
# ============================================================

multi sub infix:<+>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('+', $a, $b) }
multi sub infix:<+>(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('+', $a, $b) }
multi sub infix:<+>(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('+', $a, $b) }

multi sub infix:<->(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('-', $a, $b) }
multi sub infix:<->(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('-', $a, $b) }
multi sub infix:<->(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('-', $a, $b) }

multi sub infix:<*>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('*', $a, $b) }
multi sub infix:<*>(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('*', $a, $b) }
multi sub infix:<*>(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('*', $a, $b) }

multi sub infix:</>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('/', $a, $b) }
multi sub infix:</>(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('/', $a, $b) }
multi sub infix:</>(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('/', $a, $b) }

multi sub prefix:<->(Duckula::Expr:D $a --> Duckula::Expr) is export {
    Duckula::Expr.new(sql => "(-{$a.sql})", columns => $a.columns);
}

# ============================================================
# 比较（返回布尔表达式，喂给 filter）
# ============================================================

multi sub infix:<==>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('=', $a, $b) }
multi sub infix:<==>(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('=', $a, $b) }
multi sub infix:<==>(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('=', $a, $b) }

multi sub infix:<!=>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<>', $a, $b) }
multi sub infix:<!=>(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('<>', $a, $b) }
multi sub infix:<!=>(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<>', $a, $b) }

multi sub infix:«>»(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('>', $a, $b) }
multi sub infix:«>»(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('>', $a, $b) }
multi sub infix:«>»(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('>', $a, $b) }

multi sub infix:«<»(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<', $a, $b) }
multi sub infix:«<»(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('<', $a, $b) }
multi sub infix:«<»(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<', $a, $b) }

multi sub infix:«>=»(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('>=', $a, $b) }
multi sub infix:«>=»(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('>=', $a, $b) }
multi sub infix:«>=»(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('>=', $a, $b) }

multi sub infix:«<=»(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<=', $a, $b) }
multi sub infix:«<=»(Duckula::Expr:D $a, Any:D $b --> Duckula::Expr) is export { binop('<=', $a, $b) }
multi sub infix:«<=»(Any:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('<=', $a, $b) }

# ============================================================
# 逻辑
# ============================================================

multi sub infix:<&>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('AND', $a, $b) }
multi sub infix:<|>(Duckula::Expr:D $a, Duckula::Expr:D $b --> Duckula::Expr) is export { binop('OR', $a, $b) }

# `prefix:<!>` 不能重载（Raku 报 "Too many symbols provided for categorical of
# type prefix; needs only 1"），所以取反走方法：`col('flag').not`。
