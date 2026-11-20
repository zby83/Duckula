use v6.d;
use Duckula::SQL;

#| 聚合函数名 → 自动命名用的后缀。
#| `avg` 的后缀是 `mean`，这样 `col('amount').sum` 叫 `amount_sum`、
#| `.mean` 叫 `amount_mean`，和 Series 的方法名一致。
#|
#| 必须声明在 `class Duckula::Expr` **之前**：方法体里引用一个文件后面才
#| 声明的 lexical 常量，会让 Raku 的 resolver 内部崩掉
#| （`Use of Nil in string context` + `Cannot unbox a type object (Nil) to a str`），
#| 而不是给个正常的 "undeclared" 报错。同 §8.4 里记的前向引用坑。
my constant %AGG-SUFFIX = (
    sum   => 'sum',
    avg   => 'mean',
    min   => 'min',
    max   => 'max',
    count => 'count',
);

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

    #| 给表达式起别名，供 `with-column` / `select` 使用。
    method alias(Str:D $name --> Duckula::Expr) {
        Duckula::Expr.new(
            sql          => $!sql,
            columns      => $!columns,
            as           => $name,
            label        => $!label,
            is-aggregate => $!is-aggregate,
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
        my $base = $!label;
        Duckula::Expr.new(
            sql          => $fn ~ '(' ~ $!sql ~ ')',
            columns      => $!columns,
            label        => $base.defined ?? "{$base}_{%AGG-SUFFIX{$fn}}" !! Str,
            is-aggregate => True,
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
    Duckula::Expr.new(sql => 'count(*)', label => 'len', is-aggregate => True);
}

my sub coerce($v --> Duckula::Expr) {
    $v ~~ Duckula::Expr ?? $v !! Duckula::Expr.new(sql => sql-literal($v));
}

my sub binop(Str:D $op, $a, $b --> Duckula::Expr) {
    my Duckula::Expr $l = coerce($a);
    my Duckula::Expr $r = coerce($b);
    Duckula::Expr.new(
        sql          => '(' ~ $l.sql ~ ' ' ~ $op ~ ' ' ~ $r.sql ~ ')',
        columns      => $l.columns ∪ $r.columns,
        is-aggregate => $l.is-aggregate || $r.is-aggregate,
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
