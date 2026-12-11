#!/usr/bin/env raku
# Duckula 分支：TPC-DS 5 条查询的 Duckula 表达。
# 三种写法各按其定位用：
#   eager  —— Frame API（read-parquet 物化后走算子）
#   lazy   —— LazyFrame（scan-parquet 惰性 + collect）
#   sql    —— 直写 SQL（对照组，体现"SQL 入口"的定位）
use Duckula;
use Duckula::Expr;
use Duckula::SetOps;
use Duckula::SQL;
use JSON::Fast;

my $DATA = 'C:\Users\Administrator\duckula\bench\data';
my %REP;

sub timed(Str $name, &fn) {
    my $t0 = now;
    my $r = fn();
    %REP{$name} = round((now - $t0) * 1000) / 1000;
    $r;
}

my $d = duckula;

my $t0 = now;
my $cs = $d.read-parquet("$DATA\\catalog_sales.parquet");
my $it = $d.read-parquet("$DATA\\item.parquet");
my $dd = $d.read-parquet("$DATA\\date_dim.parquet");
%REP<load_parquet> = round((now - $t0) * 1000) / 1000;
say "loaded {$cs.shape}";
$*OUT.put: to-json(%REP);

# ---- Q1: eager Frame 算子
my $q1r = timed('Q1 单表过滤+分组聚合', {
    my $m = $cs.join($dd, on => 'cs_sold_date_sk' => 'd_date_sk', :how<inner>)
               .join($it, on => 'cs_item_sk' => 'i_item_sk', :how<inner>)
               .filter(col('d_year') ∈ (2000, 2001, 2002));
    $m.group-by('d_year', 'i_category')
      .agg((col('cs_sales_price') * col('cs_quantity')).sum.alias('revenue'),
           len().alias('n'),
           col('cs_sales_price').mean.alias('avg_price'))
      .sort-values('revenue', :desc);
});

# ---- Q1-lazy: 同一查询走 LazyFrame
my $q1l = timed('Q1 lazy(LazyFrame)', {
    my $lcs = $d.scan-parquet("$DATA\\catalog_sales.parquet");
    my $ldd = $d.scan-parquet("$DATA\\date_dim.parquet");
    my $lit = $d.scan-parquet("$DATA\\item.parquet");
    $lcs.join($ldd, on => 'cs_sold_date_sk' => 'd_date_sk', :how<inner>)
        .join($lit, on => 'cs_item_sk' => 'i_item_sk', :how<inner>)
        .filter(col('d_year') ∈ (2000, 2001, 2002))
        .group-by('d_year', 'i_category')
        .agg((col('cs_sales_price') * col('cs_quantity')).sum.alias('revenue'),
             len().alias('n'),
             col('cs_sales_price').mean.alias('avg_price'))
        .sort-values('revenue', :desc)
        .collect;
});

# ---- Q2: SQL 入口（对照）。`self` = 事实表 Frame，维度表用已注册的 Parquet 视图。
my $q2r = timed('Q2 多表join+分组+HAVING(sql)', {
    $d.execute('CREATE OR REPLACE TEMP VIEW item_v AS SELECT * FROM read_parquet(' ~ sql-literal("$DATA\\item.parquet") ~ ')');
    $d.execute('CREATE OR REPLACE TEMP VIEW date_dim_v AS SELECT * FROM read_parquet(' ~ sql-literal("$DATA\\date_dim.parquet") ~ ')');
    $cs.sql(qq:to/SQL/, :unsafe);
        SELECT i_category, COUNT(DISTINCT cs_order_number) AS orders,
               SUM(cs_sales_price) AS total
        FROM self
        JOIN item_v ON cs_item_sk = i_item_sk
        JOIN date_dim_v ON cs_sold_date_sk = d_date_sk
        WHERE d_year = 2001
        GROUP BY i_category
        HAVING SUM(cs_sales_price) > 100000
        ORDER BY total DESC
    SQL
});

# ---- Q3: eager 窗口（over）
my $q3r = timed('Q3 窗口函数', {
    my $m = $cs.with-columns(
        col('cs_sales_price').rank(:method<ordinal>, :desc, 'cs_order_number').alias('rn'),
        col('cs_sales_price').shift(1, 'cs_order_number', :desc).alias('prev_price'),
    );
    $m.filter(col('rn') <= 3)
      .select('cs_order_number', 'cs_item_sk', 'cs_sales_price', 'prev_price');
});

# ---- Q4: 半连接
my $q4r = timed('Q4 半连接', {
    my $sel = $it.filter(col('i_category') == 'Children').select('i_item_sk');
    $cs.join($sel, on => 'cs_item_sk' => 'i_item_sk', :how<semi>)
       .agg(len().alias('n'), col('cs_sales_price').sum.alias('total'));
});

# ---- Q5: sort + limit
my $q5r = timed('Q5 全表排序TopN', {
    $cs.filter('cs_sales_price > ? OR cs_order_number IS NOT NULL', 0)
       .sort-values('cs_sales_price', :desc)
       .limit(100)
       .select('cs_order_number', 'cs_item_sk', 'cs_sales_price');
});

$*OUT.put: to-json(%REP);
for $q1r, $q1l, $q2r, $q3r, $q4r, $q5r -> $r {
    say $r.WHAT.perl, ' rows: ', $r.rows.elems;
}
