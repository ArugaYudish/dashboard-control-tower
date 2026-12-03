{# post_hook di bawah menandai week berjalan sebagai "sudah masuk BI" begitu model ini
   selesai dibangun. Ditaruh di model ini, bukan di on-run-end, supaya watermark hanya
   bergerak kalau data SCCT benar-benar diproses ulang -- `dbt run --select` sebuah model
   lain tidak boleh terhitung sebagai sinkronisasi.

   Tiap pemanggilan menunjuk relasi sumbernya sendiri, bukan `this`: model ini membawa
   stm/sta/stock dalam satu tabel di grain pg_id x distributor, sehingga count(*)-nya
   identik untuk ketiga sumber dan tidak mencerminkan volume sumber mana pun. Hanya STM
   yang punya kolom timestamp sumber (`upload_date`); v_sta_subdist dan v_stock_dist
   tidak punya sama sekali.

   after_commit(...) = transaction: false. Hook ini sengaja jalan SETELAH COMMIT model:
   di dalam transaksi, dbt sudah me-RENAME tabel target sebelum post_hook, sehingga
   ACCESS EXCLUSIVE lock di tabel ini ikut tertahan selama tiga scan view sumber di
   bawah -- seluruh query dashboard ke tabel ini mengantre (LOCK). Watermark tetap
   hanya bergerak kalau model sukses: hook non-transaksi tidak dijalankan bila build
   gagal. Tiap hook commit sendiri (autocommit). #}
{{ config(
    materialized='table',
    pre_hook=[
      "set local work_mem = '256MB'",
      "drop table if exists tmp_pg_dim",
      "create temp table tmp_pg_dim as
         select row_number() over (
                  order by parent_id, div_id nulls last, brand_id nulls last,
                           subbrand_id nulls last, flag_season nulls last
                )::int as pg_id,
                div_id, brand_id, subbrand_id, parent_id, flag_season
         from (select distinct div_id, brand_id, subbrand_id, parent_id, flag_season
               from spx.m_product where parent_id is not null) g",
      "create unique index on tmp_pg_dim (pg_id)",
      "create index on tmp_pg_dim (parent_id)",
      "analyze tmp_pg_dim",
      "drop table if exists tmp_pcode_pg",
      "create temp table tmp_pcode_pg as
         select p.pcode, d.pg_id
         from (select distinct pcode, div_id, brand_id, subbrand_id, parent_id, flag_season
               from spx.m_product where parent_id is not null) p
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
      {'columns': ['year', 'channel', 'period', 'week', 'parent_id', 'distributor_id']},
      {'columns': ['year','week','channel','sbu_name','grsm_name','rsm_name']},
      {'columns': ['year','period','channel','sbu_name']},
      {'columns': ['year','week','distributor_id','parent_id']},
      {'columns': ['year','channel','period','week','distributor_id','pg_id']}
    ],
    post_hook=[
      after_commit(refresh_integration_watermark('STM',   'spx.v_omset_subdist_weekly_bw', 'tahun', 'week', 'upload_date')),
      after_commit(refresh_integration_watermark('STA',   'spx.v_sta_subdist',             'year',  'week')),
      after_commit(refresh_integration_watermark('STOCK', 'spx.v_stock_dist',              'year',  'week'))
    ]
) }}

-- Grain: one row per (year, channel, period, week, product-group, distributor_id)
-- where product-group = (div_id, brand_id, subbrand_id, parent_id, flag_season).
--
-- Every metric is rolled up from pcode to that grain. Previously the model drove off
-- `select distinct div_id, brand_id, subbrand_id, parent_id, flag_season from m_product`
-- but joined metrics on parent_id alone, so a parent whose SKUs span >1 subbrand had its
-- single parent-level value COPIED onto each row instead of split -- inflating every sum
-- by the number of product groups under that parent (up to 5x; 123 of 1876 parents affected).

{# Year bounds as int: extract() returns numeric, and `int_col between numeric` casts the
   column side, which disables the (year, week) indexes in db/source_indexes.sql.
   No `-` whitespace control on these tags: trimming would glue the next line onto the
   preceding `-- ...` SQL comment and comment it out. #}
{% set yr_from = "(extract(year from current_date)::int - 1)" %}
{% set yr_to   = "extract(year from current_date)::int" %}

with cycle_ranked as (
  select year, week, period,
         min(cdate) as week_start,
         max(cdate) as week_end,
         case when year = {{ yr_to }}   then 'cy'
              when year = {{ yr_from }} then 'ly'
         end as flag
  from spx.m_cycle3
  where year between {{ yr_from }} and {{ yr_to }}
  group by year, week, period
),
-- One row per calendar week. A week straddling two periods has two rows in cycle_ranked;
-- every source CTE below filters on THIS (unique on year, week) instead, otherwise each of
-- its rows was joined twice and the week's values doubled. The rolling-window ranking also
-- lives here so such a week counts as one week, not two, in "Last 5W" / "Last 13W".
week_ranked as (
  select year, week,
         min(week_start) as week_start,
         row_number() over (order by min(week_start)) as rn
  from cycle_ranked
  group by year, week
),
-- The week the calendar is in right now = the latest week that has started. An aggregate
-- with no GROUP BY always returns exactly one row, so the cross join below cannot fan out;
-- if no week has started yet rn is NULL, which falls through to the W-2 branch.
current_week as (
  select max(rn) as rn
  from week_ranked
  where week_start::date <= current_date
),
-- Last source week of each target week's rolling averages (requirement "Last 5W"):
--   past week              -> W-1: by now that week has closed.
--   current / future week  -> W-2: W-1 may not have closed yet at the start of the week.
-- Decided from the system date, never from the dashboard's week filter. So the current week
-- and the week before it share one window, and a week's averages move once more when it stops
-- being current (the table is rebuilt on every run).
week_cutoff as (
  select w.year, w.week,
         w.rn - case when w.rn < cw.rn then 1 else 2 end as cutoff_rn
  from week_ranked w
  cross join current_week cw
),
-- For every target week, list the source weeks feeding its rolling averages:
-- 5w window = cutoff-4..cutoff, 13w window = cutoff-12..cutoff.
week_windows as (
  select w.year, w.week,
         src.year as src_year, src.week as src_week,
         (src.rn between w.cutoff_rn - 4  and w.cutoff_rn) as in_5w,
         (src.rn between w.cutoff_rn - 12 and w.cutoff_rn) as in_13w
  from week_cutoff w
  join week_ranked src on src.rn between w.cutoff_rn - 12 and w.cutoff_rn
),
window_counts as (
  select year, week,
         count(*) filter (where in_5w)  as n_5w,
         count(*) filter (where in_13w) as n_13w
  from week_windows
  group by year, week
),

-- pg_dim (dense integer surrogate pg_id per product group) and pcode_pg (pcode -> pg_id)
-- are built in the pre_hook as ANALYZEd temp tables (tmp_pg_dim / tmp_pcode_pg), not inline
-- CTEs. As multiply-referenced CTEs the planner had no statistics for them and estimated
-- rows=1, forcing nested loops across the weekly sources. Reading the analyzed temp tables
-- gives real row counts and column stats.
--   * `not materialized` inlines these wrappers at each reference, so every downstream join
--     sees the temp table's own statistics (n_distinct on pcode, etc.) instead of an opaque
--     CTE result -- which is the whole point of moving them out.
--   * pg_id keeps the same parent-first row_number ordering, so pg_primary's min(pg_id) pick
--     and the values embedded in this model's output are unchanged.
pg_dim as not materialized (
  select pg_id, div_id, brand_id, subbrand_id, parent_id, flag_season
  from tmp_pg_dim
),
pcode_pg as not materialized (
  select pcode, pg_id
  from tmp_pcode_pg
),
-- One designated product group per parent. Targets are only available at parent grain
-- (v_target_weekly_by_parent has no pcode), so they attach here and are NULL elsewhere --
-- that keeps sum(target_qty) exact at parent level instead of multiplying it.
-- pg_dim's row_number is ordered parent-first, so min(pg_id) is a deterministic pick.
pg_primary as (
  select parent_id, min(pg_id) as pg_id
  from pg_dim
  group by parent_id
),
-- One hierarchy row per product group + distributor. 73 keys map to two salesmen for the
-- same pcode (Beverage, div_id 10); only ss_id ever differs -- nsm/grsm/rsm are identical
-- within every affected key -- so this picks a stable ss_id and no dimension above salesman
-- moves. Presentation collapse only: the underlying mapping in v_sales_hierarchy_product
-- is untouched.
-- The inner `distinct` collapses pcode-level duplicates with a hash aggregate first, so the
-- DISTINCT ON only has to sort one row per (product group, distributor, hierarchy).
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

salfo as (
	select year, week, pg_id, distributor_id, sum(qty) as salfo_qty, sum(salfo_value) as salfo_value
	from
	(
	select vscw.year, vscw.week, vscw.pcode, pg.pg_id, vscw.distributor_id, coalesce(vscw.qty,0) as qty, coalesce(vscw.qty,0)*coalesce(mp.price,0) as salfo_value
	 from spx.t_salfo_confirm_weekly vscw join pcode_pg pg on vscw.pcode = pg.pcode
		left join spx.m_distributor md on vscw.distributor_id = md.distributor_id
		left join spx.m_price_divisi mp on vscw.year = mp.year and md.sls_div = mp.sls_div and vscw.pcode = mp.pcode
	 where vscw.year between {{ yr_from }} and {{ yr_to }}
	) a
	group by year, week, pg_id, distributor_id
),
stock as (
	select a.year, a.week, a.distributor_id, a.pg_id, a.stock_qty, a.stock_value, a.git_qty, a.git_value
	from
	(
	select vss.year, vss.week, vss.sub_id as distributor_id, pg.pg_id,
	       sum(vss.qty) as stock_qty, sum(vss.qty * mp.price) as stock_value,
	       sum(vss.git_qty) as git_qty, sum(vss.git_qty * mp.price) as git_value
	 from spx.v_stock_dist vss join pcode_pg pg on vss.pcode = pg.pcode
			left join spx.m_distributor md on vss.sub_id = md.distributor_id
			left join spx.m_price_divisi mp on vss.year = mp.year and md.sls_div = mp.sls_div and vss.pcode = mp.pcode
	 where vss.year between {{ yr_from }} and {{ yr_to }}
	 group by vss.year, vss.week, vss.sub_id, pg.pg_id
	) a
	join pg_dim d on d.pg_id = a.pg_id
	left join spx.m_distributor md on md.distributor_id = a.distributor_id
	left join {{ ref('division_group_map') }} dg on dg.div_id = d.div_id
	 -- Guard divisi: subdist M1 / M245 / M3 hanya boleh membawa stock & GIT dari divisi
	 -- produknya sendiri. Baris nyasar dari sumber (upload salah, fallback mapping) dibuang
	 -- di sini supaya tidak muncul di dashboard. Divisi distributor lain (MT, INS, NULL)
	 -- tidak dijaga. div_id yang belum ada di seed division_group_map ikut terbuang untuk
	 -- subdist M1/M245/M3 -- tambahkan ke seed kalau ada divisi produk baru.
	 -- Kondisinya hanya bergantung pada (distributor, pg_id), jadi dievaluasi SETELAH agregasi:
	 -- sekali per grup, bukan per baris pcode. Hasilnya identik.
	where coalesce(md.divisi, '') not in ('M1', 'M245', 'M3')
	   or md.divisi = case
	                    when dg.m_group = 'M1'                   then 'M1'
	                    when dg.m_group in ('M2', 'M4', 'M5')    then 'M245'
	                    when dg.m_group = 'M3'                   then 'M3'
	                  end
),
stm as (
select a.year, a.week, a.distributor_id, a.pg_id, sum(omsetqty) as stm_qty, sum(qty_value) as stm_value
	from
	(
	select cast(vss.tahun as int) as year, cast(vss.week as int) as week, vss.distributor_id, vss.pcode, pg.pg_id, vss.omsetqty, vss.omsetvalue as qty_value
	 from spx.v_omset_subdist_weekly_bw vss join pcode_pg pg on vss.pcode = pg.pcode
	 -- cast(... as int) is kept on purpose: it matches the expression index
	 -- ix_v_omset_bw_year_week in db/source_indexes.sql.
	 where cast(vss.tahun as int) between {{ yr_from }} and {{ yr_to }}
	) a
	group by a.year, a.week, a.distributor_id, a.pg_id
),
-- n_5w/n_13w are functionally dependent on (year, week), so they are joined AFTER the
-- aggregate rather than widening its grouping key. Same arithmetic: the ::numeric cast
-- still lands on the sum, before the division.
avgs as (
  select s.year, s.week, s.distributor_id, s.pg_id,
         s.s5_qty  / nullif(wc.n_5w,  0) as avg_5w_qty,
         s.s5_val  / nullif(wc.n_5w,  0) as avg_5w_value,
         s.s13_qty / nullif(wc.n_13w, 0) as avg_13w_qty,
         s.s13_val / nullif(wc.n_13w, 0) as avg_13w_value
  from (
    select ww.year, ww.week, s.distributor_id, s.pg_id,
           sum(s.stm_qty)   filter (where ww.in_5w)::numeric  as s5_qty,
           sum(s.stm_value) filter (where ww.in_5w)::numeric  as s5_val,
           sum(s.stm_qty)   filter (where ww.in_13w)::numeric as s13_qty,
           sum(s.stm_value) filter (where ww.in_13w)::numeric as s13_val
    from week_windows ww
    join stm s on s.year = ww.src_year and s.week = ww.src_week
    group by ww.year, ww.week, s.distributor_id, s.pg_id
  ) s
  join window_counts wc on wc.year = s.year and wc.week = s.week
),
-- Still keyed on parent_id with no distributor, so stock_ibn is replicated across
-- distributors and product groups (pre-existing; out of scope -- never SUM it across
-- distributors).
wh_stock as (
   select a.year, a.week, a.parent_id, SUM(a.qty) as stock_ibn, SUM(a.qty_value) as stock_ibn_value
  from
  (
  select a.year, a.week, a.pcode, mp.parent_id, mpd.price, a.qty as qty, ((a.qty) * coalesce(mpd.price,0)) as qty_value
  from spx.t_stock_wh_fdisupd a inner join week_ranked cr on a.year = cr.year and a.week = cr.week  join spx.m_product mp on a.pcode = mp.pcode
     left join spx.m_price_divisi mpd on a.year = mpd.year and mp.sls_div = mpd.sls_div and a.pcode = mpd.pcode
  where a.year between {{ yr_from }} and {{ yr_to }}
  ) a
  group by a.year, a.week, a.parent_id
),
omset_ibn as (
  select a.year, a.week, pg.pg_id, distributor_id, sum(sta_qty) as sta_qty, sum(sta_value) as sta_value
  from spx.v_sta_subdist a inner join week_ranked cr on a.year = cr.year and a.week = cr.week
  	join pcode_pg pg on a.pcode = pg.pcode
  where a.year between {{ yr_from }} and {{ yr_to }}
  group by a.year, a.week, pg.pg_id, distributor_id
),
avgs_ibn as (
  select ww.year, ww.week, oi.pg_id, oi.distributor_id,
         avg(oi.sta_qty)   filter (where ww.in_5w) as avg_5w_sta_qty,
         avg(oi.sta_value) filter (where ww.in_5w) as avg_5w_sta_value
  from week_windows ww
  join omset_ibn oi on oi.year = ww.src_year and oi.week = ww.src_week
  group by ww.year, ww.week, oi.pg_id, oi.distributor_id
),
fdos as
(
  SELECT a.year, a.week, a.distributor_id, a.pg_id, SUM(a.fdos_update) as fdos_update, SUM(a.fdos_value) as fdos_value,
         SUM(a.sta_sl_fdos_qty) as sta_sl_fdos_qty, SUM(a.sta_sl_fdos_value) as sta_sl_fdos_value,
         SUM(a.spo_qty) as spo_qty, SUM(a.spo_value) as spo_value,
         SUM(a.alokasi_qty) as alokasi_qty, SUM(a.alokasi_value) as alokasi_value
  FROM (
select vfu.year, vfu.week, vfu.distributor_id, pg.pcode, pg.pg_id, vfu.fdos_update, vfu.fdos_update * coalesce(mpd.price,0) as fdos_value,
       vfu.qty_bill as sta_sl_fdos_qty, vfu.qty_bill * coalesce(mpd.price,0) as sta_sl_fdos_value,
       vfu.spo as spo_qty, vfu.spo * coalesce(mpd.price,0) as spo_value,
       vfu.alokasi as alokasi_qty, vfu.alokasi * coalesce(mpd.price,0) as alokasi_value
   from {{ ref('silver_fdos_update_from_gold') }} vfu
 	inner join cycle_ranked cw on vfu.year = cw.year and vfu.period = cw.period and vfu.week = cw.week
	inner join pcode_pg pg on vfu.pcode = pg.pcode
  inner join spx.m_distributor md on vfu.distributor_id = md.distributor_id
  left join spx.m_price_divisi mpd on vfu.pcode = mpd.pcode and vfu.year = mpd.year and md.sls_div = mpd.sls_div
  where vfu.year between {{ yr_from }} and {{ yr_to }}
 ) a
 GROUP BY a.year, a.week, a.distributor_id, a.pg_id
),
-- Parent-grain target pinned onto the designated product group.
target as (
  select v.year, v.week, v.distributor_id, p.pg_id, v.target_qty, v.target_value
  from spx.v_target_weekly_by_parent v
   inner join week_ranked cr on v.year = cr.year and v.week = cr.week
  join pg_primary p on p.parent_id = v.parent_id
  where v.year between {{ yr_from }} and {{ yr_to }}
),
-- Every key present in any source. Replaces the old target-driven select + `extra_keys`
-- mirror, which duplicated ~75 lines of SELECT and could drift apart. `union` dedupes,
-- so a key found in several sources still yields one row. fdos is deliberately excluded,
-- matching the previous extra_keys behaviour.
all_keys as (
  select year, week, pg_id, distributor_id from stm
  union
  select year, week, pg_id, distributor_id from salfo
  union
  select year, week, pg_id, distributor_id from stock
  union
  select year, week, pg_id, distributor_id from omset_ibn
  union
  select year, week, pg_id, distributor_id from target
  union
  select year, week, pg_id, distributor_id from fdos
)

select md.sls_div as channel, k.year, cr.period, to_char(to_date(cast(cr.period as text), 'MM'), 'Mon') as periodName, k.week,
       vsh.nsm_id, vsh.nsm_name, vsh.grsm_id, vsh.grsm_name, vsh.rsm_id, vsh.rsm_name, vsh.ss_id, vsh.ss_name,
       d.div_id as sbu_id, mdiv.div_nm as sbu_name, d.brand_id, mbrand.brand_nm as brand_name, d.subbrand_id, msubbrand.subbrand_nm as subbrand_name,
       d.parent_id, mparent.parent_nm as parent_name, d.flag_season as flag_sku,
       k.distributor_id, md.distributor_nm as distributor_name, t.target_qty, t.target_value,
       round(coalesce(salfo.salfo_qty,0),2) as salfo_qty, round(coalesce(salfo.salfo_value,0),2) as salfo_value,
       stm.stm_qty, stm.stm_value,
       ws.stock_ibn, ws.stock_ibn_value, fdos.fdos_update, fdos.fdos_value, oi.sta_qty as sta_qty, oi.sta_value as sta_value,
       stock.stock_qty, stock.stock_value, a.avg_5w_qty,  a.avg_5w_value, a.avg_13w_qty, a.avg_13w_value, aibn.avg_5w_sta_qty, aibn.avg_5w_sta_value, now() as loaded_at, cr.flag,
       -- appended last so every existing column position stays stable for Superset.
       -- silver_sales_performance_chart joins prior year on this instead of the five
       -- product-attribute columns: one integer equality, hash-joinable and NULL-free.
       k.pg_id, case when md.flagdirect = '0' then 'DIRECT' else 'NON DIRECT' end as flag_direct,
       stock.git_qty, stock.git_value,
       -- Whether the distributor's divisi matches the product's division, using the same
       -- rule as the guard in the `stock` CTE. Only stock is filtered at source; stm, salfo,
       -- omset_ibn, target and fdos still bring keys from mismatched subdists. This flag
       -- drops nothing -- the stray rows stay for audit -- so charts that need clean data
       -- filter `is_divisi_match = true`. A div_id missing from division_group_map yields
       -- false for M1/M245/M3 subdists, never NULL.
       coalesce(
         coalesce(md.divisi, '') not in ('M1', 'M245', 'M3')
           or md.divisi = case
                            when dg.m_group = 'M1'                then 'M1'
                            when dg.m_group in ('M2', 'M4', 'M5') then 'M245'
                            when dg.m_group = 'M3'                then 'M3'
                          end,
         false
       ) as is_divisi_match,
       -- Billed qty from SL (gold_sl_fdos.qty_bill, all SO types), priced like fdos_value.
       fdos.sta_sl_fdos_qty, fdos.sta_sl_fdos_value,
       -- SO awal SPO dari SL (gold_sl_fdos.so_awal_spo), harga sama dengan fdos_value.
       fdos.spo_qty, fdos.spo_value,
       -- Alokasi = SO awal SPK dari SL (gold_sl_fdos.so_awal_spk), harga sama dengan fdos_value.
       fdos.alokasi_qty, fdos.alokasi_value, mbd.day as buffer_day, mldp.day as ldp_day
from all_keys k
join cycle_ranked cr on cr.year = k.year and cr.week = k.week
join pg_dim d on d.pg_id = k.pg_id
left join {{ ref('division_group_map') }} dg on dg.div_id = d.div_id
join spx.m_distributor md on md.distributor_id = k.distributor_id
left join spx.m_buffer_day_dist mbd on mbd.distributor_id = k.distributor_id
left join spx.m_ldp_dist mldp on mldp.distributor_id = k.distributor_id
left join spx.m_division mdiv on mdiv.div_id = d.div_id
left join spx.m_brand mbrand on mbrand.brand_id = d.brand_id
-- subbrand_id is not globally unique (603 exists under brand 601 GENTLEGEN PCH and
-- brand 602 HAND SOAP), so both keys are required here.
left join spx.m_subbrand msubbrand
  on  msubbrand.subbrand_id = d.subbrand_id
  and msubbrand.brand_id    = d.brand_id
left join spx.m_parent mparent on mparent.parent_id = d.parent_id
left join sales_hierarchy vsh on vsh.pg_id = k.pg_id and vsh.distributor_id = k.distributor_id
left join target t
  on t.year = k.year and t.week = k.week and t.pg_id = k.pg_id and t.distributor_id = k.distributor_id
left join stm
  on stm.year = k.year and stm.week = k.week and stm.pg_id = k.pg_id and stm.distributor_id = k.distributor_id
left join salfo
  on salfo.year = k.year and salfo.week = k.week and salfo.pg_id = k.pg_id and salfo.distributor_id = k.distributor_id
left join stock
  on stock.year = k.year and stock.week = k.week and stock.pg_id = k.pg_id and stock.distributor_id = k.distributor_id
left join fdos
  on fdos.year = k.year and fdos.week = k.week and fdos.pg_id = k.pg_id and fdos.distributor_id = k.distributor_id
left join omset_ibn oi
  on oi.year = k.year and oi.week = k.week and oi.pg_id = k.pg_id and oi.distributor_id = k.distributor_id
left join wh_stock ws
  on ws.year = k.year and ws.week = k.week and ws.parent_id = d.parent_id
left join avgs a
  on a.year = k.year and a.week = k.week and a.pg_id = k.pg_id and a.distributor_id = k.distributor_id
left join avgs_ibn aibn
  on aibn.year = k.year and aibn.week = k.week and aibn.pg_id = k.pg_id and aibn.distributor_id = k.distributor_id
