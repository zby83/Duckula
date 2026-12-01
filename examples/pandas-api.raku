use v6.d;
use Duckula;
use Duckula::Expr;
use Duckula::SetOps;   # 为了 col('city') ∈ (...) 这种写法；也可用 filter('city in (?,?)', ...)

# pandas 风格 API 示例
#
#   raku -Ilib examples/pandas-api.raku
#
# 每一节都标出等价的 pandas 写法。数据用 SQL VALUES 现造，不需要外部文件；
# 想换成真文件就用 $d.read-csv / read-parquet / read-excel，算子完全一样。

my $d = duckula;

my $orders = $d.sql(q{
    select * from (values
        (1, 'ann', 'BJ', 'book', 120.0, DATE '2026-01-03'),
        (2, 'bob', 'SH', 'pen',   20.0, DATE '2026-01-03'),
        (3, 'ann', 'BJ', 'book',  80.0, DATE '2026-01-04'),
        (4, 'cy',  'SZ', 'bag',  300.0, DATE '2026-01-04'),
        (5, 'bob', 'SH', 'book', 150.0, DATE '2026-01-05'),
        (6, 'dan', 'BJ', 'pen',   10.0, DATE '2026-01-05')
    ) t(id, customer, city, item, amount, day)
});

# ---------------------------------------------------------------------------
# 1. 概览：df.head() / df.shape / df.dtypes / df.describe()
# ---------------------------------------------------------------------------
say '1. 形状与列：', $orders.shape, '  ', $orders.names.join(', ');
say '   类型：', $orders.dtypes.map({ .key ~ '=' ~ .value.Str }).join('  ');
say '   前 2 行：', $orders.head(2).rows;
say '   amount 的统计：', $orders.describe.rows;
say '';

# ---------------------------------------------------------------------------
# 2. 选列 / 丢列 / 改名：df[['id','item']] / df.drop(columns=...) / df.rename(...)
# ---------------------------------------------------------------------------
say '2a. select：', $orders.select('id', 'item', 'amount').names;
say '2b. drop：  ', $orders.drop('customer').names;
say '2c. rename：', $orders.rename('amount' => 'price').names;
say '';

# ---------------------------------------------------------------------------
# 3. 过滤 + 新增列 + 排序
#    pandas: df[(df.amount > 100) & df.city.isin(['BJ','SH'])]
#              .assign(total=lambda d: d.amount * 1.1)
#              .sort_values('total', ascending=False)
# ---------------------------------------------------------------------------
my $hot = $orders
    .filter((col('amount') > 100) & (col('city') ∈ ('BJ', 'SH')))
    .with-column((col('amount') * 1.1).alias('total'))
    .select('id', 'city', 'item', 'amount', 'total')
    .sort-values('total', :desc);

say '3. 过滤 + 新增列 + 排序：';
say '   ' ~ $hot.names.join(' | ');
for $hot.rows -> $r { say '   ' ~ $r.map(*.Str).join(' | ') }
say '';

# ---------------------------------------------------------------------------
# 4. 分组聚合：df.groupby('city').agg(total=('amount','sum'), n=('id','size'))
# ---------------------------------------------------------------------------
my $by-city = $orders
    .group-by('city')
    .agg(col('amount').sum.alias('total'), len().alias('n'), col('amount').mean.alias('avg'))
    .sort-values('total', :desc);

say '4. 按城市汇总：';
say '   ' ~ $by-city.names.join(' | ');
for $by-city.rows -> $r { say '   ' ~ $r.map(*.Str).join(' | ') }
say '';

# 计数：df['item'].value_counts()
say '5. item 计数：', $orders.value-counts('item').rows;
say '';

# ---------------------------------------------------------------------------
# 6. 连接：df.merge(customers, on='customer', how='left')
# ---------------------------------------------------------------------------
my $customers = $d.sql(q{
    select * from (values
        ('ann', 'VIP'),
        ('bob', 'normal'),
        ('cy',  'VIP')
    ) t(customer, level)
});

my $joined = $orders.join($customers, on => 'customer', :how<left>);
say '6. left join 后的列：', $joined.names.join(', ');
say '   dan 没有客户等级（NULL）：', $joined.filter(col('level').is-null).select('customer').rows;
say '';

# ---------------------------------------------------------------------------
# 7. 缺失值：df.fillna(0) / df.dropna()
# ---------------------------------------------------------------------------
my $sparse = $d.sql(q{
    select * from (values
        (1, 10.0),
        (2, CAST(NULL AS DOUBLE)),
        (3, 30.0)
    ) t(id, v)
});

say '7a. fill-nulls 后：', $sparse.fill-nulls('v', value => 0).rows;
say '7b. drop-nulls 后：', $sparse.drop-nulls.rows;
say '';

# ---------------------------------------------------------------------------
# 8. 写出与读回：df.to_csv(...) / pd.read_csv(...)
# ---------------------------------------------------------------------------
my $tmp = $*TMPDIR.add("duckula-pandas-example-{$*PID}.csv");
$orders.to-csv($tmp.Str);
my $back = $d.read-csv($tmp.Str);
say '8. CSV 往返：', $back.shape, ' 行数一致：', $back.elems == $orders.elems;
$tmp.unlink if $tmp.e;

say '完成：pandas 风格示例。';
