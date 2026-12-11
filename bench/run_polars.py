# Polars 分支：TPC-DS 5 条查询的 Polars 原生（lazy）表达。
import time
import json
import polars as pl

DATA = r'C:\Users\Administrator\duckula\bench\data'
REP = {}

def timed(name, fn):
    t0 = time.perf_counter()
    r = fn()
    REP[name] = round(time.perf_counter() - t0, 4)
    return r

t0 = time.perf_counter()
cs = pl.scan_parquet(f'{DATA}\\catalog_sales.parquet')
it = pl.scan_parquet(f'{DATA}\\item.parquet')
dd = pl.scan_parquet(f'{DATA}\\date_dim.parquet')
REP['load_scan'] = round(time.perf_counter() - t0, 4)

# ---- Q1
def q1():
    return (cs.join(dd, left_on='cs_sold_date_sk', right_on='d_date_sk', how='inner')
              .join(it, left_on='cs_item_sk', right_on='i_item_sk', how='inner')
              .filter(pl.col('d_year').is_in([2000, 2001, 2002]))
              .group_by(['d_year', 'i_category'])
              .agg(revenue=(pl.col('cs_sales_price') * pl.col('cs_quantity')).sum(),
                   n=pl.len(),
                   avg_price=pl.col('cs_sales_price').mean())
              .sort('revenue', descending=True)
              .collect())
q1r = timed('Q1 单表过滤+分组聚合', q1)

# ---- Q2
def q2():
    return (cs.join(it, left_on='cs_item_sk', right_on='i_item_sk', how='inner')
              .join(dd.filter(pl.col('d_year') == 2001), left_on='cs_sold_date_sk', right_on='d_date_sk', how='inner')
              .group_by('i_category')
              .agg(orders=pl.col('cs_order_number').n_unique(), total=pl.col('cs_sales_price').sum())
              .filter(pl.col('total') > 100000)
              .sort('total', descending=True)
              .collect())
q2r = timed('Q2 多表join+分组+HAVING', q2)

# ---- Q3
def q3():
    return (cs.sort(['cs_order_number', 'cs_sales_price'], descending=[False, True])
              .with_columns(rn=pl.int_range(pl.len()).over('cs_order_number') + 1,
                            prev_price=pl.col('cs_sales_price').shift(1).over('cs_order_number'))
              .filter(pl.col('rn') <= 3)
              .select(['cs_order_number', 'cs_item_sk', 'cs_sales_price', 'prev_price'])
              .collect())
q3r = timed('Q3 窗口函数', q3)

# ---- Q4
def q4():
    sel = it.filter(pl.col('i_category') == 'Children').select('i_item_sk')
    m = cs.join(sel, left_on='cs_item_sk', right_on='i_item_sk', how='semi')
    return m.select(n=pl.len(), total=pl.col('cs_sales_price').sum()).collect()
q4r = timed('Q4 半连接', q4)

# ---- Q5
def q5():
    return (cs.sort(['cs_sales_price', 'cs_order_number'], descending=[True, False])
              .select(['cs_order_number', 'cs_item_sk', 'cs_sales_price'])
              .head(100)
              .collect())
q5r = timed('Q5 全表排序TopN', q5)

print(json.dumps(REP, ensure_ascii=False, indent=1))
for name, r in (('Q1', q1r), ('Q2', q2r), ('Q3', q3r), ('Q4', q4r), ('Q5', q5r)):
    print(name, 'rows:', r.height)
