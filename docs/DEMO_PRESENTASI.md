# Demo Progres Dependency Risk Mart

**Durasi:** 10–15 menit untuk demo utama; integrasi lengkap tersedia sebagai opsi tambahan.

**Terminal:** PowerShell 5.1/7 dari root repository `dataeng_infra`.

**Acuan hasil:** pengujian/deployment 26 November 2026. Tampilkan hasil aktual dari terminal saat demo.

**Pesan utama:** backend raw sampai mart/semantic sudah berfungsi pada tiga aplikasi simulasi dan
20 dependency. Enam KPI tersedia, tiga sudah diverifikasi independen. Input manifest asli,
Airflow end-to-end, dan dashboard masih menjadi pekerjaan berikutnya.

## Cara memakai script

Semua langkah mempunyai file `.ps1` di [scripts/demo](../scripts/demo). Tidak perlu menyalin fungsi SQL,
loop workflow, atau berpindah ke Git Bash. Wrapper menemukan Git Bash dan menjalankan tes Bash bila diperlukan.
Jika lokasi instalasi Git tidak standar, script tes Bash menerima parameter `-BashExecutable`.

`Invoke-RawToMart.ps1` membuat RUN_ID baru dan menyimpan statusnya di
`workspace/evidence/demo-run.json` (diabaikan Git). Script penampil/penguji hasil otomatis memakai run itu,
termasuk jika membuka terminal PowerShell baru. Konteks memeriksa project Compose agar tidak tertukar.
`Demo.Common.ps1` adalah helper internal yang dipakai bersama oleh script; jalankan file entry di tabel berikut.

| File | Tugas |
| --- | --- |
| [Start-Infrastructure.ps1](../scripts/demo/Start-Infrastructure.ps1) | Menyalakan PostgreSQL, Workbench/Hop, CloudBeaver; setup Hop dan preflight |
| [Deploy-DatabaseSql.ps1](../scripts/demo/Deploy-DatabaseSql.ps1) | Backup UTF-8 lalu menerapkan SQL terbaru |
| [Load-SampleData.ps1](../scripts/demo/Load-SampleData.ps1) | Memuat arsip sampel jika raw masih kosong |
| [Test-DatabaseReadiness.ps1](../scripts/demo/Test-DatabaseReadiness.ps1) | Memastikan SQL dan input raw siap |
| [Test-ProjectPackage.ps1](../scripts/demo/Test-ProjectPackage.ps1) | Validasi struktur paket, JSON dan XML Hop |
| [Test-KpiVerifierUnit.ps1](../scripts/demo/Test-KpiVerifierUnit.ps1) | Unit test verifier KPI |
| [Test-AssertionHelpers.ps1](../scripts/demo/Test-AssertionHelpers.ps1) | Regresi assertion/error handling melalui Bash |
| [Invoke-RawToMart.ps1](../scripts/demo/Invoke-RawToMart.ps1) | Menjalankan `wf_02`–`wf_06` dan menyimpan konteks run |
| [Show-PipelineResults.ps1](../scripts/demo/Show-PipelineResults.ps1) | Status run, jumlah data, dan step log |
| [Show-DataQuality.ps1](../scripts/demo/Show-DataQuality.ps1) | DQ, rekonsiliasi, selisih sumber, dan freshness |
| [Test-KpiResults.ps1](../scripts/demo/Test-KpiResults.ps1) | Membandingkan KPI terbaru dengan raw secara independen |
| [Show-KpiResults.ps1](../scripts/demo/Show-KpiResults.ps1) | Enam KPI, ringkasan per aplikasi, dan contoh antrean P1 |
| [Test-MartIntegration.ps1](../scripts/demo/Test-MartIntegration.ps1) | Suite integrasi penuh pada database sementara |
| [Invoke-ApiIngestion.ps1](../scripts/demo/Invoke-ApiIngestion.ps1) | Pengambilan API live opsional, default satu sumber PyPI |

## 0. Persiapan sebelum kelas

