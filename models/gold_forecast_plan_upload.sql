{# tmp_prod harus sama persis dengan silver_sales_performance_parent supaya pg_id cocok; flag dari spx.m_flag_product. #}
{{ config(
    materialized='table',
    pre_hook=[
      "set local work_mem = '256MB'",
      "drop table if exists tmp_prod",
      "create temp table tmp_prod as
         select p.pcode, p.div_id, p.brand_id, p.subbrand_id, p.parent_id,
                f.flag_product as flag_season
         from spx.m_product p
         left join (select trim(pcode) as pcode, min(trim(flag_product)) as flag_product
                    from spx.m_flag_product
                    where trim(flag_product) <> ''
                    group by 1) f
           on f.pcode = trim(p.pcode::text)
         where p.parent_id is not null",
      "drop table if exists tmp_pg_dim",
      "create temp table tmp_pg_dim as
         select row_number() over (
                  order by parent_id, div_id nulls last, brand_id nulls last,
                           subbrand_id nulls last, flag_season nulls last
                )::int as pg_id,
                div_id, brand_id, subbrand_id, parent_id, flag_season
         from (select distinct div_id, brand_id, subbrand_id, parent_id, flag_season
               from tmp_prod) g",
      "create unique index on tmp_pg_dim (pg_id)",
      "create index on tmp_pg_dim (parent_id)",
      "analyze tmp_pg_dim",
      "drop table if exists tmp_pcode_pg",
      "create temp table tmp_pcode_pg as
         select p.pcode, d.pg_id
         from (select distinct pcode, div_id, brand_id, subbrand_id, parent_id, flag_season
               from tmp_prod) p
         join tmp_pg_dim d
           on  d.parent_id   = p.parent_id
           and d.div_id      is not distinct from p.div_id
           and d.brand_id    is not distinct from p.brand_id
           and d.subbrand_id is not distinct from p.subbrand_id
           and d.flag_season is not distinct from p.flag_season",
      "create index on tmp_pcode_pg (pcode)",
      "create index on tmp_pcode_pg (pg_id)",
      "analyze tmp_pcode_pg"
    ],
    indexes=[
      {'columns': ['year_upload', 'period_upload', 'year', 'period']},
      {'columns': ['year', 'period', 'channel', 'parent_id']},
      {'columns': ['distributor_id', 'parent_id']},
      {'columns': ['pg_id']},
      {'columns': ['lead_months']}
    ]
) }}

-- Forecast/plan uploads, keyed on BOTH the upload month and the month being forecast.
--
-- Every other model in this project reads the flattened weekly views (v_fdos_update,
-- v_fdis_update, t_salfo_confirm_weekly), which have already collapsed the upload
-- dimension away. The header tables keep it: (year_upload, period_upload) is when the
-- number was submitted, (year, period) is the month it forecasts. One upload covers
-- several future months -- a February upload carries March, April and May -- so this is
-- the only place forecast-vintage analysis (M+1 vs M+2 vs M+3) is possible.
--
-- Grain: (year_upload, period_upload, year, period, channel, pg_id, distributor_id).
--   * fdos_plan / salfo / stm_* are per distributor and safe to SUM.
--   * fdis_plan is NATIONAL. t_fdis_plan_h / t_fdis_marketing_h have no sub_id, and nothing
--     in spx maps their wh_id/buyer_id/plant_id to a distributor_id (m_distributor carries
--     none of those columns). The national value per (version, channel, pg_id) is therefore
--     COPIED, not split, onto every distributor row that already exists for that key -- the
--     "root": any distributor with fdos, salfo or stm there. Consequences:
--       * a distributor / ss / rsm / grsm / nsm filter keeps FDIS and shows the national number;
--       * NEVER sum fdis_plan across distributors: that multiplies it by the distributor
--         count. Take max() per (version, channel, pg_id) first, then sum over pg_id;
--       * an FDIS key with no root row is kept once with distributor_id NULL, so none is lost.
--
-- There is no `week` column: all four sources are monthly uploads with no week key.
--
-- pg_id is the same product-group surrogate as silver_sales_performance_parent (same
-- row_number ordering over the same m_product rows), so the two models join on it.
-- Metrics roll pcode -> pg_id rather than pcode -> parent_id: joining on parent_id alone
-- copies a parent-level value onto each of its product groups instead of splitting it.

with pg_dim as not materialized (
  select pg_id, div_id, brand_id, subbrand_id, parent_id, flag_season
  from tmp_pg_dim
),
pcode_pg as not materialized (
  select pcode, pg_id
  from tmp_pcode_pg
),
-- One hierarchy row per product group + distributor. 73 keys map to two salesmen for the
-- same pcode (Beverage, div_id 10); only ss_id ever differs, so this picks a stable ss_id
-- and no dimension above salesman moves.
sales_hierarchy as (
  select distinct on (pg_id, distributor_id)
         pg_id, distributor_id,
         nsm_id, nsm_name, grsm_id, grsm_name, rsm_id, rsm_name, ss_id, ss_name
  from (
    select distinct pc.pg_id, v.distributor_id,
           v.nsm_id, v.nsm_name, v.grsm_id, v.grsm_name,
           v.rsm_id, v.rsm_name, v.ss_id, v.ss_name
    from spx.v_sales_hierarchy_product v
    join pcode_pg pc on v.pcode = pc.pcode
  ) t
  order by pg_id, distributor_id, ss_id nulls last
),

-- sub_id is t_fdos_h's distributor key, the same way v_stock_dist exposes it.
-- m_distributor is joined INNER so channel is never NULL, matching
-- silver_sales_performance_parent.
fdos as (
  select f.year_upload, f.period_upload, f.year, f.period,
         md.sls_div as channel, pg.pg_id, f.sub_id as distributor_id,
         sum(coalesce(f.qty, 0)) as fdos_plan
  from spx.t_fdos_h f
  join pcode_pg pg on pg.pcode = f.pcode
  join spx.m_distributor md on md.distributor_id = f.sub_id
  where f.year_upload >= extract(year from current_date) - 1
  group by f.year_upload, f.period_upload, f.year, f.period, md.sls_div, pg.pg_id, f.sub_id
),

-- Marketing's number overrides the uploaded plan where it exists, but the two tables do
-- not cover the same key set in either direction -- hence FULL OUTER on their shared
-- 10-column primary key, and coalesce on every key column as well as on the qty.
-- National total per (version, channel, pg_id); copied onto the distributor rows in `agg`.
fdis as (
  select k.year_upload, k.period_upload, k.year, k.period,
         k.channel, pg.pg_id,
         sum(coalesce(k.qty, 0)) as fdis_plan
  from (
    select coalesce(m.year_upload,   p.year_upload)   as year_upload,
           coalesce(m.period_upload, p.period_upload) as period_upload,
           coalesce(m.year,          p.year)          as year,
           coalesce(m.period,        p.period)        as period,
           coalesce(m.sls_div,       p.sls_div)       as channel,
           coalesce(m.pcode,         p.pcode)         as pcode,
           coalesce(m.qty_final,     p.qty)           as qty
    from spx.t_fdis_marketing_h m
    full outer join spx.t_fdis_plan_h p
      on  p.year_upload   = m.year_upload
      and p.period_upload = m.period_upload
      and p.year          = m.year
      and p.period        = m.period
      and p.wh_id         = m.wh_id
      and p.buyer_id      = m.buyer_id
      and p.plant_id      = m.plant_id
      and p.ct_id         = m.ct_id
      and p.pcode         = m.pcode
      and p.sls_div       = m.sls_div
    where coalesce(m.year_upload, p.year_upload) >= extract(year from current_date) - 1
  ) k
  join pcode_pg pg on pg.pcode = k.pcode
  group by k.year_upload, k.period_upload, k.year, k.period, k.channel, pg.pg_id
),

-- v_t_salfo_confirm_h is the pre-trimmed replica of the source header: it already exposes
-- distributor_id directly (no sub_id rename needed) and drops type_id / ct_id / wh_id /
-- buyer_id / plant_id, so unlike fdos there is no fan-out being summed over here.
salfo as (
  select s.year_upload, s.period_upload, s.year, s.period,
         md.sls_div as channel, pg.pg_id, s.distributor_id,
         sum(coalesce(s.qty, 0)) as salfo
  from spx.v_t_salfo_confirm_h s
  join pcode_pg pg on pg.pcode = s.pcode
  join spx.m_distributor md on md.distributor_id = s.distributor_id
  where s.year_upload >= extract(year from current_date) - 1
  group by s.year_upload, s.period_upload, s.year, s.period, md.sls_div, pg.pg_id, s.distributor_id
),

stm as (
  select year, period, channel, pg_id, distributor_id,
         sum(coalesce(stm_qty, 0))   as stm_qty,
         sum(coalesce(stm_value, 0)) as stm_value
  from spx.silver_sales_performance_parent
  where year >= extract(year from current_date) - 1
    and stm_qty is not null
    and stm_qty <> 0
  group by year, period, channel, pg_id, distributor_id
),

-- fdis stays in here even though it is not a root source: it gives fdis-only versions
-- their stm rows, and those are what the national FDIS then attaches to.
versi_upload as (
  select year_upload, period_upload, year, period from fdos
  union
  select year_upload, period_upload, year, period from fdis
  union
  select year_upload, period_upload, year, period from salfo
),

-- The distributor-level metrics, stacked long-form and aggregated once. One row per
-- (version, channel, pg_id, distributor_id) that has fdos, salfo or stm: the root rows.
metrics as (
  select year_upload, period_upload, year, period, channel, pg_id, distributor_id,
         fdos_plan, 0 as salfo, 0 as stm_qty, 0 as stm_value
  from fdos
  union all
  select year_upload, period_upload, year, period, channel, pg_id, distributor_id,
         0, salfo, 0, 0
  from salfo
  union all
  select v.year_upload, v.period_upload, v.year, v.period, s.channel, s.pg_id, s.distributor_id,
         0, 0, s.stm_qty, s.stm_value
  from stm s
  join versi_upload v on v.year = s.year and v.period = s.period
),
root as (
  select year_upload, period_upload, year, period, channel, pg_id, distributor_id,
         sum(fdos_plan) as fdos_plan,
         sum(salfo)     as salfo,
         sum(stm_qty)   as stm_qty,
         sum(stm_value) as stm_value
  from metrics
  group by year_upload, period_upload, year, period, channel, pg_id, distributor_id
),
-- Every root row gets the FULL national FDIS of its (version, channel, pg_id): copied, not
-- split. No new distributor rows are created for FDIS. An FDIS key with no root row at all
-- is kept once with distributor_id NULL, so no forecast is lost.
agg as (
  select r.year_upload, r.period_upload, r.year, r.period, r.channel, r.pg_id, r.distributor_id,
         r.fdos_plan, coalesce(f.fdis_plan, 0) as fdis_plan, r.salfo, r.stm_qty, r.stm_value
  from root r
  left join fdis f
    on  f.year_upload   = r.year_upload
    and f.period_upload = r.period_upload
    and f.year          = r.year
    and f.period        = r.period
    and f.channel       = r.channel
    and f.pg_id         = r.pg_id
  union all
  select f.year_upload, f.period_upload, f.year, f.period, f.channel, f.pg_id,
         null::varchar, 0, f.fdis_plan, 0, 0, 0
  from fdis f
  where not exists (
    select 1 from root r
    where r.year_upload   = f.year_upload
      and r.period_upload = f.period_upload
      and r.year          = f.year
      and r.period        = f.period
      and r.channel       = f.channel
      and r.pg_id         = f.pg_id
  )
)

select a.channel,
       a.year_upload, a.period_upload,
       to_char(to_date(cast(a.period_upload as text), 'MM'), 'Mon') as periodName_upload,
       a.year, a.period,
       to_char(to_date(cast(a.period as text), 'MM'), 'Mon') as periodName,
       -- 0 = uploaded for its own month, 1 = M+1, 2 = M+2 ... the forecast vintage.
       (a.year * 12 + a.period) - (a.year_upload * 12 + a.period_upload) as lead_months,
       vsh.nsm_id, vsh.nsm_name, vsh.grsm_id, vsh.grsm_name,
       vsh.rsm_id, vsh.rsm_name, vsh.ss_id, vsh.ss_name,
       d.div_id as sbu_id, mdiv.div_nm as sbu_name,
       d.brand_id, mbrand.brand_nm as brand_name,
       d.subbrand_id, msubbrand.subbrand_nm as subbrand_name,
       d.parent_id, mparent.parent_nm as parent_name,
       d.flag_season as flag_sku,
       a.distributor_id, md.distributor_nm as distributor_name,
       a.fdos_plan, a.fdis_plan, a.salfo,
       a.stm_qty, a.stm_value,
       a.pg_id, now() as loaded_at,
       cycle.jmlWeek as jumlah_week
from agg a
join pg_dim d on d.pg_id = a.pg_id
left join spx.m_division mdiv on mdiv.div_id = d.div_id
left join spx.m_brand mbrand on mbrand.brand_id = d.brand_id
-- subbrand_id is not globally unique (603 exists under brand 601 GENTLEGEN PCH and
-- brand 602 HAND SOAP), so both keys are required here.
left join spx.m_subbrand msubbrand
  on  msubbrand.subbrand_id = d.subbrand_id
  and msubbrand.brand_id    = d.brand_id
left join spx.m_parent mparent on mparent.parent_id = d.parent_id
-- LEFT, not INNER: an FDIS key with no root row keeps distributor_id NULL.
left join spx.m_distributor md on md.distributor_id = a.distributor_id
left join sales_hierarchy vsh
  on vsh.pg_id = a.pg_id and vsh.distributor_id = a.distributor_id
left join (select year, period, count(distinct week) as jmlWeek from spx.m_cycle3 
group by year, period) cycle ON cycle.year = a.year and cycle.period = a.period
