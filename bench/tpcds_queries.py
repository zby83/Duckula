# TPC-DS 5 条查询的语义等价、各引擎原生表达。
# 查询形状选取标准：每条对应一种算子组合，pandas/Polars/Duckula 都有直接对应物。
# 所有查询输出列名统一（.alias / .name / rename），便于核对结果一致性。

# Q1: 单表 filter + groupby 多聚合（对应 TPC-DS Q3 的形状：过滤日期 + 按维度聚合营收）
Q1 = {
    'name': 'Q1 单表过滤+分组聚合',
    'shape': 'filter → group-by(2 keys) → 3 aggs → sort',
    'sql': """
        SELECT d_year, i_category, SUM(cs_sales_price * cs_quantity) AS revenue,
               COUNT(*) AS n, AVG(cs_sales_price) AS avg_price
        FROM catalog_sales JOIN item ON cs_item_sk = i_item_sk
                           JOIN date_dim ON cs_sold_date_sk = d_date_sk
        WHERE d_year IN (2000, 2001, 2002)
        GROUP BY d_year, i_category
        ORDER BY revenue DESC
    """,
    'sql_filter_only': """
        SELECT d_year, i_category, SUM(cs_sales_price * cs_quantity) AS revenue,
               COUNT(*) AS n, AVG(cs_sales_price) AS avg_price
        FROM catalog_sales
        GROUP BY d_year, i_category
        ORDER BY revenue DESC
    """,
}

# Q2: 三表 join + groupby + having（对应 TPC-DS Q6 形状）
Q2 = {
    'name': 'Q2 多表join+分组+HAVING',
    'shape': 'join(x3) → group-by(1) → agg → having → sort',
    'sql': """
        SELECT i_category, COUNT(DISTINCT cs_order_number) AS orders,
               SUM(cs_sales_price) AS total
        FROM catalog_sales
        JOIN item ON cs_item_sk = i_item_sk
        JOIN date_dim ON cs_sold_date_sk = d_date_sk
        WHERE d_year = 2001
        GROUP BY i_category
        HAVING SUM(cs_sales_price) > 100000
        ORDER BY total DESC
    """,
}

# Q3: 窗口函数（对应 TPC-DS Q51/连续增长类查询形状：按用户排序后滑动窗口）
Q3 = {
    'name': 'Q3 窗口函数（分区内 row_number + lag）',
    'shape': 'partition-by window: row_number + lag + filter',
    'sql': """
        WITH ranked AS (
            SELECT cs_order_number, cs_item_sk, cs_sales_price,
                   ROW_NUMBER() OVER (PARTITION BY cs_order_number ORDER BY cs_sales_price DESC) AS rn,
                   LAG(cs_sales_price) OVER (PARTITION BY cs_order_number ORDER BY cs_sales_price DESC) AS prev_price
            FROM catalog_sales
        )
        SELECT cs_order_number, cs_item_sk, cs_sales_price, prev_price
        FROM ranked WHERE rn <= 3
    """,
    'expr_only': None,
}

# Q4: 半连接（对应 TPC-DS Q9 存在性判断形状：in/exist 子查询）
Q4 = {
    'name': 'Q4 半连接（EXISTS 子查询）',
    'shape': 'filter by EXISTS subquery',
    'sql': """
        SELECT COUNT(*) AS n, SUM(cs_sales_price) AS total
        FROM catalog_sales
        WHERE EXISTS (SELECT 1 FROM item
                      WHERE i_item_sk = cs_item_sk AND i_category = 'Children')
    """,
}

# Q5: TopN 排序（对应 TPC-DS Q78/排序 limit 形状）
Q5 = {
    'name': 'Q5 全表排序 TopN',
    'shape': 'sort → limit',
    'sql': """
        SELECT cs_order_number, cs_item_sk, cs_sales_price
        FROM catalog_sales
        ORDER BY cs_sales_price DESC, cs_order_number
        LIMIT 100
    """,
}
