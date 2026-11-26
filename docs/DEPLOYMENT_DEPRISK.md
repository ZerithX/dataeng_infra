# Deployment SQL DepRisk ke database utama

## Lingkungan dan target

Panduan berlaku untuk Docker Compose bawaan repository di Windows PowerShell 5.1/7 serta
Linux/Git Bash. Target helper adalah service `postgres`, database `labdata`, user `labuser`.
Python, Java, Hop, dan client PostgreSQL dijalankan di container; host memerlukan Git dan Docker Compose.
Seluruh perintah dijalankan dari root repository yang berisi `compose.yaml`.

Setiap perangkat membuat `.env` sendiri dari template melalui `init`. Untuk volume existing,
gunakan konfigurasi dan kredensial project tersebut. Nama project (`LAB_NAME`) menentukan volume lokal;
branch Git baru tidak membuat database terpisah. Port default tersedia pada [README](../README.md#isi-lab)
dan dapat disesuaikan melalui nama variabel pada [template environment](../.env.example).

SQL di `sql/postgres-init/` otomatis berjalan ketika volume PostgreSQL pertama dibuat.
`apply-sql` menerapkan definisi terbaru ke database existing. Pengisian mart adalah langkah berikutnya.

## 1. Ambil main dan buat branch baru

Mulai dengan [clone repository](../README.md#1-clone-dan-buat-branch-baru) bila belum tersedia.
Simpan perubahan lokal sebelum berpindah branch. Ambil kode terbaru, lalu buat branch sebelum deployment.

**PowerShell:**

```powershell
git fetch origin main
if ($LASTEXITCODE -ne 0) { throw 'Gagal mengambil origin/main' }
$branch = 'chore/deploy-mart-sql-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
git switch --no-track -c $branch origin/main
if ($LASTEXITCODE -ne 0) { throw 'Gagal membuat branch deployment' }
```

**Linux / Git Bash:**

```bash
git fetch origin main &&
git switch --no-track -c "chore/deploy-mart-sql-$(date +%Y%m%d-%H%M%S)" origin/main
```

Nama bertimestamp memungkinkan pekerjaan deployment berikutnya memakai branch baru.

## 2. Siapkan environment

| Kondisi | Urutan |
| --- | --- |
| Belum ada `.env` dan volume project kosong | `init` -> `up core` -> `hop-setup` -> `preflight` -> `load-sample` |
| Database/volume sudah ada | `up core` -> backup -> `apply-sql` -> `hop-setup` -> `preflight` |

Salin blok sesuai shell pada [instalasi baru](../README.md#2-instalasi-baru) atau
[database existing](../README.md#3-pembaruan-database-existing). `init` hanya sekali untuk konfigurasi baru:
password baru di `.env` tidak mengganti password PostgreSQL yang sudah tersimpan pada volume.

`up core` membangun image bila belum tersedia, lalu mencoba registrasi Hop otomatis. Jalankan `hop-setup`
eksplisit sebagai pemeriksaan kesiapan project `capstone-local` / environment `docker-local`.
Jika Dockerfile/wrapper berubah, rebuild dengan `.\scripts\lab.ps1 build core` atau `bash scripts/lab.sh build core`,
lalu jalankan `up core` kembali untuk menggunakan image baru.
Perubahan SQL saja dibaca melalui bind mount dan cukup diterapkan dengan `apply-sql`.

## 3. Backup database existing

Setelah PostgreSQL aktif, simpan kondisi sebelum deployment.
**Windows PowerShell** memakai invocation berikut untuk mendekode output native `pg_dump` sebagai UTF-8:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command '[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); & .\scripts\lab.ps1 backup'
if ($LASTEXITCODE -ne 0) { throw 'Backup gagal; deployment dihentikan' }
```

**Linux / Git Bash:**

```bash
bash scripts/lab.sh backup
```

Backup disimpan ke `backups/labdata_<tanggal>_<waktu>.sql`. Folder ini diabaikan Git.
Simpan lokasi backup untuk pemulihan. Untuk run pertama di bawah, backup juga diuji
restore ke database sementara; seluruh 43 tabel cocok dengan kondisi sebelum deployment.

## 4. Terapkan SQL terbaru

**PowerShell:**

```powershell
.\scripts\lab.ps1 apply-sql
```

**Linux / Git Bash:**

```bash
bash scripts/lab.sh apply-sql
```

Script menjalankan file SQL secara berurutan melalui `psql` dengan `ON_ERROR_STOP=1`:

1. `01-create.sql`: schema dan run log dasar.
2. `03-dep-core.sql`: raw, metadata operasional, MDM, dan katalog DQ.
3. `04-dep-staging.sql`: staging, fungsi transformasi, DQ, dan rekonsiliasi sumber.
4. `05-dep-mart.sql`: dimensi, fact, loader, konteks tanggal, semantic views, dan grants.
5. `06-dep-ingest.sql`: objek pendukung ingestion.

Pesan `NOTICE: ... already exists, skipping` adalah hasil normal dari SQL idempoten.
Satu kegagalan SQL menghentikan script; file-file sebelumnya mungkin sudah diterapkan.
Gunakan backup dan pesan error untuk menentukan pemulihan atau perbaikan sebelum melanjutkan.

Jika execution policy PowerShell memblokir script, gunakan invocation per proses:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\lab.ps1 apply-sql
```

## 5. Siapkan input dan isi mart

Periksa apakah raw sudah tersedia (perintah yang sama pada PowerShell dan Bash):

```text
docker compose exec -T postgres psql -X -v ON_ERROR_STOP=1 -U labuser -d labdata -c "SELECT count(*) AS raw_payloads FROM raw.api_response;"
```

Jika kosong, muat arsip sampel seperti pada langkah instalasi baru. Bootstrap sampel membentuk tiga manifest
simulasi dan memuat respons API arsip; pengambilan metadata live tersedia terpisah melalui `ingest all`.
Untuk database berisi data, gunakan input yang memang akan diproses.

Gunakan satu `RUN_ID` baru untuk satu rangkaian workflow. Simpan nilainya ketika
melanjutkan retry: tanggal snapshot dipertahankan oleh `ops.snapshot_context`.
Jalankan blok PowerShell atau Bash pada [README langkah 4](../README.md#4-isi-mart).
Rangkaian `wf_02` -> `wf_03` -> `wf_04` -> `wf_05` -> `wf_06` berhenti ketika suatu workflow gagal.
Pada Git Bash, blok itu mengatur `MSYS_NO_PATHCONV=1` agar path `/config/...` tetap berupa path container.

Workflow tersebut mengolah respons raw yang tersimpan. Waktu snapshot mart adalah
waktu pemrosesan; freshness API tetap mengikuti waktu keberhasilan pengambilan sumber.

## Verifikasi per run

`preflight` perlu menampilkan endpoints 9 dan ingest view `ok`; raw kosong masih valid sebelum pemuatan input.
Nilai tersebut dicetak, bukan di-assert, sehingga exit nol belum menjadi bukti deployment lengkap.
Periksa fungsi, views, hasil workflow, DQ, rekonsiliasi, dan verifier berikut.

Jalankan SQL berikut melalui CloudBeaver atau `psql` di container PostgreSQL:

```sql
SELECT 'dependency_snapshot' AS fact, count(*) FROM mart.fact_dependency_snapshot
UNION ALL SELECT 'vulnerability_exposure', count(*) FROM mart.fact_vulnerability_exposure
UNION ALL SELECT 'release', count(*) FROM mart.fact_release
UNION ALL SELECT 'repo_health_snapshot', count(*) FROM mart.fact_repo_health_snapshot;

SELECT viewname FROM pg_views WHERE schemaname = 'semantic' ORDER BY viewname;
SELECT * FROM semantic.v_kpi ORDER BY kpi_id, application, snapshot_date;
SELECT * FROM ops.snapshot_context ORDER BY created_at DESC;
SELECT run_ref, pipeline_name, status FROM ops.pipeline_runs ORDER BY run_id DESC LIMIT 10;
SELECT to_regprocedure('mart.refresh_facts(text,date)') AS fact_loader,
       to_regprocedure('mart.resolve_snapshot(text,text)') AS snapshot_helper;
```

Untuk memeriksa run dari langkah sebelumnya, gunakan variabel `$runId` di terminal yang sama.
Perintah multiline ini berlaku pada PowerShell dan Bash:

```text
docker compose exec -T postgres psql -X -v ON_ERROR_STOP=1 -U labuser -d labdata -c "
SELECT run_ref, pipeline_name, status FROM ops.pipeline_runs
WHERE run_ref = '$runId' ORDER BY run_id;
SELECT count(*) AS rules_checked,
       COALESCE(sum(s.checked_rows - s.passed_rows) FILTER (WHERE r.severity = 'CRITICAL'), 0) AS critical_failed_rows
FROM dq.scorecard s JOIN dq.rule_catalog r USING (rule_id) WHERE s.run_id = '$runId';
SELECT check_id, status, count(*) FROM ops.reconciliation
WHERE run_id = '$runId' AND check_id IN ('REC-ROW-01', 'REC-SUM-01') GROUP BY check_id, status;
SELECT source_system, slo_status, age_hours FROM ops.freshness_log
WHERE run_id = '$runId' ORDER BY source_system;"
```

Bandingkan KPI-01/03/06 dengan hitungan independen dari raw. **PowerShell:**

```powershell
docker compose exec -T -u abc -e LAB_DB_NAME=labdata workbench python /config/workspace/python/verify_kpis.py
if ($LASTEXITCODE -ne 0) { throw 'Verifikasi KPI gagal' }
```

**Linux / Git Bash:**

```bash
MSYS_NO_PATHCONV=1 docker compose exec -T -u abc -e LAB_DB_NAME=labdata workbench python /config/workspace/python/verify_kpis.py
```

Kriteria keberhasilan untuk inventory sampel:
- Seluruh workflow exit 0; `wf_04`/`wf_05`/`wf_06` berstatus SUCCESS untuk RUN_ID tersebut.
  `wf_02`/`wf_03` saat ini belum membuat row per-workflow pada `ops.pipeline_runs`; cek hasil CLI-nya.
- Loader/snapshot helper tersedia, 7 semantic views, serta 18 baris KPI per snapshot untuk 3 aplikasi.
- Delapan aturan DQ dievaluasi dan nol baris gagal CRITICAL.
- REC-ROW-01 dan REC-SUM-01 masing-masing 3 PASS, tanpa selisih staging-mart tak terjelaskan.
- Sembilan pasangan KPI independen tersedia dan cocok. Jumlah release/vulnerability mengikuti snapshot input.

Untuk mengecek hak akses melalui CloudBeaver/psql sebagai `labuser`:

```sql
BEGIN TRANSACTION READ ONLY;
SET LOCAL ROLE analyst_ro;
SELECT count(*) FROM semantic.v_kpi;
COMMIT;
```

Ini memeriksa privilege role; autentikasi dan koneksi Superset dikonfigurasi pada tahap consumer.
KPI-02/04/05 tetap mengikuti cakupan validasi yang dijelaskan pada evidence proyek.

## Hasil deployment pertama

Tanggal: **26 November 2026**. Branch: `chore/deploy-mart-sql`, dari `main` commit `aac48d0`.
RUN_ID: `DEPLOY-20261126T025038Z`.
Angka di bawah adalah observasi historis pada database tersebut, bukan angka wajib untuk setiap perangkat.

| Objek | Sebelum | Sesudah |
| --- | ---: | ---: |
| Raw payload | 431 | 431 |
| Fact dependency snapshot | 0 | 20 |
| Fact vulnerability exposure | 0 | 181 |
| Fact release | 0 | 3.768 |
| Fact repo health snapshot | 0 | 20 |
| Semantic views | 0 | 7 |

Verifier independen: **9/9 cocok**. DQ CRITICAL: **0 gagal**.
REC-ROW-01 dan REC-SUM-01: masing-masing **3 PASS**.

Selisih sumber lama tetap dicatat: OSV mempunyai satu advisory lebih banyak daripada
deps.dev untuk pillow; empat package Packagist tidak tercakup deps.dev. Freshness
ketujuh source system masih BREACHED karena ingestion baru tidak dijalankan pada langkah ini.
KPI-04 `php-admin` bernilai NULL karena coverage repository/Scorecard-nya nol, bukan risiko 0%.

Bukti lengkap: [EV-DEPLOY-01_labdata.txt](evidence/EV-DEPLOY-01_labdata.txt).
Verifikasi pengulangan instruksi lintas shell: [EV-DOCS-01_deployment_guide.txt](evidence/EV-DOCS-01_deployment_guide.txt).
