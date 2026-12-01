use v6.d;
use Duckula;
use Duckula::Expr;

# Polars 风格 API 示例（惰性计划 + collect）
#
#   raku -Ilib examples/polars-api.raku
#
# 关键差别：Polars 的 LazyFrame 是"先搭计划、collect 才执行"；
# Duckula 的 $df.lazy 同理 —— filter/select/with-columns/group-by 都只拼 SQL，
# 直到 collect（或 rows / elems / 写出）才真正跑一次。

my $d = duckula;

my $sales = $d.sql(q{
    select * from (values
        ('north', 'book', 2, 30.0, DATE '2026-02-01'),
        ('north', 'pen',  5,  4.0, DATE '2026-02-01'),
        ('south', 'book', 1, 30.0, DATE '2026-02-02'),
        ('south', 'bag',  3, 50.0, DATE '2026-02-02'),
        ('north', 'book', 4, 25.0, DATE '2026-02-03'),
        ('east',  'pen', 10,  3.5, DATE '2026-02-03')
    ) t(region, product, qty, price, day)
});

# ---------------------------------------------------------------------------
# 1. 搭计划：df.lazy().filter(...).with_columns(...).group_by(...).agg(...)
# ---------------------------------------------------------------------------
my $plan = $sales.lazy
    .filter(col('qty') >= 2)
    .with-columns((col('qty') * col('price')).alias('revenue'))
    .group-by('region', 'product')
    .agg(col('revenue').sum.alias('revenue'), len().alias('orders'))
    .sort-values('revenue', :desc)
    .head(5);

# explain 只打印 SQL，不执行（Polars: lf.explain()）
say '1. 惰性计划（还没有执行）：';
say $plan.explain;
say '';

# collect 才执行（Polars: lf.collect()）
my $out = $plan.collect;
say '2. collect 结果：';
say '   ' ~ $out.names.join(' | ');
for $out.rows -> $r { say '   ' ~ $r.map({ $_.defined ?? $_.Str !! 'NULL' }).join(' | ') }
say '';

# ---------------------------------------------------------------------------
# 2. select / with_columns / drop 在惰性帧上同样惰性
#    Polars: lf.select(pl.col('region'), (pl.col('qty')*pl.col('price')).alias('rev'))
# ---------------------------------------------------------------------------
my $projected = $sales.lazy
    .select('region', 'product', 'qty', 'price')
    .with-columns((col('qty') * col('price')).alias('revenue'))
    .drop('price');

say '3. 惰性投影后的列：', $projected.names.join(', ');
say '   同样是 collect 才出数：', $projected.head(2).collect.rows;
say '';

# ---------------------------------------------------------------------------
# 3. 立即执行 vs 惰性：eager 的 filter 立刻产生结果集，
#    但 Duckula 的 Frame 本身也是"关系 + SQL"，真正取数在 rows/elems。
#    Polars: df.filter(...) 立即；lf.filter(...) 惰性。
# ---------------------------------------------------------------------------
say '4a. eager filter 行数：', $sales.filter(col('qty') >= 3).elems;
say '4b. lazy  filter 行数：', $sales.lazy.filter(col('qty') >= 3).elems, '（elems 是物化点）';
say '';

# ---------------------------------------------------------------------------
# 4. 惰性帧上的 schema / names（不执行查询）
# ---------------------------------------------------------------------------
say '5. 惰性 schema：', $sales.lazy.schema.map({ .key ~ '=' ~ .value.Str }).join('  ');
say '';

# ---------------------------------------------------------------------------
# 5. 直接对惰性帧写 SQL（from self），Polars 对应 SQLContext
# ---------------------------------------------------------------------------
my $via-sql = $sales.lazy
    .sql('select region, sum(qty) as qty from self group by region order by qty desc')
    .collect;

say '6. LazyFrame.sql 之后：';
for $via-sql.rows -> $r { say '   ' ~ $r.map(*.Str).join(' | ') }
say '';

say '完成：Polars 风格示例。';
