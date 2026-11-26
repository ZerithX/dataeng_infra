# Dependency Risk Mart — Data Engineering Final Project

Pipeline batch harian yang mengumpulkan data dependency (manifest aplikasi, PyPI/npm/Packagist,
OSV, deps.dev, GitHub) ke PostgreSQL: `raw → stg → mdm → dq → mart → semantic`.
Panduan ini menjalankan MVP dengan tiga aplikasi simulasi dan 20 dependency sampai mart/KPI.
Pembaca manifest asli, DAG penuh, dan dashboard masih merupakan tahap berikutnya.
Detail arsitektur dan bukti teknis: [README_DEPRISK.md](README_DEPRISK.md).
Panduan deployment terperinci: [docs/DEPLOYMENT_DEPRISK.md](docs/DEPLOYMENT_DEPRISK.md).

## Isi lab

| Profile | Service | Fungsi | URL / port |
| --- | --- | --- | --- |
| core | PostgreSQL 16 | Semua layer data (`labdata`) | `localhost:55432` |
| core | Workbench (Webtop XFCE) | Apache Hop 2.19 GUI + `hop-run`, VSCodium, Python, Java 21 | https://localhost:3001 |
| core | CloudBeaver | SQL client di browser | http://localhost:8978 |
| orchestration | Airflow 3 (+ Hop CLI) | Jadwal DAG `dep_risk` 03:17 WIB, retry | http://localhost:8086 |
| bi | Superset | Dashboard konsumen (G7) | http://localhost:8088 |

Image yang di-build (`dep-risk-lab-workbench`, `-airflow`, `-superset`) punya nama tetap:
`up` hanya mem-build kalau image belum ada. Rebuild Workbench: `.\scripts\lab.ps1 build core`
atau `bash scripts/lab.sh build core`, kemudian jalankan `up core` kembali.

## Prasyarat

- Git 2.23+ dan akses ke repository; Docker Engine/Desktop sedang berjalan dengan Docker Compose v2+.
- Windows: PowerShell 5.1/7 atau Git Bash. Linux: Bash. Python, Java, dan Hop tersedia di Workbench container.
- RAM host sekitar 16 GB untuk core; Airflow/Superset menambah kebutuhan. Internet diperlukan saat clone/build image pertama.
- Jalankan seluruh perintah dari root repository, yaitu folder yang berisi `compose.yaml`.

Jika PowerShell memblokir `.ps1`, buka sesi khusus dari folder repo dengan
`powershell.exe -NoProfile -ExecutionPolicy Bypass`, lalu jalankan blok PowerShell di bawah.
Lanjutkan ke langkah berikutnya setelah perintah berhasil.

## 1. Clone dan buat branch baru

Jika belum memiliki repository, clone lalu buka folder hasilnya:

```text
git clone https://github.com/ZerithX/dataeng_infra.git
cd dataeng_infra
```

Simpan perubahan lokal sebelum berpindah branch. Ambil revisi terbaru dan buat branch deployment
**sebelum setup atau menerapkan SQL**. Nama bertimestamp menghindari benturan dengan branch deployment sebelumnya.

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

Branch mengisolasi perubahan kode. Database tetap mengikuti project Compose dan volume lokalnya.
Pilih **salah satu** skenario berikut sesuai kondisi perangkat.

## 2. Instalasi baru

Gunakan saat belum ada `.env` dan volume PostgreSQL project ini masih kosong.
`init` membuat password acak milik perangkat tersebut. SQL otomatis diterapkan saat volume pertama dibuat.

**PowerShell:**

```powershell
& {
  $ErrorActionPreference = 'Stop'
  .\scripts\lab.ps1 init
  .\scripts\lab.ps1 up core
  .\scripts\lab.ps1 hop-setup
  .\scripts\lab.ps1 preflight
  .\scripts\lab.ps1 load-sample
}
```

**Linux / Git Bash:**

```bash
bash scripts/lab.sh init &&
bash scripts/lab.sh up core &&
bash scripts/lab.sh hop-setup &&
bash scripts/lab.sh preflight &&
bash scripts/lab.sh load-sample
```

