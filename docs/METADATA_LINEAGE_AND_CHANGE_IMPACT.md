# Dependency Risk Mart — Metadata, Lineage & Change-Impact Analysis (G5/G6)

Versi 1.0 · 9 Desember 2026 · disiapkan dengan bantuan AI, direview dan dimiliki kelompok.

Dokumen ini melengkapi sheet `Data_Contract`, `Mapping_Lineage`, dan `Governance` pada Evidence Workbook untuk memenuhi **Kriteria 6 UAS** (penelusuran *upstream-to-downstream*, skenario *change-impact*, dan pembedaan metadata manual vs otomatis).

---

## 1. Penelusuran Upstream-to-Downstream (End-to-End Trace)

Contoh kasus nyata dari eksekusi `EV-G6-01` (9 Desember 2026, `RUN_ID = scheduled__2026-12-08T20:17:00+00:00`): melacak satu paket rentan di aplikasi **`realworld-flask`** hingga muncul di dashboard Superset (`KPI-01` & `KPI-06` / Action List P1).

```text
[1. SOURCE]
  • SRC-01: GitHub raw gothinkster/flask-realworld-example-app @ 4b95fb2 (Pipfile.lock + Pipfile)
  • SRC-02A: PyPI JSON API -> GET /pypi/werkzeug/json (tanggal rilis & versi terbaru)
  • SRC-03: OSV.dev -> POST /v1/querybatch (exact version) + GET /v1/vulns/{id}
  • SRC-06/07: CISA KEV catalog + FIRST EPSS API (konteks eksploitasi CVE)
        │  Hop: wf_01_repo_to_raw_manifest, wf_01_api_to_raw_registry/osv/kev/epss
        ▼
[2. RAW — raw.api_response (JSONB, append-only, SHA-256)]
  • source_system='MANIFEST', request_key='realworld-flask/Pipfile.lock' & 'realworld-flask/Pipfile'
  • source_system='PYPI', request_key='werkzeug'
  • source_system='OSV', endpoint='querybatch' (request_body menyimpan urutan query!) + endpoint='vuln'
  • source_system='KEV' & 'EPSS' -> payload JSON utuh; deduplikasi payload_sha256
        │  Hop: wf_02_raw_to_stg -> stg.refresh_all()
        ▼
[3. STAGING — 19 tabel stg.*]
  • stg.manifest_entries() mem-parse Pipfile.lock + Pipfile -> stg.manifest_dependency
    (project_id='realworld-flask', package_key='PYPI:werkzeug', version_used='0.14.1', is_dev=false, is_direct=true)
  • stg.pypi_release_file -> tanggal rilis UTC tiap versi (dipakai untuk libyears & patch lag)
  • stg.osv_exposure + stg.osv_vulnerability + stg.osv_alias + stg.osv_range_event (fixed version)
  • stg.kev_vulnerability + stg.epss_score
        │  Hop: wf_03_stg_to_mdm -> mdm.refresh_package_identity(), mdm.refresh_vuln_identity()
        ▼
[4. MDM CROSSWALK — mdm.*]
  • mdm.package_identity: menyatukan nama PyPI + URL repo dari PyPI/deps.dev/GitHub -> repo_key_canonical
  • mdm.vuln_identity: menggabungkan alias GHSA/PYSEC/CVE menjadi 1 vuln_key (CVE terkecil) + severity_final
    (Pada run EV-G6-01: 574 baris OSV exposure -> 432 vulnerability unik, membuang 142 duplikat alias)
        │  Hop: wf_04_dq_quality_gate -> dq.run_checks() -> dq.assert_gate()
        ▼
[5. QUALITY GATE — dq.*]
  • DQ-MAN-02 (CRITICAL): realworld-flask menghasilkan 45 deps (PASS)
  • DQ-VER-01 (CRITICAL): versi terpasang ditemukan di daftar rilis PyPI (1.703/1.703 PASS)
  • DQ-VUL-01 (CRITICAL) & DQ-KEV-01 / DQ-EPSS-01: PASS; 0 CRITICAL -> gate terbuka
        │  Hop: wf_05_stg_to_mart -> mart.refresh_dims() -> pl_05_dim_package_scd2.hpl -> mart.refresh_facts()
        ▼
[6. ANALYTICAL MART — mart.* (Star Schema)]
  • mart.dim_project (project_bk='realworld-flask', is_active=true)
  • mart.dim_package (SCD Type 2 via Hop DimensionLookup: valid_from, valid_to, is_current)
  • mart.fact_vulnerability_exposure (grain: date_sk, project_sk, package_version_sk, vulnerability_sk)
    menghitung fix_available, patch_lag_days, in_kev, epss_score, dan priority ('P1' jika HIGH/CRITICAL atau KEV atau EPSS>=0.1)
  • mart.fact_dependency_snapshot (grain: date_sk, project_sk, package_version_sk) menghitung libyears & unique_vulns
        │  Hop: wf_06_reconcile -> ops.reconcile() + ops.reconcile_mart() + ops.record_freshness()
        ▼
[7. RECONCILIATION & SERVING — ops.* & semantic.*]
  • REC-ROW-01: realworld-flask 45 staged = 45 fact rows (PASS, delta 0)
  • REC-SUM-01: realworld-flask 63 staged exposures = 63 fact rows (PASS, delta 0)
  • semantic.v_kpi (hanya role analyst_ro): realworld-flask -> KPI-01 = 50 vulns, KPI-06 = 24 P1 pairs
  • Superset Dashboard (modules/superset/dashboard_deprisk.zip, koneksi analyst_ro):
    menampilkan Big Number KPI-01/06, Bar Chart Q1, dan tabel Action List · Fix Queue (P1 First).
```

