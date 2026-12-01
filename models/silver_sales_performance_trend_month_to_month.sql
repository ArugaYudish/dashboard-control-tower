{{ config(
    materialized='table',
    pre_hook="set local work_mem = '256MB'",
    indexes=[
      {'columns': ['year', 'period', 'channel', 'parent_id', 'distributor_id']}
    ]
) }}

with cycle_week as materialized (
  select distinct
    year,
    period,
    to_char(to_date(cast(period as text), 'MM'), 'Mon') as periodName,
    week,
    case
      when year = extract(year from current_date)     then 'cy'
      when year = extract(year from current_date) - 1 then 'ly'
    end as flag,'param' as param
  from spx.m_cycle3
  where year = extract(year from current_date)
  and period between 1 and (
        select max(period)
        from spx.m_cycle3
        where cdate::date <= current_date
          and year = extract(year from current_date)
      )
),
parent_scope as (
  select distinct mp.parent_id, 'param' as param
  from spx.m_product mp
  where mp.ct_id = '120001'
    and mp.div_id <> 'XX'
    and mp.parent_id is not null
),
fdis_actual as (
  select
    cw.period,
    cw.periodName,
    vfu.year,
    p.parent_id,
    sum(coalesce(vfu.fdis_actual,0)) as fdis_actual
  from spx.v_fdis_actual vfu
  join cycle_week cw
    on cw.year = vfu.year
   and cw.week = vfu.week  
  left join spx.m_product p
    on p.pcode = vfu.pcode
  group by cw.period, cw.periodName, vfu.year, p.parent_id
),
fdis_update as (
  select
    cw.period,
    cw.periodName,
    vfu.year,
    p.parent_id,
    sum(coalesce(vfu.fdis_update,0)) as fdis_update
  from spx.v_fdis_update vfu
  join cycle_week cw
    on cw.year = vfu.year
   and cw.week = vfu.week
  left join spx.m_product p
    on p.pcode = vfu.pcode
  group by cw.period, cw.periodName, vfu.year, p.parent_id
),
fdos_plan as 
(
	select vfpw.year, cw.period, p.parent_id, vfpw.distributor_id, sum(qty) as fdos_plan 
	from spx.v_fdos_plan_weekly vfpw
		join cycle_week cw
	    on cw.year = vfpw.year
	   and cw.week = vfpw.week
	left join spx.m_product p
	    on p.pcode = vfpw.pcode
	group by vfpw.year, cw.period, p.parent_id, vfpw.distributor_id
),
fdis_plan as 
(
	SELECT h.year, cw.period, p.parent_id , sum(qty_final) as fdis_plan
	FROM spx.t_fdis_marketing_d h 
	 join cycle_week cw
	    on cw.year = h.year
	   and cw.week = h.week
	  left join spx.m_product p
	    on p.pcode = h.pcode
	group by h.year, cw.period, p.parent_id
),
fdis as (
select  ph.parent_id, 
  cw.period, cw.periodName, cw.year,
    coalesce(fdis_update.fdis_update,0) as fdis_update, coalesce(fdis_actual.fdis_actual,0) as fdis_actual,
    coalesce(fdis_plan.fdis_plan,0) as fdis_plan
  from parent_scope ph join (select distinct year, period, periodName, param from cycle_week) cw on ph.param = cw.param
left join fdis_update
  on fdis_update.parent_id = ph.parent_id and fdis_update.period = cw.period
  and fdis_update.year = cw.year 
left join fdis_actual  on fdis_actual.parent_id = ph.parent_id  
	and fdis_actual.period = cw.period and fdis_actual.year = cw.year
left join fdis_plan  on fdis_plan.parent_id = ph.parent_id  
	and fdis_plan.period = cw.period and fdis_plan.year = cw.year	
)
select channel, a.year, a.period, a.periodname, nsm_id, nsm_name, grsm_id, grsm_name, rsm_id, rsm_name, ss_id, ss_name, 
	sbu_id, sbu_name, brand_id, brand_name, subbrand_id,subbrand_name,a.parent_id,parent_name,flag_sku,a.distributor_id,distributor_name,
	salfo_qty, salfo_value, stm_qty, stm_value, fdos_update, fdos_value, sta_qty, sta_value, fdis_update, fdis_actual,
	-- Diberi prefix karena model flag di bawah juga punya kolom fdis_plan (definisi
	-- berbeda: upload M-1). Kolom ini tetap yang lama, dari t_fdis_marketing_d.
	fdis.fdis_plan, fdos_plan,
	-- FDIS constrained. Flag NASIONAL per (year, period, parent_id) dari
	-- int_fdis_constrained_parent_period -- model yang sama dengan gold_forecast_kpi_by_period,
	-- jadi kedua dashboard memakai flag yang identik. Parent-bulan tanpa data FDIS = FALSE.
	COALESCE(f.is_constrained, FALSE) AS is_constrained,
	-- Dipakai Superset sebagai SUM(...) untuk FA/FB Constrained. Constrained -> forecast
	-- dianggap = actual (GAP = 0). COALESCE karena stm NULL di baris tanpa penjualan
	-- (model ini tidak membuangnya); SUM tetap sama karena SUM mengabaikan NULL.
	CASE WHEN COALESCE(f.is_constrained, FALSE) THEN COALESCE(stm_qty, 0)   ELSE salfo_qty   END AS salfo_qty_constrained,
	CASE WHEN COALESCE(f.is_constrained, FALSE) THEN COALESCE(stm_value, 0) ELSE salfo_value END AS salfo_value_constrained,
	-- AUDIT SAJA -- JANGAN di-SUM. Nilai NASIONAL per parent-bulan yang diulang di setiap
	-- baris (setiap distributor/channel/ss), jadi SUM akan menggelembung.
	-- Jangan tertukar dengan kolom fdis_plan di atas (definisi lama, bukan M-1).
	f.fdis_plan    AS fdis_plan_parent,
	f.fdis_confirm AS fdis_confirm_parent,
	sta_sl_fdos_qty, sta_sl_fdos_value,
	spo_qty, spo_value,
	alokasi_qty, alokasi_value