- Aktifkan Docker Desktop/Engine. Siapkan image sebelum kelas agar build/download tidak masuk durasi demo.
- Ikuti [README setup](../README.md#1-clone-dan-buat-branch-baru) untuk branch kerja dan `.env` milik perangkat.
  Jalankan `lab.ps1 init` hanya pada konfigurasi baru sesuai panduan tersebut.
- Siapkan Python host dan PyYAML untuk validator (`python -m pip install pyyaml` bila diperlukan).
  Git for Windows/Git Bash diperlukan untuk tes Bash; wrapper memilih instalasi Git, bukan Bash/WSL secara acak.
- Buka [CloudBeaver](http://localhost:8978) dan login bila ingin memperlihatkan tabel di browser.
  URL itu menggunakan port default; sesuaikan dengan konfigurasi perangkat.

Jika `.ps1` diblokir, buka sesi khusus dari root repo:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass
```

Untuk perangkat baru atau SQL yang belum terpasang, selesaikan persiapan berikut sebelum demo.
Jalankan berurutan dan lanjutkan setelah setiap script berhasil:

```powershell
.\scripts\demo\Start-Infrastructure.ps1
```

```powershell
.\scripts\demo\Deploy-DatabaseSql.ps1
```

```powershell
.\scripts\demo\Load-SampleData.ps1
```

Backup disimpan di `backups/`. `Load-SampleData.ps1` mempertahankan raw yang sudah terisi dan hanya
memuat arsip ketika kosong. Detail deployment: [DEPLOYMENT_DEPRISK.md](DEPLOYMENT_DEPRISK.md).

## Peta demo utama

| Tahap | Aktivitas | Waktu |
| --- | --- | ---: |
| 1 | Masalah dan alur proyek | 1 menit |
| 2 | Menyalakan core dan memeriksa input | 2 menit |
| 3 | Pengujian paket, verifier dan assertion | 1–2 menit |
| 4 | Mengolah raw sampai mart | 2–3 menit |
| 5 | Menampilkan data dan kontrol kualitas | 2 menit |
| 6 | Membuktikan dan membaca KPI | 2 menit |
| 7 | Batas progres dan langkah berikutnya | 1 menit |

## 1. Pembukaan — 1 menit

**Narasi:**

> Aplikasi memakai banyak library dengan versi tertentu. Kami menggabungkan manifest, registry,
> OSV, deps.dev, dan GitHub untuk membantu menentukan dependency yang perlu diperhatikan.
> Hari ini kami menunjukkan backend analitik yang sudah berjalan pada sampel.

```text
Manifest sampel + respons API tersimpan
                  ↓
Raw → Staging → MDM → Data Quality → Mart → Semantic/KPI
                                                ↓
                                  Dashboard: tahap berikutnya
```

Ingestion API pernah diuji live secara terpisah. Demo utama mengolah raw yang sudah tersedia,
sehingga tidak bergantung pada respons API baru selama presentasi.

## 2. Menyalakan infrastruktur — 2 menit

```powershell
.\scripts\demo\Start-Infrastructure.ps1
```

**Yang diperlihatkan:** Docker Engine dapat diakses; PostgreSQL healthy; Workbench/Hop dan CloudBeaver
berjalan; project `capstone-local` / environment `docker-local` terdaftar.
Preflight menampilkan endpoints 9, ingest view `ok`, serta Python/Java/Hop tersedia.
Jika core sudah berjalan, Compose memakai kembali container tersebut.

```powershell
.\scripts\demo\Test-DatabaseReadiness.ps1
```

**Hasil:** `PASS: latest SQL and raw input are ready`, database `labdata`, raw berisi data,
dan loader mart/snapshot helper tersedia. Script gagal jika input/SQL belum siap dan menunjukkan langkah persiapannya.

**Narasi:**

> PostgreSQL menyimpan layer data, Hop menjalankan pengolahan, dan CloudBeaver membantu inspeksi.
> Preflight memeriksa infrastruktur; kesiapan data diperiksa secara terpisah.

## 3. Menjalankan pengujian cepat — 1–2 menit

### 3a. Validator paket

```powershell
.\scripts\demo\Test-ProjectPackage.ps1
```

**Acuan output:**

```text
STATIC CHECKS: PASS
Hop workflows called by the DAG but not built yet: wf_01_repo_to_raw_manifest.hwf
```

PASS berarti struktur dan sintaks paket lolos pemeriksaan. Workflow manifest yang belum tersedia
tetap dilaporkan; ini tidak menyatakan DAG end-to-end sudah selesai.

### 3b. Unit test verifier

```powershell
.\scripts\demo\Test-KpiVerifierUnit.ps1
```

**Acuan:** `Ran 9 tests`, lalu `OK`. Tes mendeteksi KPI hilang, duplikat, aplikasi tak diharapkan,
nilai tidak cocok, serta perbedaan NULL dan nol. Tidak membutuhkan database.

### 3c. Regression assertion

```powershell
.\scripts\demo\Test-AssertionHelpers.ps1
```

**Acuan:** `Assertion regressions: PASS (...)` dan exit 0. Wrapper menjalankan script Bash yang sudah ada;
mock command sengaja dibuat gagal untuk membuktikan bahwa kegagalan tidak dilaporkan sebagai sukses.

**Narasi:**

> Kami menguji alat verifikasinya juga. Data yang hilang atau command gagal harus terdeteksi,
> sehingga tulisan PASS mempunyai dasar pemeriksaan yang jelas.

## 4. Mengisi mart dari raw — 2–3 menit

```powershell
.\scripts\demo\Invoke-RawToMart.ps1
```

Script menjalankan `wf_02` staging → `wf_03` MDM → `wf_04` DQ → `wf_05` mart → `wf_06` rekonsiliasi.
Data staging/MDM/DQ/mart diperbarui. Satu RUN_ID baru dicetak dan disimpan otomatis untuk langkah berikutnya.

**Hasil:** seluruh workflow exit 0, pipeline SCD2 `E=0`, lalu `PASS: raw -> staging -> MDM -> DQ -> mart -> reconciliation`.
Script menghentikan rangkaian pada kegagalan dan menyimpan status FAILED beserta langkah terakhir.
Penampil hasil tidak diam-diam beralih ke run lama yang sukses.

Untuk melanjutkan run setelah masalahnya diperbaiki, berikan ID yang sama melalui `-RunId`.
Untuk run baru, cukup jalankan tanpa parameter. Mengulang snapshot tanggal yang sama mengganti snapshot itu;
tanggal baru menambah riwayat, sehingga jumlah fact seluruh tanggal dapat bertambah.

**Narasi:**

> Pengolahan di dalam rangkaian berlangsung otomatis. Pemicu demo ini masih manual dari PowerShell;
> orkestrasi Airflow penuh adalah tahap pengembangan berikutnya.

## 5. Menampilkan hasil pengolahan dan DQ — 2 menit

```powershell
.\scripts\demo\Show-PipelineResults.ps1
```

Script menampilkan konteks tanggal, status workflow, jumlah data, dan step log.
Fact snapshot difilter pada tanggal run; raw dan release dihitung sesuai grain masing-masing.
`wf_04`/`wf_05`/`wf_06` mempunyai DB run log; `wf_02`/`wf_03` saat ini diperiksa melalui hasil CLI.

**Acuan deployment utama 26 November 2026:**

| Metric | Hasil |
| --- | ---: |
| Raw payload | 431 |
| Aplikasi / dependency | 3 / 20 |
| Dependency snapshot | 20 |
| Vulnerability exposure | 181 |
| Release | 3.768 |
| Repository health snapshot | 20 |
| Semantic views | 7 |

```powershell
.\scripts\demo\Show-DataQuality.ps1
```

**Acuan:** delapan aturan DQ dievaluasi, nol baris gagal CRITICAL. REC-ROW-01 dan REC-SUM-01
masing-masing 3 PASS. Kelengkapan severity 266/268 (99,25%) pada dataset deployment.
Rekonsiliasi sumber tetap mencatat 1 selisih pillow (122 advisory deps.dev vs 123 OSV) dan
4 exception coverage Packagist. Freshness dapat BREACHED ketika respons sumber sudah lama.

**Narasi:**

> Mart terisi dan cocok dengan staging. Data yang belum lengkap, selisih sumber, dan umur data
> tetap diperlihatkan. Snapshot mart baru adalah waktu pemrosesan, bukan bukti fetch API baru.

## 6. Memverifikasi dan membaca KPI — 2 menit

```powershell
.\scripts\demo\Test-KpiResults.ps1
```

**Hasil:** sembilan pasangan aplikasi–KPI berstatus PASS dengan delta dalam toleransi.
Script memerlukan run selesai dan snapshot terbaru karena oracle membandingkan raw terkini.
Untuk melihat snapshot historis, gunakan script penampil hasil dengan `-RunId` yang sesuai.

```powershell
.\scripts\demo\Show-KpiResults.ps1
```

Script menampilkan enam KPI (18 baris per snapshot sampel), ringkasan tiga KPI utama, serta contoh
pasangan dependency–vulnerability P1 pada tanggal run. Dapat pula dilihat melalui `semantic.v_kpi` di CloudBeaver.

| Aplikasi | Vulnerability unik non-dev | Libyears direct/non-dev | Pasangan P1 |
| --- | ---: | ---: | ---: |
| js-shop-web | 42 | 45,59 | 21 |
| php-admin | 23 | 24,42 | 10 |
| py-campus-app | 116 | 42,54 | 70 |

Tabel adalah hasil historis deployment, bukan konstanta setiap perangkat/snapshot.
Enam KPI sudah diimplementasikan; oracle independen baru mencakup KPI-01/03/06.
KPI-02/04/05 masih memerlukan verifikasi independen agregat. NULL berbeda dari nol, misalnya
KPI-04 php-admin saat coverage-nya nol. P1 pairs juga berbeda dari jumlah vulnerability unik aplikasi.

**Narasi:**

> Hasilnya sudah dapat membandingkan aplikasi dan memperlihatkan prioritas dependency.
> Tiga KPI diperiksa dengan perhitungan independen dari raw JSON.

## 7. Progres dan penutup — 1 menit

| Sudah dikerjakan | Berikutnya |
| --- | --- |
| Core dan ingestion API per sumber | Pembaca manifest asli `wf_01_repo_to_raw_manifest` |
| Staging, MDM, DQ, quarantine | Logging lengkap dan verifikasi KPI-02/04/05 |
| Mart, SCD2, snapshot, rekonsiliasi | DAG Airflow penuh dan scheduled/recovery test |
| Enam KPI dan verifikasi tiga KPI | Dataset/chart/dashboard Superset dan acceptance |
| Deployment, backup/restore dan panduan | Aplikasi nyata/lockfile serta laporan/workbook final |

KEV/EPSS belum dimuat; prioritas memakai severity dan konteks dependency yang tersedia.

**Narasi penutup:**

> Backend analitik telah berjalan pada tiga aplikasi simulasi dan 20 dependency, dengan bukti
> kualitas, rekonsiliasi, dan pengujian. Fokus berikutnya input manifest otomatis, orkestrasi penuh,
> dan dashboard. Demo ini menunjukkan progres backend; consumer acceptance masih harus dilengkapi.

## Lampiran A. Integrasi lengkap — opsional

Masih dari **PowerShell**, jika waktu dan resource mencukupi:

```powershell
.\scripts\demo\Test-MartIntegration.ps1
```

**Acuan:** `RESULT: 29 passed, 0 failed`.
Wrapper menjalankan `tests/run_mart_tests.sh` menggunakan Git Bash. Script membuat database unik
`labtest_mart_*`, lalu menghapusnya saat cleanup. Uji negatif mengubah data di database test tersebut;
tunjukkan nama database yang dicetak pada awal output.

| Kelompok uji | Bukti |
| --- | --- |
| Load/rerun | Sampel terisi, pengulangan tidak menggandakan data |
| Rangkaian data | `wf_02`–`wf_06` pada database test |
| Negatif/recovery | flask 99.0.0 menggagalkan gate; quarantine bertahan; koreksi memulihkan data |
| SCD2/backfill | Versi lisensi baru dan fact historis tetap konsisten |
| Rekonsiliasi | Kehilangan satu fact terdeteksi |
| Regresi SQL | NULL tanggal, duplikasi rilis, fix prerelease, tanggal run; 21 kasus ordering/equality |
| Hak akses/bootstrap | Analyst membaca semantic, ditolak di layer internal; SQL diterapkan ulang |

Fixture integrasi berisi **340 payload / 178 exposure**, sedangkan deployment utama memakai
**431 payload / 181 exposure**. Input berbeda dapat menghasilkan angka berbeda. Sebanyak 21 kasus
versi merupakan bagian kelompok SQL, bukan tambahan pada total 29 assertion.
Jika tes gagal, gunakan output expected/observed dan exit code sebagai hasil aktual.

Regresi khusus helper PowerShell juga tersedia, tanpa Docker:

```powershell
.\tests\Test-DemoScripts.ps1
```

**Acuan:** `Demo helper regressions: 10 passed, 0 failed`.
Menguji validasi RUN_ID, konteks lintas project, run gagal yang tidak diganti sukses lama, dan propagasi exit code.

## Lampiran B. API live dan layanan opsional

Script berikut melakukan pengambilan **live** dan dapat mengubah raw:

```powershell
.\scripts\demo\Invoke-ApiIngestion.ps1 -Source PYPI
```

Pilihan sumber: `all`, `registry`, `osv`, `depsdev`, `github`, `PYPI`, `NPM`, `PACKAGIST`.
Ikuti [akses sumber](SOURCE_ACCESS_DEPRISK.md) untuk kontak User-Agent/rate limit. Setelah ingestion,
jalankan `Invoke-RawToMart.ps1` sebelum membandingkan KPI. Langkah ini terpisah dari demo berbasis arsip.

Untuk Airflow, tampilkan [definisi DAG](../modules/airflow/dags/dep_risk_dag.py) atau graph bila service siap.
DAG terdaftar membuktikan definisi termuat, bukan keberhasilan seluruh task.
Untuk Superset, tampilkan [UI](http://localhost:8088) bila tersedia; nilai progres dashboard dari dataset/chart
yang benar-benar dikonfigurasi, bukan hanya halaman login/health. Cara menjalankan service opsional ada di [README](../README.md).

## Lampiran C. Konteks run, evidence, dan cadangan

- Script `Show-*`/`Test-KpiResults` menerima `-RunId` untuk memilih run secara eksplisit.
- Tanpa parameter, konteks lokal dipakai. Run FAILED/RUNNING tidak boleh dianggap sukses hanya karena ada log lama.
- Jika belum ada konteks, jalankan `Invoke-RawToMart.ps1` atau berikan ID yang memang tersedia di database.
- Untuk retry, gunakan ID yang dicetak pada kegagalan. Buat run baru tanpa parameter setelah eksperimen berbeda.

| Evidence | Hasil tercatat |
| --- | --- |
| [EV-G5-03](evidence/EV-G5-03_pr3_regressions.txt) | 29 assertion integrasi, 9 unit verifier, 9/9 KPI pada sampel |
| [EV-DEPLOY-01](evidence/EV-DEPLOY-01_labdata.txt) | Mart terisi; backup direstore dan fingerprint 43 tabel cocok |
| [EV-DOCS-01](evidence/EV-DOCS-01_deployment_guide.txt) | Pengulangan setup baru PowerShell dan update existing Git Bash |
| [EV-DEMO-01](evidence/EV-DEMO-01_powershell_scripts.txt) | Uji entry script PowerShell, konteks run, kegagalan/retry, dan wrapper integrasi |

Jika runtime atau waktu terbatas, buka evidence dan jelaskan tanggal, RUN_ID, serta scope sebagai hasil historis.
Bedakan simulasi fixture, metadata tersimpan, request API baru, dan hasil yang benar-benar terlihat saat demo.

**Checklist presenter:**
- [ ] Image/dependensi siap; `.env`, SQL dan raw tersedia; core dapat dijalankan.
- [ ] Python/PyYAML dan Git Bash tersedia; seluruh demo dipanggil dari PowerShell.
- [ ] Jalankan script per langkah; lanjutkan setelah perintah berhasil.
- [ ] Gunakan hasil run tersimpan atau `-RunId` eksplisit yang benar.
- [ ] Jelaskan tiga KPI yang diverifikasi independen dan pekerjaan yang belum selesai.
- [ ] Jika waktu terbatas, tampilkan suite integrasi dari evidence; prioritaskan langkah 2–6 dan penutup.
