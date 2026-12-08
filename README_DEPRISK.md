# Dependency Risk Mart — Paket G2 (Arsitektur, Kontrak Data, Akses)

Versi 0.1 · 12 November 2026 · disiapkan dengan bantuan AI (Claude), wajib direview kelompok.

> Status: **dipilih** sebagai final project (progress sudah dipresentasikan).
> Gate G2 tetap butuh persetujuan tertulis dosen (jangan tandai APPROVED sendiri).

## 1. Yang ditambahkan ke paket infra dosen

| File | Isi |
| --- | --- |
| `sql/postgres-init/03-dep-core.sql` | `raw.api_response` (JSONB), `ops.source_inventory`, `ops.endpoint_registry` (9 endpoint), `ops.load_log`, `ops.reconciliation`, `mdm.*`, `dq.rule_catalog` (12 aturan), `dq.quarantine`, `dq.scorecard` |
| `sql/postgres-init/04-dep-staging.sql` | 19 tabel `stg.*`, fungsi refresh (idempoten), crosswalk `mdm`, `dq.run_checks()`, `ops.reconcile()`, view ekspor workbook |
| `sql/postgres-init/05-dep-mart.sql` | Star schema: 4 fakta, 8 dimensi (SCD2 `dim_package`), role `dep_loader`, `dep_transformer`, `analyst_ro` |
| `modules/airflow/dags/dep_risk_dag.py` | DAG harian 03:17 WIB, 10 task `hop-run`, retry 2× |
| `workspace/hop-project/environments/docker-local.json` | Variabel URL API (tanpa token) |
| `workspace/python/load_sample_to_raw.py` | Memuat sampel `workspace/data/dep_sample` ke raw (untuk dev/test) |
| `workspace/data/dep_sample/` | Sampel EV-G1-01 (337 respons API, 11 MB) |
| `compose.yaml`, `scripts/lab.*` | Dirampingkan 18 Nov 2026: hanya PostgreSQL, Workbench, CloudBeaver, Airflow, Superset; `GITHUB_TOKEN` dan `HOP_OPTIONS` di workbench dan airflow |
| `.env.example`, `.gitignore` | `GITHUB_TOKEN=` kosong; abaikan backups/, file lock Office |
| `docs/ARCHITECTURE_DEPRISK.md` + `architecture_deprisk.png` | EV-G2-01: layer, alur, ADR-01..05, target NFR |
| `docs/SOURCE_ACCESS_DEPRISK.md` | EV-G2-04: akses per sumber, checklist terms, secret, role |
| `docs/03_..._Workbook_DepRisk_v0.1.xlsx` | EV-G2-02: draf Sources, Data_Contract (25 CDE), Mapping_Lineage, DQ_Rules, KPIs, Tests, Governance |

## 2. Setup