FROM
(select channel, ssp.year, ssp.period, ssp.periodname,nsm_id,nsm_name,grsm_id,grsm_name,rsm_id,rsm_name,ss_id,ss_name,sbu_id,sbu_name,brand_id,brand_name,subbrand_id,subbrand_name,ssp.parent_id,parent_name,flag_sku,
	ssp.distributor_id,distributor_name,
	sum(salfo_qty) as salfo_qty, SUM(salfo_value) as salfo_value, SUM(stm_qty) as stm_qty, SUM(stm_value) as stm_value,
	SUM(fdos_update) as fdos_update, SUM(fdos_value) as fdos_value, SUM(sta_qty) as sta_qty, SUM(sta_value) as sta_value,
	SUM(sta_sl_fdos_qty) as sta_sl_fdos_qty, SUM(sta_sl_fdos_value) as sta_sl_fdos_value,
	SUM(spo_qty) as spo_qty, SUM(spo_value) as spo_value,
	SUM(alokasi_qty) as alokasi_qty, SUM(alokasi_value) as alokasi_value
from spx.silver_sales_performance_parent ssp
	inner join cycle_week cw on ssp.year = cw.year and ssp.period = cw.period and ssp.week = cw.week	
group by channel, ssp.year, ssp.period, ssp.periodname,nsm_id,nsm_name,grsm_id,grsm_name,rsm_id,rsm_name,ss_id,ss_name,sbu_id,sbu_name,brand_id,
brand_name,subbrand_id,subbrand_name,ssp.parent_id,parent_name,flag_sku,ssp.distributor_id,distributor_name
) a 	
left join fdis on a.year = fdis.year and a.period = fdis.period and a.parent_id  = fdis.parent_id
left join fdos_plan on a.year = fdos_plan.year and a.period = fdos_plan.period and a.parent_id = fdos_plan.parent_id and a.distributor_id = fdos_plan.distributor_id
-- Equi-join pada 3 kolom non-null. year/period di sini numeric, di model flag integer.
-- Model flag unik per (year, period, parent_id) -> jumlah baris tidak berubah.
left join {{ ref('int_fdis_constrained_parent_period') }} f
  on  f.year      = a.year::int
  and f.period    = a.period::int
  and f.parent_id = a.parent_id