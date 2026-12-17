{{
    config(
        schema='bift',
        materialized='table',
        alias='gold_sales_performance_monthly',
    )
}}

SELECT
    source_schema,
    tahun,
    periode,
    distributor_id,
    cust_id,
    pcode,
    COALESCE(SUM(inv_val), 0)    AS inv_val,
    COALESCE(SUM(inv_qty), 0)    AS inv_qty,
    COALESCE(SUM(qty_carton), 0) AS qty_carton
FROM bift.silver_oa_transaction
GROUP BY
    source_schema,
    tahun,
    periode,
    distributor_id,
    cust_id, 
    pcode
