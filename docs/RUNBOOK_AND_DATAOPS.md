# Dependency Risk Mart — Runbook, DataOps, SLI/SLO, Performance & Cost (G6)

Versi 1.0 · 9 Desember 2026 · disiapkan dengan bantuan AI, direview dan dimiliki kelompok.

Dokumen ini menjadi panduan operasional harian, penanganan kegagalan, baseline kinerja, dan trade-off sumber daya/biaya untuk **Dependency Risk Mart** (Kriteria 8 & 12 UAS).

---

## 1. SLI / SLO dan Target Operasional

| Signal | SLI (Cara Mengukur) | SLO Target | Sumber Bukti Otomatis | Hasil Observasi Terbaru (`EV-G6-01`, 9 Des 2026) |
|---|---|---|---|---|
| **Data Freshness** | `ops.freshness_log.age_hours` (selisih waktu sejak `max(last_success_at)` per `source_system`) | ≤ 24 jam per sumber (`slo_status = 'MET'`) | `ops.freshness_log` (diisi `wf_06_reconcile`) | **9/9 sumber `MET`** (`0.0 – 1.0 jam`) |
| **Pipeline Reliability** | Rasio DAG run `dep_risk` berstatus `SUCCESS` (termasuk setelah auto-retry Airflow) | ≥ 95% run terjadwal per minggu | Airflow Grid/Logs + `ops.pipeline_runs` | **12/12 task `SUCCESS`** (`scheduled__2026-12-08T20:17:00+00:00`) |
| **Quality Gate Integrity** | Jumlah baris gagal pada rule `CRITICAL` (`DQ-VER-01`, `DQ-PKG-01`, `DQ-VUL-01`, `DQ-MAN-02`) | `0` kegagalan `CRITICAL` lolos ke mart | `dq.scorecard`, `dq.quarantine`, `wf_04_dq_quality_gate` | **0 CRITICAL** (12/12 rule lulus target; 19 baris WARNING/INFO terdokumentasi) |
| **Mart Reconciliation** | Delta `REC-ROW-01` (stg vs fact snapshot) dan `REC-SUM-01` (stg vs fact exposure) | `0` delta yang tidak dijelaskan karantina | `ops.reconciliation` + `wf_06_reconcile` | **Delta = 0** (`1.703 = 1.703` deps, `252 = 252` exposures) |
| **Recovery Time (MTTR)** | Durasi pemulihan dari transient API failure sampai task retry hijau | ≤ 15 menit (retry delay Airflow = 5 menit) | Airflow scheduler logs (`EV-G6-01`) | **`ingest_osv` pulih dalam ~5,5 mnt**, **`ingest_github` pulih & lanjut tanpa duplikat** |

---

## 2. Runbook Operasional Harian

### 2.1 Menyalakan & Memeriksa Sistem
```powershell
.\scripts\lab.ps1 init                # sekali per perangkat (membuat .env acak, tidak di-commit)
.\scripts\lab.ps1 up core             # PostgreSQL 16 + Hop Workbench + CloudBeaver
.\scripts\lab.ps1 apply-sql           # idempoten; wajib jika volume DB sudah ada sebelumnya
.\scripts\lab.ps1 up orchestration    # Airflow 3 (http://localhost:8086)
.\scripts\lab.ps1 up bi               # Apache Superset (http://localhost:8088)
.\scripts\lab.ps1 preflight           # cek status container, 9 endpoint, dan Hop CLI
```

### 2.2 Menjalankan Pipeline Secara Normal
- **Terjadwal otomatis (Airflow)**: DAG `dep_risk` berjalan harian pukul **03:17 WIB** (`17 20 * * *` UTC — sengaja di luar menit `XX:00` sesuai aturan Packagist).
- **Manual / Demo Cepat** (setelah data lokal segar `< 23 jam`, berkat TTL-skip ADR-09):
  - Trigger DAG `dep_risk` di Airflow UI (`http://localhost:8086`) — sumber `PYPI`/`NPM`/`PACKAGIST`/`DEPSDEV`/`GITHUB` yang sudah segar `< 23 jam` dilewati otomatis; `MANIFEST`, `OSV`, `KEV`, `EPSS`, dan `wf_02..wf_06` tetap jalan live (~1–2 menit).
  - Atau via CLI untuk satu sumber: `.\scripts\lab.ps1 ingest kev`, `.\scripts\lab.ps1 ingest manifest`.

### 2.3 Prosedur Penanganan Kegagalan (Failure & Recovery)

