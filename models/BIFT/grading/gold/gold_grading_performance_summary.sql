{%- set ns = namespace() -%}
{%- do bift_resolve_cycle_window(ns, relation_schema='bift', relation_name='gold_grading_performance_summary', default_lookback_periods=2) -%}
{%- set min_year = var('min_year', 2026) -%}
{#- filter periode: saat incremental, atau build awal yang diberi --vars periode -#}
{%- set use_pf = ns.filter_periods and (ns.period_pairs | length) > 0
                 and (is_incremental() or var('periode', none) is not none) -%}

{{
    config(
        materialized = 'incremental',
        incremental_strategy = 'append',
        schema = 'bift',
        alias = 'gold_grading_performance_summary',
        on_schema_change = 'append_new_columns',
        pre_hook = [
            "SET LOCAL work_mem = '256MB'",
            """
            ALTER TABLE IF EXISTS bift.gold_grading_performance_summary
                ADD COLUMN IF NOT EXISTS mapping_status varchar NULL,
                ADD COLUMN IF NOT EXISTS is_unmapped integer NULL;
            """,
            "{{ bift_delete_periods_generic('year', 'period', 2) }}"
        ],
        indexes = [
            {'columns': ['year', 'period', 'week']},
            {'columns': ['report_date']},
            {'columns': ['distributor_id', 'sls_id', 'outlet_id']},
            {'columns': ['pcode']},
            {'columns': ['grade']},
            {'columns': ['mapping_status', 'is_unmapped']}
        ]
    )
}}

WITH
-- KALENDER: satu sumber untuk year/period/week
cal AS (
    SELECT cdate::date AS cdate, year::numeric AS yr, period::numeric AS per, week::numeric AS wk
    FROM spx.m_cycle3
    WHERE year::int >= {{ min_year }}
    {% if use_pf %} AND {{ bift_range_predicate(ns.period_pairs, 'year::int', 'period::int') }} {% endif %}
),
pstart AS (
    SELECT yr, per, MIN(cdate) AS period_start, MIN(wk) AS first_wk FROM cal GROUP BY 1, 2
),
rng AS (SELECT MIN(cdate) AS d1, MAX(cdate) AS d2 FROM cal),

-- ========== LAPIS 1: MASTER CB RESMI (untuk denominator cb_rows & prioritas utama act) ==========
cb AS (
    SELECT DISTINCT ON (tahun, periode, TRIM(distributor_id), TRIM(sls_id), TRIM(cust_id))
        tahun::numeric AS yr,
        periode::numeric AS per,
        TRIM(distributor_id)::varchar AS distributor_id,
        TRIM(sls_id)::varchar AS sls_id,
        TRIM(cust_id)::varchar AS outlet_id,
        flag_terminate,
        source_schema, gdiv_id, gdiv_nm,
        sd_id, sd_nm, nsm_id, nsm_nm, grsm_id, grsm_nm, rsm_id, rsm_nm, ss_id, ss_nm,
        distributor_nm, sls_nm, cust_nm, kabupaten_name AS city,
        salesforce_id, salesforce_nm,
        gsalesforce1_id AS gsalesforce_id, gsalesforce1_nm AS gsalesforce_nm,
        group_channel_id, group_channel_nm
    FROM {{ ref('bronze_cb') }}
    WHERE tahun >= {{ min_year }}
    {% if use_pf %} AND {{ bift_range_predicate(ns.period_pairs, 'tahun', 'periode') }} {% endif %}
    ORDER BY tahun, periode, TRIM(distributor_id), TRIM(sls_id), TRIM(cust_id),
             (COALESCE(flag_terminate, 'N') = 'N') DESC,
             upd_date DESC NULLS LAST, gdiv_id
),

-- ========== LAPIS 2: FALLBACK KE DIM_FCUSTSLS (menyelamatkan data yang terfilter di bronze_cb) ==========
dist_schema_map AS (
    SELECT DISTINCT TRIM(distributor_id)::varchar AS distributor_id, source_schema
    FROM {{ ref('dim_salesman_hierarchy') }}
    WHERE source_schema IS NOT NULL
),
fcust_fb AS (
    SELECT DISTINCT ON (dfs.tahun, dfs.periode, TRIM(dfs.distributor_id), TRIM(dfs.sls_id), TRIM(dfs.cust_id))
        dfs.tahun::numeric AS yr,
        dfs.periode::numeric AS per,
        TRIM(dfs.distributor_id)::varchar AS distributor_id,
        TRIM(dfs.sls_id)::varchar AS sls_id,
        TRIM(dfs.cust_id)::varchar AS outlet_id,
        COALESCE(sh.source_schema, dsm.source_schema) AS source_schema,
        sh.gdiv_id, sh.gdiv_nm,
        sh.sd_id, sh.sd_nm, sh.nsm_id, sh.nsm_nm, sh.grsm_id, sh.grsm_nm,
        sh.rsm_id, sh.rsm_nm, sh.ss_id, sh.ss_nm,
        sh.distributor_nm, sh.sls_nm,
        dfs.salesforce_id, mmgs.salesforce_nm,
        mmgs.gsalesforce1_id AS gsalesforce_id, mmgs.gsalesforce1_nm AS gsalesforce_nm,
        dgc.group_channel_id, dgc.group_channel_nm
    FROM {{ ref('dim_fcustsls') }} dfs
    LEFT JOIN {{ ref('dim_salesman_hierarchy') }} sh
        ON TRIM(dfs.distributor_id) = TRIM(sh.distributor_id)
       AND TRIM(dfs.sls_id)         = TRIM(sh.sls_id)
    LEFT JOIN dist_schema_map dsm
        ON TRIM(dfs.distributor_id) = dsm.distributor_id
    LEFT JOIN {{ ref('dim_group_channel') }} dgc
        ON dfs.channel_id = dgc.channel_id
       AND COALESCE(sh.source_schema, dsm.source_schema) = dgc.source_schema
    LEFT JOIN {{ ref('dim_mapping_group_salesforce') }} mmgs
        ON dfs.salesforce_id = mmgs.salesforce_id
       AND COALESCE(sh.source_schema, dsm.source_schema) = mmgs.source_schema
    WHERE dfs.tahun >= {{ min_year }}
    {% if use_pf %} AND {{ bift_range_predicate(ns.period_pairs, 'dfs.tahun', 'dfs.periode') }} {% endif %}
    ORDER BY dfs.tahun, dfs.periode, TRIM(dfs.distributor_id), TRIM(dfs.sls_id), TRIM(dfs.cust_id),
             (dfs.flag_aktif = 'Y') DESC, dfs.upd_date DESC NULLS LAST
),

-- ========== LAPIS 3: FALLBACK SALESMAN & CUSTOMER TERPISAH (menyelamatkan NOO & beda salesman) ==========
sls_fb AS (
    SELECT DISTINCT ON (TRIM(distributor_id), TRIM(sls_id))
        TRIM(distributor_id)::varchar AS distributor_id,
        TRIM(sls_id)::varchar AS sls_id,
        source_schema, gdiv_id, gdiv_nm,
        sd_id, sd_nm, nsm_id, nsm_nm, grsm_id, grsm_nm, rsm_id, rsm_nm, ss_id, ss_nm,
        distributor_nm, sls_nm, salesforce_id, salesforce_nm, gsalesforce_id, gsalesforce_nm
    FROM {{ ref('dim_salesman_hierarchy') }}
    ORDER BY TRIM(distributor_id), TRIM(sls_id), (termin_year IS NULL) DESC, gdiv_id
),
cust_fb AS (
    SELECT DISTINCT ON (TRIM(f.subdist_id), TRIM(f.custno))
        TRIM(f.subdist_id)::varchar AS distributor_id,
        TRIM(f.custno)::varchar AS outlet_id,
        f.custname AS cust_nm,
        dl.kabupaten_name AS city
    FROM {{ ref('dim_customer') }} f
    LEFT JOIN {{ ref('dim_lokasi') }} dl
        ON f.prop_id = dl.provinsi_code
       AND f.kab_id  = dl.kabupaten_code
       AND f.kec_id  = dl.kecamatan_code
       AND f.kel_id  = dl.kelurahan_code
    ORDER BY TRIM(f.subdist_id), TRIM(f.custno)
),

-- atribut salesman per periode (untuk baris TARGET, prioritas dari CB lalu fallback ke sls_fb)
sls_cb AS (
    SELECT DISTINCT ON (yr, per, distributor_id, sls_id)
        yr, per, distributor_id, sls_id, source_schema, gdiv_id, gdiv_nm,
        sd_id, sd_nm, nsm_id, nsm_nm, grsm_id, grsm_nm, rsm_id, rsm_nm, ss_id, ss_nm,
        distributor_nm, sls_nm, salesforce_id, salesforce_nm, gsalesforce_id, gsalesforce_nm
    FROM cb
    ORDER BY yr, per, distributor_id, sls_id, gdiv_id
),

pg AS (
    SELECT DISTINCT ON (TRIM(pcode))
        TRIM(pcode)::varchar AS pcode, pcode_nm, subbrand_id, subbrand_nm,
        cat_id, cat_nm, div_id, div_nm
    FROM {{ ref('dim_product') }} ORDER BY TRIM(pcode)
),

-- IR: detail dijumlah dulu per key, baru override manual (anti overcount)
ir_raw AS (
    SELECT TRIM(distributor_id)::varchar AS distributor_id,
           TRIM(sls_id)::varchar AS sls_id,
           TRIM(outlet_id)::varchar AS outlet_id,
           TRIM(kode_ap)::varchar AS kode_ap,
           COALESCE(TRIM(pcode)::varchar, '') AS pcode,
           visit_date::date AS visit_date,
           SUM(COALESCE(count_facing::integer, 0)) AS count_facing
    FROM bift.bronze_rcall_avis_d
    WHERE visit_date::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
    GROUP BY 1, 2, 3, 4, 5, 6
),
ir_manual AS (
    SELECT TRIM(distributor_id)::varchar AS distributor_id,
           TRIM(sls_id)::varchar AS sls_id,
           TRIM(outlet_id)::varchar AS outlet_id,
           TRIM(kode_ap)::varchar AS kode_ap,
           COALESCE(TRIM(pcode)::varchar, '') AS pcode,
           visit_date::date AS visit_date,
           MAX(count_facing::integer) AS count_facing
    FROM bift.bronze_rcall_avis_manual
    WHERE visit_date::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
    GROUP BY 1, 2, 3, 4, 5, 6
),
ir_day AS (
    SELECT a.distributor_id, a.sls_id, a.outlet_id, a.pcode, a.visit_date,
           MAX(a.kode_ap) AS kode_ap,
           SUM(COALESCE(m.count_facing, a.count_facing)) AS total_facing
    FROM ir_raw a
    LEFT JOIN ir_manual m
        ON a.distributor_id = m.distributor_id AND a.sls_id = m.sls_id
       AND a.outlet_id = m.outlet_id AND a.kode_ap = m.kode_ap
       AND a.pcode = m.pcode AND a.visit_date = m.visit_date
    GROUP BY 1, 2, 3, 4, 5
),
ir_outlet_day AS (
    SELECT DISTINCT distributor_id, outlet_id, visit_date FROM ir_day
),

-- SALES: group sekali dari sumber, tanpa join produk/hierarki
sales_pcode AS (
    SELECT TRIM(subdist_id)::varchar AS distributor_id,
           TRIM(slsno)::varchar AS sls_id,
           TRIM(custno)::varchar AS outlet_id,
           TRIM(pcode)::varchar AS pcode,
           COALESCE(inv_date, ord_date)::date AS sales_date,
           SUM(inv_qty) AS inv_qty, SUM(inv_val) AS inv_val
    FROM {{ ref('vfsales_det') }}
    WHERE sts = '905' AND inv_val > 0
      AND COALESCE(inv_date, ord_date)::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
    GROUP BY 1, 2, 3, 4, 5
),
-- pcode yang ada di IR (outlet-hari sama) dipertahankan; sisanya dijumlah jadi 1 baris pcode_key = ''
sales_cls AS (
    SELECT s.distributor_id, s.sls_id, s.outlet_id, s.sales_date,
           CASE WHEN i.pcode IS NOT NULL THEN s.pcode ELSE '' END AS pcode_key,
           SUM(s.inv_qty) AS inv_qty, SUM(s.inv_val) AS inv_val
    FROM sales_pcode s
    LEFT JOIN ir_day i
        ON i.distributor_id = s.distributor_id AND i.sls_id = s.sls_id
       AND i.outlet_id = s.outlet_id AND i.pcode = s.pcode AND i.visit_date = s.sales_date
    GROUP BY 1, 2, 3, 4, 5
),
sales_outlet_day AS (
    SELECT distributor_id, outlet_id, sales_date
    FROM sales_cls GROUP BY 1, 2, 3 HAVING SUM(inv_qty) > 0
),

-- GRADING: best grade per outlet-hari (banding menimpa)
gr_visit AS (
    SELECT DISTINCT TRIM(distributor_id)::varchar AS distributor_id,
           TRIM(sls_id)::varchar AS sls_id,
           TRIM(outlet_id)::varchar AS outlet_id,
           visit_date::date AS visit_date
    FROM bift.bronze_grading_ir
    WHERE visit_date::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
),
gr_daily AS (
    SELECT TRIM(g.distributor_id)::varchar AS distributor_id,
           TRIM(g.outlet_id)::varchar AS outlet_id,
           g.visit_date::date AS visit_date,
           CASE
               WHEN bool_or(COALESCE(b.grade::varchar, g.grade::varchar) = 'A') THEN 'A'
               WHEN bool_or(COALESCE(b.grade::varchar, g.grade::varchar) = 'B') THEN 'B'
               WHEN bool_or(COALESCE(b.grade::varchar, g.grade::varchar) = 'C') THEN 'C'
               WHEN bool_or(COALESCE(b.grade::varchar, g.grade::varchar) = 'D') THEN 'D'
               ELSE MIN(COALESCE(b.grade::varchar, g.grade::varchar))
           END AS final_grade,
           MAX(COALESCE(b.kode_ap::varchar, g.kode_ap::varchar)) AS kode_ap
    FROM bift.bronze_grading_ir g
    LEFT JOIN bift.bronze_grading_banding b
        ON TRIM(g.distributor_id)::varchar = TRIM(b.distributor_id)::varchar
       AND TRIM(g.outlet_id)::varchar      = TRIM(b.outlet_id)::varchar
       AND TRIM(g.sls_id)::varchar         = TRIM(b.sls_id)::varchar
       AND TRIM(g.kode_ap)::varchar        = TRIM(b.kode_ap)::varchar
       AND g.visit_date::date              = b.visit_date::date
    WHERE g.visit_date::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
    GROUP BY 1, 2, 3
),

-- NMRC: level salesman-hari
nmrc AS (
    SELECT TRIM(distributor_id)::varchar AS distributor_id,
           TRIM(sls_id)::varchar AS sls_id,
           tgl::date AS d,
           MAX(tgt_call::numeric) AS tgt_call, MAX(tcall_glb::numeric) AS tcall_glb,
           MAX(rcall_kpl::numeric) AS rcall_kpl, MAX(ec_kpl::numeric) AS ec_kpl
    FROM bift.bronze_nmrc_subdetail
    WHERE tgl::date BETWEEN (SELECT d1 FROM rng) AND (SELECT d2 FROM rng)
    GROUP BY 1, 2, 3
),

-- BACKBONE aktivitas outlet harian (sales + IR + grading)
bb AS (
    SELECT distributor_id, sls_id, outlet_id, pcode_key, sales_date AS d FROM sales_cls
    UNION
    SELECT distributor_id, sls_id, outlet_id, pcode, visit_date FROM ir_day
    UNION
    SELECT distributor_id, sls_id, outlet_id, '', visit_date FROM gr_visit
),

-- ========== TIPE BARIS 1: AKTIVITAS ==========
act AS (
    SELECT
        COALESCE(cb.source_schema, fcb.source_schema, sfb.source_schema, 'UNMAPPED') AS source_schema,
        COALESCE(cb.gdiv_id, fcb.gdiv_id, sfb.gdiv_id, 'UNKNOWN_GDIV') AS gdiv_id,
        COALESCE(cb.gdiv_nm, fcb.gdiv_nm, sfb.gdiv_nm, 'UNKNOWN / UNMAPPED') AS gdiv_nm,
        c.yr AS year, c.per AS period, c.wk AS week,
        b.d AS report_date,
        COALESCE(ir.visit_date, gst.visit_date) AS visit_date,
        sal.sales_date AS inv_date,
        COALESCE(cb.sd_id, fcb.sd_id, sfb.sd_id) AS sd_id,
        COALESCE(cb.sd_nm, fcb.sd_nm, sfb.sd_nm) AS sd_nm,
        COALESCE(cb.nsm_id, fcb.nsm_id, sfb.nsm_id) AS nsm_id,
        COALESCE(cb.nsm_nm, fcb.nsm_nm, sfb.nsm_nm) AS nsm_nm,
        COALESCE(cb.grsm_id, fcb.grsm_id, sfb.grsm_id) AS grsm_id,
        COALESCE(cb.grsm_nm, fcb.grsm_nm, sfb.grsm_nm) AS grsm_nm,
        COALESCE(cb.rsm_id, fcb.rsm_id, sfb.rsm_id) AS rsm_id,
        COALESCE(cb.rsm_nm, fcb.rsm_nm, sfb.rsm_nm) AS rsm_nm,
        COALESCE(cb.ss_id, fcb.ss_id, sfb.ss_id) AS ss_id,
        COALESCE(cb.ss_nm, fcb.ss_nm, sfb.ss_nm) AS ss_nm,
        b.distributor_id,
        COALESCE(cb.distributor_nm, fcb.distributor_nm, sfb.distributor_nm) AS distributor_nm,
        b.outlet_id,
        COALESCE(cb.cust_nm, cfb.cust_nm, 'UNKNOWN / UNMAPPED') AS cust_nm,
        COALESCE(cb.city, cfb.city, 'UNKNOWN / UNMAPPED') AS city,
        b.sls_id,
        COALESCE(cb.sls_nm, fcb.sls_nm, sfb.sls_nm, 'UNKNOWN / UNMAPPED') AS sls_nm,
        NULLIF(b.pcode_key, '') AS pcode,
        pg.pcode_nm, pg.subbrand_id, pg.subbrand_nm, pg.cat_id, pg.cat_nm,
        COALESCE(cb.salesforce_id, fcb.salesforce_id, sfb.salesforce_id) AS salesforce_id,
        COALESCE(cb.salesforce_nm, fcb.salesforce_nm, sfb.salesforce_nm) AS salesforce_nm,
        COALESCE(cb.gsalesforce_id, fcb.gsalesforce_id, sfb.gsalesforce_id) AS gsalesforce_id,
        COALESCE(cb.gsalesforce_nm, fcb.gsalesforce_nm, sfb.gsalesforce_nm) AS gsalesforce_nm,
        COALESCE(cb.group_channel_id, fcb.group_channel_id) AS group_channel_id,
        COALESCE(cb.group_channel_nm, fcb.group_channel_nm) AS group_channel_nm,
        pg.div_id, pg.div_nm,
        COALESCE(gst.final_grade, 'UNVISITED / UNGRADED') AS grade,
        COALESCE(ir.kode_ap, gst.kode_ap, 'N/A') AS kode_ap,
        COALESCE(ir.total_facing, 0) AS facing_qty,
        0 AS is_cb_master,
        0::numeric AS tgt_call_nmrc, 0::numeric AS tcall_glb_nmrc,
        0::numeric AS rcall_kpl_nmrc, 0::numeric AS ec_kpl_nmrc,
        CASE WHEN ROW_NUMBER() OVER (PARTITION BY b.distributor_id, b.outlet_id, b.d
                                     ORDER BY b.sls_id, b.pcode_key) = 1
             THEN 1 ELSE 0 END AS is_first_outlet_day,
        CASE WHEN ir.pcode IS NOT NULL THEN 1 ELSE 0 END AS is_ir_detected,
        COALESCE(sal.inv_qty, 0) AS inv_qty,
        COALESCE(sal.inv_val, 0) AS inv_val,
        CASE WHEN COALESCE(sal.inv_qty, 0) > 0 THEN 1 ELSE 0 END AS is_ec_transaction,
        CASE WHEN ir.pcode IS NOT NULL THEN 1 ELSE 0 END AS is_ec_display,
        -- AND: ada sales dan IR di outlet-hari yang sama (ganti ke OR jika definisinya begitu)
        CASE WHEN sod.outlet_id IS NOT NULL AND iod.outlet_id IS NOT NULL THEN 1 ELSE 0 END AS is_ec_avis,
        CASE
            WHEN ir.pcode IS NOT NULL AND COALESCE(sal.inv_qty, 0) > 0
                THEN '1. IR Terdeteksi & Ada Transaksi'
            WHEN ir.pcode IS NOT NULL
                THEN '2. IR Terdeteksi & TANPA Transaksi (Anomali IR)'
            WHEN COALESCE(sal.inv_qty, 0) > 0
                THEN '3. Tidak Ada di Tabel IR & Ada Transaksi (Uncovered Sales)'
            ELSE '5. Grading Only (tanpa produk)'
        END AS anomaly_status,
        CASE
            WHEN cb.outlet_id IS NOT NULL THEN 'MAPPED_CB'
            WHEN fcb.outlet_id IS NOT NULL THEN 'FALLBACK_FCUSTSLS'
            WHEN sfb.sls_id IS NOT NULL OR cfb.outlet_id IS NOT NULL THEN 'FALLBACK_MASTER'
            ELSE 'UNMAPPED'
        END AS mapping_status,
        CASE
            WHEN cb.outlet_id IS NULL
             AND fcb.outlet_id IS NULL
             AND sfb.sls_id IS NULL
             AND cfb.outlet_id IS NULL
            THEN 1 ELSE 0
        END AS is_unmapped
    FROM bb b
    JOIN cal c ON b.d = c.cdate
    LEFT JOIN cb
        ON cb.yr = c.yr AND cb.per = c.per
       AND cb.distributor_id = b.distributor_id
       AND cb.sls_id = b.sls_id AND cb.outlet_id = b.outlet_id
    LEFT JOIN fcust_fb fcb
        ON cb.outlet_id IS NULL
       AND fcb.yr = c.yr AND fcb.per = c.per
       AND fcb.distributor_id = b.distributor_id
       AND fcb.sls_id = b.sls_id AND fcb.outlet_id = b.outlet_id
    LEFT JOIN sls_fb sfb
        ON COALESCE(cb.sls_nm, fcb.sls_nm) IS NULL
       AND sfb.distributor_id = b.distributor_id
       AND sfb.sls_id = b.sls_id
    LEFT JOIN cust_fb cfb
        ON cb.cust_nm IS NULL
       AND cfb.distributor_id = b.distributor_id
       AND cfb.outlet_id = b.outlet_id
    LEFT JOIN pg ON pg.pcode = NULLIF(b.pcode_key, '')
    LEFT JOIN sales_cls sal
        ON sal.distributor_id = b.distributor_id AND sal.sls_id = b.sls_id
       AND sal.outlet_id = b.outlet_id AND sal.pcode_key = b.pcode_key AND sal.sales_date = b.d
    LEFT JOIN ir_day ir
        ON ir.distributor_id = b.distributor_id AND ir.sls_id = b.sls_id
       AND ir.outlet_id = b.outlet_id AND ir.pcode = b.pcode_key AND ir.visit_date = b.d
    LEFT JOIN gr_daily gst
        ON gst.distributor_id = b.distributor_id AND gst.outlet_id = b.outlet_id AND gst.visit_date = b.d
    LEFT JOIN sales_outlet_day sod
        ON sod.distributor_id = b.distributor_id AND sod.outlet_id = b.outlet_id AND sod.sales_date = b.d
    LEFT JOIN ir_outlet_day iod
        ON iod.distributor_id = b.distributor_id AND iod.outlet_id = b.outlet_id AND iod.visit_date = b.d
),

-- ========== TIPE BARIS 2: CB (DENOMINATOR) ==========
cb_rows AS (
    SELECT
        COALESCE(cb.source_schema, 'UNMAPPED'),
        COALESCE(cb.gdiv_id, 'UNKNOWN_GDIV'),
        cb.gdiv_nm,
        p.yr, p.per, p.first_wk,
        p.period_start, NULL::date, NULL::date,
        cb.sd_id, cb.sd_nm, cb.nsm_id, cb.nsm_nm, cb.grsm_id, cb.grsm_nm,
        cb.rsm_id, cb.rsm_nm, cb.ss_id, cb.ss_nm,
        cb.distributor_id, cb.distributor_nm,
        cb.outlet_id, cb.cust_nm, cb.city,
        cb.sls_id, COALESCE(cb.sls_nm, 'UNKNOWN / UNMAPPED'),
        NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar,
        cb.salesforce_id, cb.salesforce_nm, cb.gsalesforce_id, cb.gsalesforce_nm,
        cb.group_channel_id, cb.group_channel_nm,
        NULL::varchar, NULL::varchar,
        'UNVISITED / UNGRADED', 'N/A', 0,
        1,
        0, 0, 0, 0,
        0,
        0, 0, 0, 0, 0, 0,
        'CB',
        'MAPPED_CB',
        0
    FROM cb
    JOIN pstart p ON p.yr = cb.yr AND p.per = cb.per
    -- default: semua CB masuk. Untuk hanya yang aktif: --vars '{cb_only_active: true}'
    {% if var('cb_only_active', false) %} WHERE COALESCE(cb.flag_terminate, 'N') = 'N' {% endif %}
),

-- ========== TIPE BARIS 3: TARGET CALL (1 baris per salesman-hari) ==========
target_rows AS (
    SELECT
        COALESCE(s.source_schema, sfb.source_schema, 'UNMAPPED'),
        COALESCE(s.gdiv_id, sfb.gdiv_id, 'UNKNOWN_GDIV'),
        COALESCE(s.gdiv_nm, sfb.gdiv_nm, 'UNKNOWN / UNMAPPED'),
        c.yr, c.per, c.wk,
        n.d, NULL::date, NULL::date,
        COALESCE(s.sd_id, sfb.sd_id), COALESCE(s.sd_nm, sfb.sd_nm),
        COALESCE(s.nsm_id, sfb.nsm_id), COALESCE(s.nsm_nm, sfb.nsm_nm),
        COALESCE(s.grsm_id, sfb.grsm_id), COALESCE(s.grsm_nm, sfb.grsm_nm),
        COALESCE(s.rsm_id, sfb.rsm_id), COALESCE(s.rsm_nm, sfb.rsm_nm),
        COALESCE(s.ss_id, sfb.ss_id), COALESCE(s.ss_nm, sfb.ss_nm),
        n.distributor_id, COALESCE(s.distributor_nm, sfb.distributor_nm),
        NULL::varchar, NULL::varchar, NULL::varchar,
        n.sls_id, COALESCE(s.sls_nm, sfb.sls_nm, 'UNKNOWN / UNMAPPED'),
        NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar, NULL::varchar,
        COALESCE(s.salesforce_id, sfb.salesforce_id), COALESCE(s.salesforce_nm, sfb.salesforce_nm),
        COALESCE(s.gsalesforce_id, sfb.gsalesforce_id), COALESCE(s.gsalesforce_nm, sfb.gsalesforce_nm),
        NULL::varchar, NULL::varchar,
        NULL::varchar, NULL::varchar,
        'UNVISITED / UNGRADED', 'N/A', 0,
        0,
        n.tgt_call, n.tcall_glb, n.rcall_kpl, n.ec_kpl,
        0,
        0, 0, 0, 0, 0, 0,
        'TARGET',
        CASE
            WHEN s.sls_id IS NOT NULL THEN 'MAPPED_CB'
            WHEN sfb.sls_id IS NOT NULL THEN 'FALLBACK_MASTER'
            ELSE 'UNMAPPED'
        END,
        CASE WHEN s.sls_id IS NULL AND sfb.sls_id IS NULL THEN 1 ELSE 0 END
    FROM nmrc n
    JOIN cal c ON n.d = c.cdate
    LEFT JOIN sls_cb s
        ON s.yr = c.yr AND s.per = c.per
       AND s.distributor_id = n.distributor_id AND s.sls_id = n.sls_id
    LEFT JOIN sls_fb sfb
        ON s.sls_id IS NULL
       AND sfb.distributor_id = n.distributor_id AND sfb.sls_id = n.sls_id
)

SELECT * FROM act
UNION ALL
SELECT * FROM cb_rows
UNION ALL
SELECT * FROM target_rows