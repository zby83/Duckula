#| Raku 原生集合语法糖（可选层）：`∈` / `∉` 之于 `Expr`，`∪` / `⊎` / `∩` / `∖`
#| 之于 `Frame`。只有 `use Duckula::SetOps` 时才导出这些算子，核心 API 不受影响。
#|
#| 语义约定（与 Raku 自身的 Set/Bag 算子对齐）：
#|   ∈  成员测试，RHS 是 List/Set/Bag/Range → `IN (...)`；RHS 是 Series → 子查询
#|   ∉  取反，但按 pandas 的 `~isin` 语义：NULL 行不因为 SQL 的三值逻辑被吞掉
#|   ∪  Set union（去重）      → SQL `UNION`
#|   ⊎  Bag union（保留重复）  → SQL `UNION ALL`
#|   ∩  Set intersection       → SQL `INTERSECT`
#|   ∖  Set difference         → SQL `EXCEPT`
#|   ⊍  对称差                → `(A ∖ B) ∪ (B ∖ A)`
#|
#| 表侧的四个算子是**集合语义**：会去重、且不保证行序（SQL 不保证）；要保留
#| 重复与输入顺序请用 `⊎`（等价 `concat`）。两边的列名集合必须一致，顺序由
#| 左表决定，类型交给 DuckDB 隐式转换（不静默改列名）。
unit module Duckula::SetOps;

use Duckula::Expr;
use Duckula::SQL;
use Duckula::Frame;
use Duckula::Series;

#| 把各种 Raku 集合/序列摊平成值列表（Set/Bag 取 keys）。
sub flatten-values($vals --> List) {
    given $vals {
        when SetHash | Set | BagHash | Bag | MixHash | Mix { .keys.List }
        when Iterable { .List }
        default { ($vals,) }
    }
}

#| pandas `isin` 语义的成员表达式：
#|   - 非 NULL 值走 `coalesce(x IN (...), false)`（NULL 行在这里得 false）
#|   - RHS 里出现 NULL 时额外 `OR x IS NULL`（pandas 认为 NULL 匹配 NULL）
#| 这样结果永远是 TRUE/FALSE，`∉` 直接 `NOT (...)` 就与 `~isin` 一致。
sub membership-sql(Duckula::Expr:D $e, @vals --> Str) {
    my @nn = @vals.grep(*.defined).List;
    my Bool $has-null = @vals.elems != @nn.elems;
    my Str $lhs = '(' ~ $e.render ~ ')';
    my Str $in = @nn.elems
        ?? 'coalesce(' ~ $lhs ~ ' IN (' ~ @nn.map({ sql-literal($_) }).join(', ') ~ '), false)'
        !! 'false';
    $has-null ?? '(' ~ $in ~ ' OR ' ~ $lhs ~ ' IS NULL)' !! $in;
}

#| 为什么按 RHS 的具体类型拆成这么多 multi：Raku 核心的 `∈` 已有
#| `(Any, Iterable)` / `(Any, QuantHash)` 等候选，而 Rakudo 的 multi 派发
#| **不认为 role 之间更具体**（`Positional` 与 `Iterable` 会被判为同等具体），
#| 所以只写 `(Expr, Positional)` 会在 `col('x') ∈ (1..3)` 上 X::Multi::Ambiguous。
#| 拆到具体类（Range/List/Array/Seq/Set/...）后，每个候选都在第二个参数上
#| 比核心的 role 候选更具体，派发稳定。
sub membership-expr(Duckula::Expr:D $e, $vals, Bool:D $negate --> Duckula::Expr) {
    my Str $sql = membership-sql($e, flatten-values($vals));
    Duckula::Expr.new(
        sql     => $negate ?? 'NOT (' ~ $sql ~ ')' !! $sql,
        columns => $e.columns,
    );
}

multi sub infix:<∈>(Duckula::Expr:D $e, Range:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, List:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Array:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Seq:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Set:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, SetHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Bag:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, BagHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Mix:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, MixHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Map:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }
multi sub infix:<∈>(Duckula::Expr:D $e, Any:D $v --> Duckula::Expr) is export { membership-expr($e, $v, False) }

multi sub infix:<∉>(Duckula::Expr:D $e, Range:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, List:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Array:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Seq:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Set:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, SetHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Bag:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, BagHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Mix:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, MixHash:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Map:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }
multi sub infix:<∉>(Duckula::Expr:D $e, Any:D $v --> Duckula::Expr) is export { membership-expr($e, $v, True) }

