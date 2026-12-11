# pandas 分支：TPC-DS 5 条查询的 pandas 原生表达。
# 数据：Parquet -> pandas DataFrame（物化进内存，等同 pandas 用户常规用法）。
import time
import json
import pandas as pd
import pyarrow.parquet as pq

DATA = r'C:\Users\Administrator\duckula\bench\data'
REP = {}

def timed(name, fn):
    t0 = time.perf_counter()
    r = fn()
    REP[name] = round(time.perf_counter() - t0, 4)
    return r

t0 = time.perf_counter()
cs = pq.read_table(f'{DATA}\\catalog_sales.parquet').to_pandas()
it = pq.read_table(f'{DATA}\\item.parquet').to_pandas()
dd = pq.read_table(f'{DATA}\\date_dim.parquet').to_pandas()
# TPC-DS 的价格列是 DECIMAL -> decimal.Decimal 对象数组，pandas 无法做算术；
# 转 float64 是 pandas 用户处理 DECIMAL 数据的真实前置成本，计入 load 时间。
for c in ('cs_sales_price', 'cs_quantity', 'cs_wholesale_cost', 'cs_list_price', 'cs_coupon_amt', 'cs_net_paid'):
    if c in cs.columns and cs[c].map(type).eq(__import__('decimal').Decimal).any():
        cs[c] = cs[c].astype('float64')
REP['load_parquet'] = round(time.perf_counter() - t0, 4)
print('loaded', cs.shape, it.shape, dd.shape, flush=True)

# ---- Q1: filter(年份) -> join item -> groupby(2) 3 aggs -> sort desc
def q1():
    dd_f = dd[dd['d_year'].isin([2000, 2001, 2002])]
    m = cs.merge(dd_f, left_on='cs_sold_date_sk', right_on='d_date_sk', how='inner')
    m = m.merge(it, left_on='cs_item_sk', right_on='i_item_sk', how='inner')
    rev = (m['cs_sales_price'] * m['cs_quantity'])
    g = m.assign(_rev=rev).groupby(['d_year', 'i_category']).agg(
        revenue=('_rev', 'sum'), n=('_rev', 'size'), avg_price=('cs_sales_price', 'mean'))
    g = g.reset_index().sort_values('revenue', ascending=False)
    return g[['d_year', 'i_category', 'revenue', 'n', 'avg_price']]
q1r = timed('Q1 单表过滤+分组聚合', q1)

# ---- Q2: join x2 -> groupby(1): nunique + sum -> having -> sort
def q2():
    m = cs.merge(it, left_on='cs_item_sk', right_on='i_item_sk', how='inner')
    m = m.merge(dd[dd['d_year'] == 2001], left_on='cs_sold_date_sk', right_on='d_date_sk', how='inner')
    g = m.groupby('i_category').agg(orders=('cs_order_number', 'nunique'), total=('cs_sales_price', 'sum'))
    g = g[g['total'] > 100000].reset_index().sort_values('total', ascending=False)
    return g
q2r = timed('Q2 多表join+分组+HAVING', q2)

# ---- Q3: window: partition by order_number, row_number + lag -> filter rn<=3
def q3():
    cs_s = cs.sort_values(['cs_order_number', 'cs_sales_price'], ascending=[True, False])
    g = cs_s.groupby('cs_order_number', sort=False)
    rn = g.cumcount() + 1
    prev = g['cs_sales_price'].shift(1)
    out = pd.DataFrame({'cs_order_number': cs_s['cs_order_number'].values,
                        'cs_item_sk': cs_s['cs_item_sk'].values,
                        'cs_sales_price': cs_s['cs_sales_price'].values,
                        'rn': rn.values, 'prev_price': prev.values})
    return out[out['rn'] <= 3][['cs_order_number', 'cs_item_sk', 'cs_sales_price', 'prev_price']]
q3r = timed('Q3 窗口函数', q3)

# ---- Q4: EXISTS -> isin
def q4():
    sel = it.loc[it['i_category'] == 'Children', 'i_item_sk']
    m = cs[cs['cs_item_sk'].isin(sel)]
    return pd.DataFrame({'n': [len(m)], 'total': [m['cs_sales_price'].sum()]})
q4r = timed('Q4 半连接', q4)

# ---- Q5: sort -> limit 100
def q5():
    o = cs.sort_values(['cs_sales_price', 'cs_order_number'], ascending=[False, True])
    return o[['cs_order_number', 'cs_item_sk', 'cs_sales_price']].head(100)
q5r = timed('Q5 全表排序TopN', q5)

print(json.dumps(REP, ensure_ascii=False, indent=1))
for name, r in (('Q1', q1r), ('Q2', q2r), ('Q3', q3r), ('Q4', q4r), ('Q5', q5r)):
    print(name, 'rows:', len(r), '| head:', r.head(2).to_dict('records'))