| Skenario Kegagalan | Gejala di Log / DB | Prosedur Penanganan (Runbook) |
|---|---|---|
| **1. Transient Network / HTTP 5xx saat API Ingestion** | `ops.pipeline_runs.status = 'PARTIAL'` atau `'FAILED'`; task Airflow masuk `up_for_retry` | **Otomatis**: Hop menjalankan cabang *Publish partial → Abort* sehingga respons yang sudah berhasil tersimpan ke `raw.api_response` & `ops.load_log`. Airflow mengulang otomatis setelah **5 menit** (max 2× retry) dengan `RUN_ID` yang sama — hanya mengambil request yang belum `SUCCESS`. |
| **2. GitHub Rate Limit (HTTP 403 / 429)** | `ops.load_log.message` mencatat `ratelimit-remaining` dan `retry-after`; workflow `wf_01_api_to_raw_github` abort | Cek `GITHUB_TOKEN` di `.env` (fine-grained, public repo read-only, 5.000 req/jam). Jika expired/kosong, perbarui `.env`, jalankan `.\scripts\lab.ps1 up orchestration`, lalu klik **Clear** pada task `ingest_github` di Airflow UI. |
| **3. Quality Gate Gagal (`wf_04` Exit 1 — CRITICAL)** | `dq.quarantine` berisi record `OPEN` dengan `severity = 'CRITICAL'` (mis. `DQ-VER-01` versi palsu atau `DQ-MAN-02` lockfile gagal parse); `build_mart` diblokir | 1) Cek `SELECT * FROM dq.quarantine WHERE resolution_status = 'OPEN' AND severity = 'CRITICAL';`<br>2) Perbaiki lockfile sumber atau data registry.<br>3) Tandai record lama `resolution_status = 'REPROCESSED'` setelah perbaikan.<br>4) Jalankan ulang `wf_02..wf_06` (atau Clear task mulai dari `raw_to_staging` di Airflow). Terbukti di `TEST-06` & `TEST-14`. |
| **4. Reconciliation Mart Gagal (`wf_06` Exit 1)** | `ops.assert_mart_reconciled` melempar exception `REC-ROW-01` / `REC-SUM-01` `FAIL` | Cek `SELECT * FROM ops.reconciliation WHERE run_id = '<RUN_ID>' AND status = 'FAIL';` dan `ops.snapshot_context`. Pastikan `wf_05` dan `wf_06` memakai **`RUN_ID` baru yang sama**, lalu jalankan ulang `wf_05` dan `wf_06`. Terbukti di `TEST-16`. |
| **5. Backfill Tanggal Snapshot Lampau** | Perlu membangun ulang snapshot untuk tanggal tertentu (`YYYY-MM-DD`) | Jalankan `wf_05` & `wf_06` dengan **`RUN_ID` baru** + parameter `-p RUN_ID=BACKFILL-YYYYMMDD,SNAPSHOT_DATE=YYYY-MM-DD`. `ops.snapshot_context` mengunci tanggal per `RUN_ID`; `dim_package` SCD2 menjaga atribut historis (`REG-SCD`). Catatan: backfill memakai data staging saat ini (limitation terdokumentasi di ADR-06). |

---

## 3. Klasifikasi Insiden & Log Insiden

| Level | Kriteria | SLA Respon (Simulasi) | Contoh |
|---|---|---|---|
| **SEV-1 (Security/Leak)** | Kebocoran kredensial, token, atau data private ke Git/output | Segera (< 1 jam): revoke/rotate secret, hapus dari tracking | **`INC-01`** (19 Nov 2026: `.env.backup` ter-commit di `4818079`; ditangani 25 Nov di `c93ff18`, `.gitignore` `.env*`, dan cek otomatis di `validate_package.py`) |
| **SEV-2 (Pipeline Down)** | `quality_gate` CRITICAL atau semua retry Airflow habis sehingga freshness > 24 jam | ≤ 4 jam sebelum jam kerja berikutnya | Token GitHub kedaluwarsa atau lockfile rusak (`DQ-MAN-02`) |
| **SEV-3 (Degraded / Warning)** | Peringatan DQ (`DQ-REPO-01`, `DQ-VUL-02`) atau selisih antar-sumber (`REC-ADV-01`) | Review mingguan saat triage | Repo 404 (`substack/minimist`), 1 CVE ditolak EPSS (`CVE-2023-5129`) |

### Bukti Kegagalan & Pemulihan Nyata (`EV-G6-01`, `TEST-08`)
Pada eksekusi penuh Airflow DAG `scheduled__2026-12-08T20:17:00+00:00` (9 Desember 2026), dua kegagalan jaringan transien benar-benar terjadi dan pulih otomatis tanpa intervensi manual:
1. **`ingest_osv`**: percobaan 1 (`11:42:55–11:43:23 WIB`) masuk `up_for_retry` → Airflow auto-retry setelah 5 menit (`11:48:24 WIB`) → **SUCCESS** dalam `11,85 detik` (2 querybatch + 31 advisory baru).
2. **`ingest_github`**: percobaan 1 (`12:14:49–12:31:35 WIB`) berhasil menyimpan **554 repo** (`536 new`) lewat *Publish partial* lalu masuk `up_for_retry` → Airflow auto-retry setelah 5 menit (`12:36:36 WIB`) → melanjutkan sisa **413 repo** (`401 new`, `0 duplikat`) → **SUCCESS** (`12:43:37 WIB`), lalu seluruh downstream (`raw_to_staging` → `reconcile_and_freshness`) selesai **SUCCESS** dalam 82 detik.