Ikuti [README utama](README.md#1-clone-dan-buat-branch-baru): ambil `origin/main`, buat branch baru,
lalu pilih instalasi baru atau pembaruan database existing. Folder hasil clone bernama `dataeng_infra`.
Panduan menyediakan perintah Windows PowerShell dan Linux/Git Bash, konfigurasi `.env` per perangkat,
backup, penerapan SQL, pemuatan sampel, workflow sampai mart, dan verifikasi.

SQL berjalan otomatis saat volume PostgreSQL pertama kali dibuat. Untuk volume existing, lakukan
backup lalu `apply-sql` sesuai [panduan deployment](docs/DEPLOYMENT_DEPRISK.md).
`GITHUB_TOKEN` opsional untuk pengambilan API live; bootstrap sampel memakai arsip yang tersedia di repo.

## 3. Profil yang dipakai

`core` (PostgreSQL, Hop Workbench, CloudBeaver), `orchestration` (Airflow) dan `bi` (Superset, untuk konsumen di G7). Service paket dosen yang tidak dipakai (MySQL, Kafka, Flink, Spark, MinIO, Grafana, Keycloak, OpenMetadata) dan demo sales/LABFIK sudah dihapus pada 18 Nov 2026; masih ada di riwayat git.

## 4. Uji dengan sampel

Workbench dibuka di **https**://localhost:3001 (sertifikat self-signed, klik Advanced -> Proceed).
Container Workbench tidak punya `psql`; SQL dijalankan di container postgres (PowerShell) atau lewat CloudBeaver (http://localhost:8978).

```bash
# 1) terminal Workbench
python /config/workspace/python/load_sample_to_raw.py /config/workspace/data/dep_sample
```

```powershell
# 2) PowerShell di laptop, dari folder repo; lalu tempel query di prompt labdata=#
docker compose exec postgres psql -U labuser -d labdata
```

```sql
SELECT * FROM stg.refresh_all();
SELECT mdm.refresh_package_identity(), mdm.refresh_vuln_identity();
SELECT dq.run_checks('TEST-1');
SELECT ops.reconcile('TEST-1');
SELECT * FROM dq.v_wb_dq_results;
SELECT * FROM ops.v_wb_reconciliation;
```

Hasil yang diharapkan (sudah diuji di PostgreSQL 16 pada 12 Nov 2026):

| Cek | Hasil |
| --- | --- |
| Load pertama / kedua | 340 payload; load kedua 0 baris baru |
| `refresh_all()` pertama | manifest 20, pypi 6105, npm 1094, packagist 1676, depsdev 509, osv 2284, github 19 |
| `refresh_all()` kedua | semua 0 (idempoten) |
| Identitas paket | 14 ALL_EQUAL, 1 RESOLVED_BY_GITHUB (node-fetch), 1 CONFLICT (minimist), 4 SINGLE_SOURCE (Packagist) |
| Identitas kerentanan | 265 OSV id → 178 vuln_key unik; 86 severity diisi dari alias; 2 tetap kosong |
| DQ | semua PASS; CRITICAL gagal = 0; DQ-REPO-01 19/20 |
| REC-ADV-01 | 15 PASS, 1 FAIL (pillow 8.1.0: OSV lebih baru ~1 minggu dari deps.dev), 4 EXCEPTION (Packagist) |
| Akses | `analyst_ro` ditolak di `raw` dan `mart`; `dep_loader` ditolak di `stg` |
| Negatif DQ-VER-01 | versi palsu `flask 99.0.0` → masuk karantina CRITICAL |

## 4b. Ingestion API → raw dengan Hop (G3)

File: `workflows/wf_01_api_to_raw.hwf` → `pipelines/pl_01_api_to_raw_rest.hpl`, dengan pendukung SQL `sql/postgres-init/06-dep-ingest.sql`.

```
Clear landing → pl_01_api_to_raw_rest (Table input ops.v_ingest_request → Delay → REST client → ops.ingest_landing)
             → Publish to raw (ops.publish_landing) → Check failures (ops.assert_ingest_ok) → Success
pipeline gagal di tengah → Publish partial → Abort   (retry Airflow melanjutkan sisa request)
```

Setelah menyelesaikan setup/deployment dari README, jalankan dari root repo untuk mengambil API live:

```powershell
.\scripts\lab.ps1 ingest all       # atau registry | osv | depsdev | PYPI; RUN_ID otomatis MANUAL-<waktu>
```

Linux/Git Bash: `bash scripts/lab.sh ingest all`. Isi kontak User-Agent kelompok sesuai rencana akses sumber.

Atau langsung di terminal Workbench:

```bash
hop-run -j capstone-local -e docker-local -r local \
  -f /config/workspace/hop-project/workflows/wf_01_api_to_raw.hwf -p RUN_ID=TEST-1,SOURCE_SYSTEM=PYPI
```

Diuji 18 Nov 2026 (Hop 2.19, PostgreSQL 16):

| Uji | Hasil |
| --- | --- |
| Run pertama | 8 request PyPI, 8 baris baru di `raw.api_response` |
| Run kedua (RUN_ID baru) | 0 baru, 8 unchanged (dedup SHA-256) |
| Retry RUN_ID sama | 0 request (yang sudah SUCCESS dilewati) |
| Paket tidak ada | 8 `NOT_FOUND` (HTTP 404), workflow tetap sukses |
| Body bukan JSON / HTTP 5xx | `FAILED` di `ops.load_log`, workflow gagal → Airflow retry |

Workflow per sumber (dipanggil DAG `dep_risk`):

| Workflow | Isi | Uji live 18 Nov 2026 (`LIVE-1`) |
| --- | --- | --- |
| `wf_01_api_to_raw_registry.hwf` | Generik, `SOURCE_SYSTEM=PYPI;NPM;PACKAGIST` (npm 1 s) | 20 request: 12 baru, 8 sama |
| `wf_01_api_to_raw_osv.hwf` | `pl_01_api_to_raw_osv_querybatch.hpl` (POST, 20 query) → publish → generik GET `/v1/vulns/{id}` hanya untuk advisory yang `modified`-nya lebih baru dari raw | querybatch 20/20; 8 advisory berubah diambil |
| `wf_01_api_to_raw_depsdev.hwf` | Generik 2×: versi (+project yang sudah dikenal), lalu project baru dari `SOURCE_REPO` | 32 request (16 versi + 16 project) |
| `wf_01_api_to_raw_github.hwf` | `pl_01_api_to_raw_github.hpl`: 22 kandidat repo (registry + deps.dev, keduanya bila berbeda, ADR-04); token opsional dari `.env` | `GH-1` tanpa token: 21 baru, 1 `NOT_FOUND` (`substack/minimist`); token palsu → 401, token tidak tersimpan di DB |
| `wf_01_api_to_raw_all.hwf` | registry → osv → depsdev → github (untuk demo/manual) | `LIVE-3`: semua 0 baru (idempoten) |

Gangguan jaringan sementara ke `api.osv.dev` (connect timeout) sudah teruji: jalur *Publish partial → Abort*, lalu run ulang dengan RUN_ID sama melanjutkan. Data live lolos `stg.refresh_all()` dan `dq.run_checks()` (0 CRITICAL).

Menambah sumber GET: cabang baru di `ops.v_ingest_request`; pipeline tidak berubah. GitHub sengaja hanya lewat `pl_01_api_to_raw_github.hpl` (satu-satunya yang boleh mengirim token).
Token: `.env` `GITHUB_TOKEN` → `HOP_OPTIONS -DGITHUB_TOKEN` → Hop *Get variables*; tidak lewat PostgreSQL, tidak ditulis ke landing/raw. 403/429 tercatat `FAILED` dengan `ratelimit-remaining`/`retry-after`.
Crosswalk setelah GitHub: `node-fetch` = RESOLVED_BY_GITHUB, `minimist` = CONFLICT (deps.dev menunjuk `substack/minimist` yang 404; registry `minimistjs/minimist` terkonfirmasi).
Manifest asli: lihat bagian 4b++ (WP2).

## 4b+. Sumber ke-8 dan ke-9: CISA KEV dan FIRST EPSS (WP1)

| Workflow | Isi |
| --- | --- |
| `wf_01_api_to_raw_kev.hwf` | Workflow generik, `SOURCE_SYSTEM=KEV`: satu GET katalog penuh (CC0 1.0) |
| `wf_01_api_to_raw_epss.hwf` | Workflow generik, `SOURCE_SYSTEM=EPSS`: CVE diambil dari advisory OSV di raw, 80 CVE per panggilan, jeda 1 s. Harus setelah OSV |

```powershell
.\scripts\lab.ps1 ingest kev
.\scripts\lab.ps1 ingest epss
```

Staging: `stg.kev_vulnerability`, `stg.epss_score` (lewat `stg.refresh_all()`). DQ: DQ-KEV-01, DQ-EPSS-01; cakupan: REC-EPSS-01.
Mart: `in_kev`, `epss_score` di `fact_vulnerability_exposure`; prioritas naik ke P1 (runtime) atau P2 (dev) bila ada di KEV atau EPSS >= 0,1.
Live 26 Nov 2026: katalog 2026.11.25 (1.805 CVE), 179 dari 180 CVE punya skor (CVE-2023-5129 rejected); CVE-2023-4863 (pillow) ada di KEV.
Atribusi dashboard/laporan: "EPSS scores: FIRST.org; Known Exploited Vulnerabilities: CISA (CC0)".

## 4b++. Lockfile aplikasi asli (WP2, SRC-01)

Aplikasi yang dianalisis ada di `ops.app_inventory`:

| app_id | Sumber | Lockfile | Ekosistem |
| --- | --- | --- | --- |
| `realworld-node` | GitHub `gothinkster/node-express-realworld-example-app` @ `30b68e1` | `package-lock.json` | npm |
| `realworld-flask` | GitHub `gothinkster/flask-realworld-example-app` @ `4b95fb2` | `Pipfile.lock` + `Pipfile` | PyPI |
| `realworld-laravel` | GitHub `gothinkster/laravel-realworld-example-app` @ `e45c37c` | `composer.lock` + `composer.json` | Packagist |
| `app-private-01` | File lokal `workspace/data/manifests/private/app-private-01/bun.lock` (Git-ignored) | `bun.lock` | npm |
| `js-shop-web`, `py-campus-app`, `php-admin` | Sampel G1 (`active = false`, tetap di raw sebagai bukti G1) | — | — |

```
wf_01_repo_to_raw_manifest.hwf
  1) wf_01_api_to_raw (SOURCE_SYSTEM=MANIFEST): GET raw.githubusercontent.com/{repo}/{sha}/{file}
  2) pl_01_file_to_raw_manifest.hpl: baca file di MANIFEST_DIR → ops.file_landing → ops.stage_manifest_files
  3) ops.publish_landing → raw.api_response (source MANIFEST; bun.lock dan Pipfile disimpan {"raw_text": ...})
stg.manifest_entries()  → parser package-lock / Pipfile.lock / composer.lock / bun.lock (+ sampel G1)
stg.refresh_manifest()  → stg.manifest_dependency (project, package, version, is_dev, is_direct); dependency usang dihapus
```

```powershell
.\scripts\lab.ps1 ingest manifest   # lalu ingest registry/osv/depsdev/github/kev/epss, atau ingest all
```

- Aplikasi private memakai **cara B**: pemilik yang berizin menyalin `bun.lock` ke folder private; pipeline tidak memakai token dan tidak menyimpan nama repo asli. Output (mart, dashboard, laporan, screenshot) hanya memakai nama samaran.
- `is_dev`: npm/bun dari flag `dev`/keterjangkauan dari `devDependencies`, Pipfile.lock dari bagian `develop`, composer.lock dari `packages-dev`. `is_direct`: dari `package.json`/`Pipfile`/`composer.json` (Pipfile tanpa pasangan → semua dianggap direct).
- Entri yang bukan dari registry (git, `file:`, `workspace:`, `link:`) tidak dikirim ke OSV dan dilaporkan oleh DQ-MAN-01. Lockfile yang ada di raw tetapi tidak menghasilkan dependency = DQ-MAN-02 (CRITICAL).
- OSV querybatch dipecah per 1.000 versi (`manifest-batch-NN`).
- Batasan parser bun.lock: resolusi hanya `induk/nama` lalu `nama`; hoisting yang lebih dalam diperkirakan.
- Uji: TEST-19 (ingestion file, rerun 0 baris baru), TEST-20 (hasil 4 parser pada fixture `workspace/data/manifests/fixtures`, entri non-registry, nama folder tidak sah = HTTP 422).

## 4c. Staging → mart → semantic (G5)

| Workflow | Isi |
| --- | --- |
| `wf_04_dq_quality_gate.hwf` | `dq.run_checks` (bukti di-commit dulu) → `dq.assert_gate` (gagal bila ada CRITICAL) |
| `wf_05_stg_to_mart.hwf` | `mart.refresh_dims` → `pl_05_dim_package_scd2.hpl` (Dimension lookup/update, SCD2 lisensi + repo) → `mart.refresh_facts` (satu tanggal snapshot) |
| `wf_06_reconcile.hwf` | REC sumber ↔ sumber → REC-ROW-01/REC-SUM-01 (stg ↔ mart) → freshness → gagal bila ada selisih mart yang tidak dijelaskan |

Perintah host untuk menjalankan `wf_02` sampai `wf_06`, satu `RUN_ID`, dan verifikasi KPI tersedia pada
[README langkah 4–5](README.md#4-isi-mart), lengkap untuk PowerShell dan Linux/Git Bash.
Setiap kegagalan workflow menghentikan rangkaian. `hop-run` langsung digunakan di terminal Workbench;
dari terminal host, gunakan `docker compose exec` seperti pada panduan tersebut.

`SNAPSHOT_DATE=YYYY-MM-DD` opsional. Saat kosong, tanggal dipilih sekali pada awal run dan disimpan di
`ops.snapshot_context`; retry dan `wf_06` dengan `RUN_ID` sama memakai tanggal yang sama, termasuk setelah
tengah malam. Tanggal eksplisit yang berbeda untuk run lama ditolak: gunakan `RUN_ID` baru untuk snapshot baru.
Airflow memasok tanggal WIB dari waktu mulai DagRun yang tetap sepanjang retry.
Tanggal lampau dibangun dari staging saat ini, bukan histori asli. Perubahan SCD2 berlaku pada tanggal
observasi run (`observed_on`), sedangkan fact memilih versi package yang berlaku pada tanggal snapshot.
Backfill tidak menulis atribut terkini kembali ke versi dimensi historis.
Tanggal rilis yang belum diketahui tetap `NULL` pada libyears/patch lag; coverage libyears mencatatnya.
Jejak: `ops.pipeline_runs` (status per workflow), `ops.step_log` (baris masuk/keluar/ditolak, durasi, versi data per langkah), `ops.freshness_log`.
Uji regresi lokal tanpa Docker:
`python -B -m unittest discover -s tests -p 'test_*.py'` dan `bash tests/test_mart_test_helpers.sh`.
Uji integrasi: `bash tests/run_mart_tests.sh` membuat database unik sementara dan menghapusnya saat selesai/gagal.
Test memeriksa exit status, kelengkapan pasangan aplikasi–KPI, NULL tanggal, duplikasi rilis, urutan prerelease,
tanggal run, dan backfill setelah perubahan SCD2. Bukti run perbaikan PR #3:
`docs/evidence/EV-G5-03_pr3_regressions.txt`; EV-G5-01/02 adalah bukti run sebelumnya.

## 5. Checklist bukti G2

| ID | Bukti | File | Status |
| --- | --- | --- | --- |
| EV-G2-01 | Diagram arsitektur + ADR | `docs/ARCHITECTURE_DEPRISK.md` | Draf, review tim |
| EV-G2-02 | Kontrak data & lineage | Workbook: Data_Contract, Mapping_Lineage | Draf |
| EV-G2-03 | Aturan DQ + uji idempotensi pada sampel | Workbook DQ_Rules; bagian 4 | Draf; screenshot dari laptop tim |
| EV-G2-04 | Rencana akses & keamanan | `docs/SOURCE_ACCESS_DEPRISK.md`, Governance | Terms belum dicek |
| EV-G2-05 | Persetujuan dosen | — | Belum |

## 6. Pemetaan ke aturan dosen

- **>10 tabel/sumber:** 5 sumber, 7 sistem API, 19 tabel staging + 2 crosswalk.
- **Referensi:** proposal memakai sumber terverifikasi (OSV, deps.dev, Cox et al. 2015 untuk libyears).
- **Template:** workbook diisi mulai baris 7, rumus dan validasi dosen tidak diubah (recalc: 0 error).
- **Infra dosen:** basis tetap paket dosen (PostgreSQL, Hop Workbench, CloudBeaver, Airflow, Superset); service dan demo yang tidak dipakai DepRisk dihapus, dicatat di bagian 3.

## 7. Sisa pekerjaan tim

1. Pastikan persetujuan tertulis dosen untuk G2 tercatat; tanyakan apakah komponen streaming wajib.
2. Cek dan catat terms/lisensi tiap sumber (SOURCE_ACCESS bagian 2) di sheet Sources.
3. Review semua baris draf di workbook; isi Rule_Owner dengan nama asli.
4. Jalankan bagian 4 di laptop, ambil screenshot sebagai bukti.
5. G3+: bangun workflow Hop `wf_<nn>_*.hwf` lainnya (`python tests/validate_package.py` menampilkan yang belum ada).
6. ADR-04: langkah GitHub harus meminta kedua URL kandidat jika registry dan deps.dev berbeda.

## 8. Pengungkapan AI

SQL, DAG, dokumen, dan draf workbook disiapkan dengan bantuan Claude (AI) lalu diuji pada data sampel. Kelompok bertanggung jawab mereview, memahami, dan memiliki seluruh isi sebelum dikumpulkan.