#| Series 当 RHS：`col('id') ∈ $orders.column('id')` → `IN (SELECT ...)`。
sub series-subquery(Duckula::Series:D $s, Str:D $alias --> Str) {
    my $f = $s.frame;
    die Duckula::X::Frame.new(
        reason => 'setops: this Series has no source Frame; materialize it first'
    ) unless $f.defined;
    'SELECT ' ~ quote-ident($s.name) ~ ' FROM (' ~ $f.relation-sql ~ ') AS ' ~ $alias;
}

#| 子查询里有没有 NULL：有的话，外层 NULL 在 pandas 语义下也算"命中"。
sub series-null-exists(Duckula::Series:D $s --> Str) {
    my $f = $s.frame;
    die Duckula::X::Frame.new(
        reason => 'setops: this Series has no source Frame; materialize it first'
    ) unless $f.defined;
    'EXISTS (SELECT 1 FROM (' ~ $f.relation-sql ~ ') AS __duckula_set_null WHERE '
    ~ quote-ident($s.name) ~ ' IS NULL)';
}

multi sub infix:<∈>(Duckula::Expr:D $e, Duckula::Series:D $s --> Duckula::Expr) is export {
    my Str $lhs = '(' ~ $e.render ~ ')';
    Duckula::Expr.new(
        sql     => '(' ~ $lhs ~ ' IS NULL AND ' ~ series-null-exists($s) ~ ') OR coalesce('
                 ~ $lhs ~ ' IN (' ~ series-subquery($s, '__duckula_set') ~ '), false)',
        columns => $e.columns,
    );
}

multi sub infix:<∉>(Duckula::Expr:D $e, Duckula::Series:D $s --> Duckula::Expr) is export {
    my Str $lhs = '(' ~ $e.render ~ ')';
    Duckula::Expr.new(
        sql     => 'NOT ((' ~ $lhs ~ ' IS NULL AND ' ~ series-null-exists($s) ~ ') OR coalesce('
                 ~ $lhs ~ ' IN (' ~ series-subquery($s, '__duckula_set') ~ '), false))',
        columns => $e.columns,
    );
}

#| 两个 Frame 的列名集合必须一致；顺序按左表，类型交给 DuckDB。
sub frame-setop(Duckula::Frame:D $a, Duckula::Frame:D $b, Str:D $op --> Duckula::Frame) {
    die Duckula::X::Frame.new(
        reason => "setops: both frames must belong to the same session ($op)"
    ) unless $a.session === $b.session;

    my @an = $a.names.List;
    my @bn = $b.names.List;
    die Duckula::X::Frame.new(
        reason => "$op needs the same column set; left = [{@an.join(', ')}], right = [{@bn.join(', ')}]"
    ) unless @an.Set eqv @bn.Set;

    my Str $left  = 'SELECT ' ~ @an.map({ quote-ident($_) }).join(', ')
                  ~ ' FROM (' ~ $a.relation-sql ~ ') AS __duckula_set';
    my Str $right = 'SELECT ' ~ @an.map({ quote-ident($_) }).join(', ')
                  ~ ' FROM (' ~ $b.relation-sql ~ ') AS __duckula_set';
    $a.session.sql($left ~ ' ' ~ $op ~ ' ' ~ $right);
}

multi sub infix:<∪>(Duckula::Frame:D $a, Duckula::Frame:D $b --> Duckula::Frame) is export {
    frame-setop($a, $b, 'UNION');
}

multi sub infix:<⊎>(Duckula::Frame:D $a, Duckula::Frame:D $b --> Duckula::Frame) is export {
    frame-setop($a, $b, 'UNION ALL');
}

multi sub infix:<∩>(Duckula::Frame:D $a, Duckula::Frame:D $b --> Duckula::Frame) is export {
    frame-setop($a, $b, 'INTERSECT');
}

multi sub infix:<∖>(Duckula::Frame:D $a, Duckula::Frame:D $b --> Duckula::Frame) is export {
    frame-setop($a, $b, 'EXCEPT');
}

multi sub infix:<⊍>(Duckula::Frame:D $a, Duckula::Frame:D $b --> Duckula::Frame) is export {
    frame-setop($a, $b, 'EXCEPT') ∪ frame-setop($b, $a, 'EXCEPT');
}