---

## 4. Baseline Kinerja (Measured Baseline) & Trade-off Sumber Daya/Biaya

### 4.1 Pengukuran Baseline Nyata (`EV-G6-01`, 4 Aplikasi, 1.703 Dependencies, `raw<=8502`)

| Tahap / Task Airflow | Volume Kerja | Durasi Terukur (Cold Full Run) | Estimasi Durasi (Warm Incremental TTL 23 Jam) | Bottleneck Utama |
|---|---|---|---|---|
| `ingest_kev` | 1 katalog (1.815 CVE) | 36,1 dtk | ~15–30 dtk | Network GET + JSONB |
| `load_manifests` | 5 file GitHub + 1 `bun.lock` lokal | 44,0 dtk | ~15–30 dtk | Hop JVM startup + GET |
| `ingest_osv` | 2 POST querybatch + 31 advisory | 11,9 dtk (try 2) | ~15–30 dtk | Watermark `modified` |
| `ingest_epss` | 5 batch (357 CVE) | 32,0 dtk | ~15–30 dtk | 1 s/batch |
| `ingest_registry` | 1.451 req (1.316 npm, 90 Packagist, 45 PyPI) | **23 mnt 28 dtk** | **~5 dtk** *(skip < 23 jam)* | **Throttle wajib npm 1 req/s** |
| `ingest_depsdev` | 2.401 req (2.012 ver + 389 proj) | **8 mnt 17 dtk** | **~5 dtk** *(skip < 23 jam)* | 0,2 s/req + latency |
| `ingest_github` | 967 repo (554 + 413 retry) | **23 mnt 49 dtk** *(+5 mnt retry)* | **~5 dtk** *(skip < 23 jam)* | **Throttle GitHub 1 req/s** |
| `raw_to_staging` | 8.502 raw rows → 19 tabel `stg.*` | 3,9 dtk | ~4 dtk | SQL JSONB parsing |
| `identity_crosswalk` | 1.452 paket, 501 vuln | 8,4 dtk | ~8 dtk | SQL MDM upsert |
| `quality_gate` | 12 aturan DQ (`1.703` deps) | 17,5 dtk | ~17 dtk | SQL checks + commit |
| `build_mart` | **536.131 rows in** + SCD2 Hop | 40,8 dtk (`16,96s` SQL/SCD2) | ~40 dtk | `dim_package_version` + SCD2 |
| `reconcile_and_freshness` | 1.656 `REC-ADV-01` + mart + freshness | 11,7 dtk | ~12 dtk | Set comparison SQL |
| **Total End-to-End** | **9 sumber, 4 aplikasi, 1.703 deps** | **~62 menit** *(termasuk retry)* | **~2–3 menit** *(sumber harian + transform)* | Rate limit eksternal |

### 4.2 Trade-off Sumber Daya dan Biaya (Proportional Analysis)
- **Lingkungan saat ini (Local Docker Compose, biaya cloud = Rp 0)**:
  - Stack dirampingkan dari 13+ service paket dosen menjadi **5 service saja** (`postgres`, `workbench`, `cloudbeaver`, `airflow`, `superset`), menghemat RAM > 6 GB (tidak menyalakan Kafka, Flink, Spark, MinIO, OpenMetadata yang tidak dibutuhkan untuk workload batch 11–50 MB).
  - Raw disimpan sebagai `JSONB` di PostgreSQL 16 (ADR-01), bukan Object Storage terpisah, karena ukuran volume total (`8.502` payload ≈ < 80 MB) masih sangat kecil untuk PostgreSQL dan memudahkan rekonsiliasi SQL langsung.
- **Trade-off Kecepatan vs Kepatuhan (Rate Limit)**:
  - Durasi cold run ~55–62 menit adalah **trade-off kepatuhan yang disengaja**: npm melarang crawler > 1 req/s dan GitHub membatasi secondary rate limit. Untuk jadwal batch harian pukul **03:17 WIB** dengan SLO **24 jam**, durasi < 1 jam masih menyisakan margin > 23 jam.
  - Penambahan **23-hour Freshness TTL Skip (ADR-09)** memangkas re-run / demo dalam hari yang sama dari ~55 menit menjadi **~2–3 menit** tanpa melanggar rate limit dan tanpa mengorbankan pembaruan harian OSV/KEV/EPSS.
- **Estimasi Jika Dipindah ke Cloud (Proyeksi Skala Kecil)**:
  - 1 VM kecil (2 vCPU, 8 GB RAM, 50 GB SSD — e.g. e2-standard-2 / t3.large) cukup untuk seluruh stack (~USD 40–60/bulan) atau Managed Postgres + Cloud Composer/Airflow ringan jika naik ke skala produksi (belum diimplementasikan; status saat ini **non-production local lab**).