`load-sample` memuat arsip respons EV-G1-01 dan manifest simulasi ke raw; tidak membutuhkan token API.
Lanjutkan ke [langkah 4](#4-isi-mart).

## 3. Pembaruan database existing

Gunakan `.env`, kredensial, dan `LAB_NAME` project yang sudah ada. Volume existing memerlukan
`apply-sql` setelah kode SQL diperbarui; `up core` hanya menjalankan servicenya.

**PowerShell:**

```powershell
& {
  $ErrorActionPreference = 'Stop'
  .\scripts\lab.ps1 up core
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command '[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); & .\scripts\lab.ps1 backup'
  if ($LASTEXITCODE -ne 0) { throw 'Backup gagal; deployment dihentikan' }
  .\scripts\lab.ps1 apply-sql
  .\scripts\lab.ps1 hop-setup
  .\scripts\lab.ps1 preflight
}
```

**Linux / Git Bash:**

```bash
bash scripts/lab.sh up core &&
bash scripts/lab.sh backup &&
bash scripts/lab.sh apply-sql &&
bash scripts/lab.sh hop-setup &&
bash scripts/lab.sh preflight
```

Backup tersimpan di `backups/`. Invocation PowerShell di atas mengatur pembacaan stdout `pg_dump`
sebagai UTF-8 agar karakter non-ASCII terjaga. Pesan SQL `NOTICE: ... already exists, skipping` normal.
`init` hanya untuk konfigurasi baru; mengganti password `.env` tidak mengubah password pada volume PostgreSQL lama.

Jika raw belum berisi data, jalankan `load-sample` seperti pada skenario instalasi baru sebelum melanjutkan.
Detail urutan file SQL, backup, dan diagnosis: [panduan deployment](docs/DEPLOYMENT_DEPRISK.md).

## 4. Isi mart

Jalankan `wf_02` sampai `wf_06` dengan satu `RUN_ID`. Simpan ID yang dicetak untuk pemeriksaan dan retry;
buat ID baru untuk snapshot/run baru. Pipeline ini mengolah raw yang sudah tersedia.

**PowerShell:**

```powershell
$runId = 'DEPLOY-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
"RUN_ID=$runId"
$workflows = @('wf_02_raw_to_stg', 'wf_03_stg_to_mdm', 'wf_04_dq_quality_gate', 'wf_05_stg_to_mart', 'wf_06_reconcile')
foreach ($workflow in $workflows) {
  docker compose exec -T -u abc workbench hop-run `
    -j capstone-local -e docker-local -r local `
    -f "/config/workspace/hop-project/workflows/$workflow.hwf" `
    -p "RUN_ID=$runId,LAB_DB_NAME=labdata"
  if ($LASTEXITCODE -ne 0) { throw "Workflow gagal: $workflow; RUN_ID=$runId" }
}
```

**Linux / Git Bash:**

```bash
runId="DEPLOY-$(date -u +%Y%m%dT%H%M%SZ)"
printf 'RUN_ID=%s\n' "$runId"
(
  set -e
  export MSYS_NO_PATHCONV=1
  for workflow in wf_02_raw_to_stg wf_03_stg_to_mdm wf_04_dq_quality_gate wf_05_stg_to_mart wf_06_reconcile; do
    docker compose exec -T -u abc workbench hop-run \
      -j capstone-local -e docker-local -r local \
      -f "/config/workspace/hop-project/workflows/$workflow.hwf" \
      -p "RUN_ID=$runId,LAB_DB_NAME=labdata"
  done
)
```

`MSYS_NO_PATHCONV=1` menjaga path container pada Git Bash; `lab.sh` sudah mengaturnya untuk perintah helper.
Lanjutkan verifikasi setelah seluruh workflow berhasil.

## 5. Verifikasi hasil

Bandingkan KPI-01/03/06 dengan hitungan ulang raw JSON.

**PowerShell:**

```powershell
docker compose exec -T -u abc -e LAB_DB_NAME=labdata workbench python /config/workspace/python/verify_kpis.py
if ($LASTEXITCODE -ne 0) { throw 'Verifikasi KPI gagal' }
```

**Linux / Git Bash:**

```bash
MSYS_NO_PATHCONV=1 docker compose exec -T -u abc -e LAB_DB_NAME=labdata workbench python /config/workspace/python/verify_kpis.py
```

Lihat data di CloudBeaver dengan query berikut:

```sql
SELECT count(*) AS semantic_views FROM pg_views WHERE schemaname = 'semantic';
SELECT * FROM semantic.v_kpi ORDER BY application, snapshot_date, kpi_id;
SELECT run_ref, pipeline_name, status FROM ops.pipeline_runs ORDER BY run_id DESC LIMIT 10;
```

Hasil yang diharapkan untuk inventory sampel: **7 semantic views**, **3 aplikasi / 20 dependency**,
**18 baris KPI per snapshot**, dan **9/9 perbandingan independen cocok**. Periksa `RUN_ID` yang dicetak:
`wf_04`/`wf_05`/`wf_06` harus SUCCESS; `wf_02`/`wf_03` saat ini dibuktikan lewat hasil CLI.
Pemeriksaan DQ CRITICAL dan rekonsiliasi per run tersedia di [panduan deployment](docs/DEPLOYMENT_DEPRISK.md#verifikasi-per-run).

`preflight` menampilkan pemeriksaan awal (endpoints 9, ingest view `ok`), bukan gate lengkap deployment.
Jumlah release/vulnerability dapat berbeda antara arsip sampel dan data live. Snapshot mart baru menunjukkan
waktu pemrosesan; umur data sumber tetap perlu diperiksa. KPI-02/04/05 belum memiliki oracle raw independen.

## Pengambilan API dan service opsional

Setelah manifest sampel tersedia, metadata dapat diperbarui dari API live sebelum mengulang langkah 4:

```powershell
.\scripts\lab.ps1 ingest all
```

```bash
bash scripts/lab.sh ingest all
```

Perintah tersebut mencakup PyPI/npm/Packagist, OSV, deps.dev, dan GitHub; token GitHub opsional dari `.env`.
Ikuti [rencana akses sumber](docs/SOURCE_ACCESS_DEPRISK.md) untuk kontak User-Agent, throttle, dan batas API.
Airflow: `.\scripts\lab.ps1 up orchestration` atau `bash scripts/lab.sh up orchestration`.
Superset: `.\scripts\lab.ps1 up bi` atau `bash scripts/lab.sh up bi`.
Service Airflow dapat dijalankan untuk pengembangan; DAG penuh masih memerlukan workflow pembaca manifest.
Semua perintah helper: `.\scripts\lab.ps1 help` atau `bash scripts/lab.sh help`.

## Workbench dan Hop GUI

1. Buka https://localhost:3001 (sertifikat self-signed: Advanced → Proceed), login `WEBTOP_USER` / `WEBTOP_PASSWORD` dari `.env`.
2. **Applications → Development → Apache Hop GUI** (atau `hop-gui` di terminal).
3. Pilih project `capstone-local`, environment `docker-local`; buka `workflows/wf_01_api_to_raw.hwf`.

Koneksi Hop `lab-postgres` memakai variabel (`${LAB_DB_PASSWORD}` dikirim lewat `HOP_OPTIONS` di `compose.yaml`), bukan password plaintext.

## CloudBeaver

Tambah koneksi PostgreSQL: host **`postgres`**, port `5432`, database `labdata`, user `labuser`, password `POSTGRES_PASSWORD` dari `.env`.
Jangan pakai `localhost` di dalam CloudBeaver (itu container CloudBeaver sendiri).

## Keamanan dan data

- Semua port hanya di `127.0.0.1`. Jangan ekspos Workbench ke jaringan: terminalnya punya akses penuh ke container.
- `.env` (password, `GITHUB_TOKEN`) tidak boleh di-commit.
- `destroy` menghapus **semua volume** (database ikut hilang) dan meminta konfirmasi `DELETE`. Gunakan `backup` dulu.

Masalah umum: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).