**Verifikasi Independen**: `workspace/python/verify_kpis.py` membaca ulang langsung dari `raw.api_response` (tanpa lewat `stg`/`mdm`/`mart`), melakukan union-find alias sendiri, dan membandingkan hasilnya terhadap `semantic.v_kpi` (toleransi `0` untuk KPI-01/KPI-06, `0.05` tahun untuk KPI-03).

---

## 2. Skenario Change-Impact (Dampak Perubahan)

### Skenario A — Perubahan Aturan Bisnis: Menurunkan Ambang `EPSS` untuk Prioritas P1 dari `0.10` ke `0.05`
Misalkan tim keamanan (konsumen) memutuskan bahwa CVE dengan probabilitas eksploitasi EPSS ≥ 5% (`0.05`) sudah harus masuk antrian prioritas **P1** (bukan ≥ 10% / `0.10`).

| Komponen Terdampak | Lokasi File / Objek | Dampak Perubahan | Cara Validasi Sebelum Rilis |
|---|---|---|---|
| **Logika Prioritas Mart** | `sql/postgres-init/05-dep-mart.sql` (`mart.priority()`, `semantic.v_app_vuln_exposure`) | Lebih banyak exposure `MODERATE`/`LOW` pada paket runtime naik dari P3 → P1 (dan dev P4 → P2); angka `KPI-06` (`p1_pairs`) meningkat. | Jalankan `tests/mart_regressions.sql` (update ekspektasi 6 kasus matriks prioritas). |
| **Independent KPI Verifier** | `workspace/python/verify_kpis.py` (konstanta `0.1`) | Jika tidak ikut diubah, `verify_kpis.py` akan **GAGAL (delta ≠ 0)** pada `KPI-06` — berfungsi sebagai pengaman anti-drift! | Update konstanta di `verify_kpis.py` & jalankan `python -m unittest discover -s tests`. |
| **Data Contract & KPIs** | `docs/03_..._Workbook_DepRisk_v0.1.xlsx` (`KPIs!F12`, `ADR-07`) | Definisi bisnis `KPI-06` dan ADR-07 harus diperbarui dengan tanggal berlaku & persetujuan owner. | Review PR oleh anggota lain sebelum merge. |
| **Dashboard Superset** | `modules/superset/dashboard_deprisk.zip` (`KPI-06`, `v_fix_queue`) | **Tidak perlu ubah SQL/chart di Superset** karena Superset membaca view `semantic.v_kpi` & `semantic.v_fix_queue` (decoupled via semantic layer). | Refresh dashboard & bandingkan angka dengan `semantic.v_kpi`. |
| **Histori Snapshot** | `mart.fact_vulnerability_exposure` | Snapshot tanggal sebelumnya tidak berubah kecuali dilakukan backfill sengaja; dokumentasikan perubahan definisi KPI agar tren tidak disalahartikan. | Catat tanggal perubahan pada *Evidence_Index* & *ADR-07*. |

