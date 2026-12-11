# 用 DuckDB 自带的 TPC-DS 扩展生成 scale 0.05 的核心表，
# 落成 Parquet 供三方共用（谁都不许直接读对方的缓存）。
# scale 0.05 原生只有 ~7 万行事实表，太轻——这里把事实表
# CROSS JOIN 一个 1..40 的序号再落盘，放大到 ~290 万行，
# 维度表保持原样。三方读的是同一批 Parquet。
import duckdb

SCALE = 0.05
REPEAT = 40
OUT = r'C:\Users\Administrator\duckula\bench\data'

con = duckdb.connect()
con.execute("INSTALL tpcds; LOAD tpcds;")
con.execute(f"CALL dsdgen(sf = {SCALE});")

con.execute(f"""
    COPY (
        SELECT s.*, (i % 40) AS rep_bucket
        FROM catalog_sales s, (SELECT * FROM range(40) t(i)) r
    ) TO '{OUT}\\catalog_sales.parquet' (FORMAT PARQUET);
    COPY (
        SELECT s.*, (i % 40) AS rep_bucket
        FROM store_sales s, (SELECT * FROM range(40) t(i)) r
    ) TO '{OUT}\\store_sales.parquet' (FORMAT PARQUET);
    COPY (SELECT * FROM item)     TO '{OUT}\\item.parquet'     (FORMAT PARQUET);
    COPY (SELECT * FROM date_dim) TO '{OUT}\\date_dim.parquet' (FORMAT PARQUET);
    COPY (SELECT * FROM customer) TO '{OUT}\\customer.parquet' (FORMAT PARQUET);
""")

for t in ('catalog_sales', 'store_sales', 'item', 'date_dim', 'customer'):
    n = con.execute(f"SELECT COUNT(*) FROM read_parquet('{OUT}\\{t}.parquet')").fetchone()[0]
    print(f'{t}: {n} rows')
print('done')
