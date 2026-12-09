{{ config(materialized='table') }}

-- silver_sales_performance_parent (weekly, grain: channel x year x period x week x pg_id x
-- distributor) + forecast vintages M+1..M+4 from gold_forecast_plan_upload (monthly).
--
-- The forecast is pivoted to one row per (year, period, pg_id, distributor_id) BEFORE the
-- join, so the join cannot fan out and no outer GROUP BY over ~56 columns is needed.
-- Previously the join was on parent_id: gold_forecast_plan_upload is at pg_id grain, so every
-- product group of a parent received the WHOLE parent's forecast (inflated by the number of
-- pg_id under that parent). Joining on pg_id attaches each product group's own forecast.
with forecast as (
  select year, period, pg_id, distributor_id,
         sum(case when lead_months = 1 then salfo     else 0 end) as salfo1,
         sum(case when lead_months = 2 then salfo     else 0 end) as salfo2,
         sum(case when lead_months = 3 then salfo     else 0 end) as salfo3,
         sum(case when lead_months = 4 then salfo     else 0 end) as salfo4,
         sum(case when lead_months = 1 then fdos_plan else 0 end) as fdos1,
         sum(case when lead_months = 2 then fdos_plan else 0 end) as fdos2,
         sum(case when lead_months = 3 then fdos_plan else 0 end) as fdos3,
         sum(case when lead_months = 4 then fdos_plan else 0 end) as fdos4
  from {{ ref('gold_forecast_plan_upload') }}
  where lead_months between 1 and 4
    and distributor_id is not null   -- fdis rows carry no distributor; they never matched
  group by year, period, pg_id, distributor_id
)

select s.channel, s.year, s.period, s.periodname, s.week,
       s.nsm_id, s.nsm_name, s.grsm_id, s.grsm_name, s.rsm_id, s.rsm_name, s.ss_id, s.ss_name,
       s.sbu_id, s.sbu_name, s.brand_id, s.brand_name, s.subbrand_id, s.subbrand_name,
       s.parent_id, s.parent_name, s.flag_sku, s.distributor_id, s.distributor_name,
       s.target_qty, s.target_value, s.salfo_qty, s.salfo_value, s.stm_qty, s.stm_value,
       s.stock_ibn, s.stock_ibn_value,
       s.fdos_update, s.fdos_value, s.sta_qty, s.sta_value, s.stock_qty, s.stock_value,
       s.avg_5w_qty, s.avg_5w_value, s.avg_13w_qty, s.avg_13w_value,
       s.avg_5w_sta_qty, s.avg_5w_sta_value,
       s.flag, s.pg_id, s.flag_direct, s.git_qty, s.git_value, s.is_divisi_match,
       s.sta_sl_fdos_qty, s.sta_sl_fdos_value,
       -- Same 0-when-missing behaviour as the old `sum(case ... else 0 end)` after a left join.
       coalesce(f.salfo1, 0) as salfo1, coalesce(f.salfo2, 0) as salfo2,
       coalesce(f.salfo3, 0) as salfo3, coalesce(f.salfo4, 0) as salfo4,
       coalesce(f.fdos1, 0)  as fdos1,  coalesce(f.fdos2, 0)  as fdos2,
       coalesce(f.fdos3, 0)  as fdos3,  coalesce(f.fdos4, 0)  as fdos4,
       -- Were selected in the inner query but dropped by the outer one; appended at the end
       -- so the existing column positions stay unchanged.
       s.spo_qty, s.spo_value, s.alokasi_qty, s.alokasi_value,
       mbd.day  as buffer_day,
       mldp.day as ldp_day
from {{ ref('silver_sales_performance_parent') }} s
left join spx.m_buffer_day_dist mbd on mbd.distributor_id = s.distributor_id
left join spx.m_ldp_dist        mldp on mldp.distributor_id = s.distributor_id
left join forecast f
  on  f.year           = s.year
  and f.period         = s.period
  and f.pg_id          = s.pg_id
  and f.distributor_id = s.distributor_id