### Skenario B — Perubahan Schema Upstream (Terjadi Nyata di WP2: PyPI `info.project_urls: null`)
- **Kejadian nyata**: Saat live ingestion `WP2-LIVE-1`, beberapa paket PyPI (`jsonify`, `unidecode`) mengembalikan `"project_urls": null` (JSON null, bukan SQL NULL), membuat `jsonb_each_text(COALESCE(..., '{}'))` gagal dan menyebabkan `ingest_github` menerima 0 request.
- **Dampak & Penelusuran**: Karena `ops.v_ingest_request` (`06-dep-ingest.sql`) dan `stg.refresh_pypi()` (`04-dep-staging.sql`) sama-sama mem-parse `project_urls`, keduanya harus dilindungi dengan `CASE jsonb_typeof(...) WHEN 'object' THEN ... ELSE '{}' END`.
- **Pencegahan regresi permanen**: Ditambahkan regression test `null_project_urls` di `tests/mart_regressions.sql` sehingga perubahan serupa tidak akan terulang.

---

## 3. Pembedaan Metadata Manual vs Metadata Otomatis

Sesuai syarat Kriteria 6 UAS, proyek memisahkan secara tegas metadata yang **didokumentasikan manual (governed design)** dan metadata yang **dipanen/dicatat otomatis saat runtime (operational & technical metadata)**:

| Kategori | Metadata Manual (Dikelola Tim) | Metadata Otomatis (Dihasilkan Sistem saat Runtime) |
|---|---|---|
| **Inventaris & Kontrak** | Sheet `Sources`, `Data_Contract` (25+ CDE), `Governance` (klasifikasi, retensi, owner/steward), `ADR-01..09`, `RISK_MODEL_DEPRISK.md` | `ops.source_inventory`, `ops.endpoint_registry`, `ops.app_inventory` (metadata yang menggerakkan pipeline Hop secara langsung), `workspace/metadata-export.json` |
| **Lineage & Transformasi** | Sheet `Mapping_Lineage`, diagram `architecture_deprisk.mmd`/`.png`, dokumen ini | File XML Hop (`.hpl`/`.hwf`), DAG Airflow (`dep_risk_dag.py`), `ops.step_log` (`source_table`, `target_table`, `rows_in`, `rows_out`, `rows_rejected`, `data_version = 'raw<=N'`) |
| **Kualitas & Rekonsiliasi** | Sheet `DQ_Rules`, `Tests` (precondition, expected result), `Milestones`, `Contributions` | `dq.scorecard` (hitung otomatis tiap run), `dq.quarantine` (record gagal + payload JSONB), `ops.reconciliation` (delta per scope), `ops.v_wb_dq_results` & `ops.v_wb_reconciliation` |
| **Operasional & Freshness** | `RUNBOOK_AND_DATAOPS.md`, `INC-01` incident log | `ops.pipeline_runs`, `ops.load_log` (watermark & status per request key), `ops.snapshot_context`, `ops.freshness_log` (SLO `MET`/`BREACHED`), Airflow scheduler/task logs |
| **Identitas (MDM)** | Aturan resolusi di ADR-03 (CVE key) & ADR-04 (GitHub canonical repo) | `mdm.package_identity` (`repo_match`: `ALL_EQUAL` / `RESOLVED_BY_GITHUB` / `CONFLICT` / `SINGLE_SOURCE`), `mdm.vuln_identity` (`vuln_key`, `severity_final`) |
