use v6.d;
use Duckula;
use Duckula::Expr;
use Duckula::SetOps;

# SetOps：Raku 原生集合算子（v0.58.0 / v0.59.0，可选层）
#
#   raku -Ilib examples/setops.raku
#
# 运行时不需要外部数据文件，所有数据用 SQL VALUES 现造。

my $d = duckula;

sub dump($f, Str:D $title) {
    say "== $title";
    say '   ' ~ $f.names.join(' | ');
    for $f.rows -> $r {
        say '   ' ~ $r.map({ $_.defined ?? $_.Str !! 'NULL' }).join(' | ');
    }
    say '';
}

# ---------------------------------------------------------------------------
# 1. 表达式层：∈ / ∉
# ---------------------------------------------------------------------------
my $emp = $d.sql(q{
    select * from (values
        ('ann', 'BJ', 100),
        ('bob', 'SH', 200),
        ('cy',  CAST(NULL AS VARCHAR), 300),
        ('dan', 'SZ', 400)
    ) t(name, city, amount)
});

dump $emp.filter(col('city') ∈ ('BJ', 'SH')), '1a. ∈ 列表：只留 BJ / SH';
dump $emp.filter(col('city') ∉ ('BJ', 'SH')), '1b. ∉ 列表：SZ 与 NULL 行都保留（pandas ~isin）';

# 空集合：∈ 恒假、∉ 恒真
say '1c. ∈ () 行数 = ', $emp.filter(col('city') ∈ ()).elems;
say '1d. ∉ () 行数 = ', $emp.filter(col('city') ∉ ()).elems, '（全部 ', $emp.elems, ' 行）';
say '';

# ---------------------------------------------------------------------------
# 2. RHS 是 Series：编译成子查询，不把值搬进 Raku
# ---------------------------------------------------------------------------
my $wanted = $d.sql(q{select * from (values ('BJ'), ('SZ')) t(city)});
dump $emp.filter(col('city') ∈ $wanted.column('city')), '2. ∈ Series：子查询 IN (SELECT ...)';

# ---------------------------------------------------------------------------
# 3. NULL 的语义：列表里写 NULL，NULL 行才算“在”
# ---------------------------------------------------------------------------
my $with-null = $d.sql(q{select * from (values ('BJ'), (CAST(NULL AS VARCHAR))) t(city)});
say '3a. ∈ (BJ, NULL) 且 city 为 NULL 的行数 = ',
    $emp.filter(col('city') ∈ $with-null.column('city')).elems;
say '3b. ∉ (BJ, NULL) 且 city 为 NULL 的行数 = ',
    $emp.filter(col('city') ∉ $with-null.column('city')).elems;
say '';

# ---------------------------------------------------------------------------
# 4. 表算子：∪ / ⊎ / ∩ / ∖ / ⊍
# ---------------------------------------------------------------------------
my $spring = $d.sql(q{select * from (values ('A'), ('B'), ('C')) t(city)});
my $autumn = $d.sql(q{select * from (values ('B'), ('C'), ('D')) t(city)});

dump $spring ∪ $autumn,  '4a. ∪ 并集（去重）';
dump $spring ⊎ $autumn,  '4b. ⊎ bag 并集（保留重复）';
dump $spring ∩ $autumn,  '4c. ∩ 交集';
dump $spring ∖ $autumn,  '4d. ∖ 差集（左减右）';
dump $spring ⊍ $autumn,  '4e. ⊍ 对称差';

# ---------------------------------------------------------------------------
# 5. 表级包含判断：⊆ / ⊂ / ⊇ / ⊃，返回 Bool
# ---------------------------------------------------------------------------
my $big = $spring ∪ $autumn;
say '5a. spring ⊆ big  = ', $spring ⊆ $big;
say '5b. spring ⊂ big  = ', $spring ⊂ $big;
say '5c. big ⊇ spring  = ', $big ⊇ $spring;
say '5d. big ⊂ spring  = ', $big ⊂ $spring;
say '5e. spring ⊆ spring（相等）= ', $spring ⊆ $spring;
say '5f. spring ⊂ spring（相等时真包含为假）= ', $spring ⊂ $spring;
say '5g. 空表 ⊆ spring = ', $spring.head(0) ⊆ $spring;
say '5h. 空表 ⊂ spring = ', $spring.head(0) ⊂ $spring;
say '';

# 包含判断同样是集合语义：重复行、NULL 行都不影响结果
my $dup = $d.sql(q{select * from (values ('A'), ('A')) t(city)});
my $only-a = $d.sql(q{select * from (values ('A')) t(city)});
say '5i. 重复行 {A,A} ⊆ {A} = ', $dup ⊆ $only-a;
say '5j. 重复行 {A,A} ⊂ {A} = ', $dup ⊂ $only-a, '（去重后相等，真包含为假）';

say '完成：SetOps 示例。';
