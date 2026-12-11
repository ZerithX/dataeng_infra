# Ringkasan sesi 26 Nov 2026: WP2 lockfile (termasuk cara B untuk bun.lock)

Untuk melanjutkan di chat baru. Branch: `feat/manifest-lockfiles` (dibuat dari `feat/kev-epss`, PR #4 WP1 masih OPEN).
**Belum ada commit.** Disiapkan dengan bantuan Claude; kelompok mereview.

## 1. Tujuan WP2
- Manifest asli menggantikan 3 aplikasi sampel G1: tiga aplikasi RealWorld publik + aplikasi private (bun.lock, frontend saja).
- Syarat rubrik 8 sumber benar-benar aktif (PyPI dari Flask, Packagist dari Laravel, npm dari Node dan bun.lock).
- Flag `is_dev` / `is_direct` per dependency, dependency usang dibuang dari staging, batch OSV per 1.000 versi.

## 2. Keputusan yang sudah diambil
| Topik | Keputusan |
| --- | --- |
| Aplikasi publik | `realworld-node` (package-lock.json), `realworld-flask` (Pipfile.lock + Pipfile), `realworld-laravel` (composer.lock + composer.json); dikunci ke commit SHA di `ops.app_inventory` |
| Aplikasi private | **Cara B**: file bun.lock ditaruh di `workspace/data/manifests/private/<nama-samaran>/bun.lock`, dibaca Hop. Tanpa token, tanpa nama repo asli |
| Izin pemilik | Sudah ada (kata user), termasuk pengiriman nama paket + versi ke OSV, npm, deps.dev, GitHub, EPSS. Bukti izin disimpan di luar repo, referensinya di sheet Sources |
| Aplikasi sampel G1 | Tetap di raw sebagai bukti G1, `active = false` di `ops.app_inventory`. `load_sample_to_raw.py` menyalakannya lagi (dipakai database uji) |
| Nama di output | Nama samaran (`app-private-01`) di mart, dashboard, laporan, screenshot |

## 3. Alur yang dibangun
```
ops.app_inventory (GITHUB, commit tetap)            workspace/data/manifests/private/<app>/bun.lock (Git-ignored)
        │ wf_01_api_to_raw (SOURCE_SYSTEM=MANIFEST)          │ pl_01_file_to_raw_manifest.hpl
        │ GET raw.githubusercontent.com                      │ Load file content in memory → Get variables → ops.file_landing
        │                                                    │ ops.stage_manifest_files(run) → ops.ingest_landing
        └──────────────► ops.publish_landing ◄───────────────┘
                         raw.api_response, source MANIFEST
                         (JSON apa adanya; bun.lock/Pipfile disimpan {"raw_text": ...})
                                 │
                         stg.manifest_entries()  ← parser 4 format + sampel G1
                                 │
                         stg.refresh_manifest() → stg.manifest_dependency (PK project, package, version; prune)
                                 │
          ops.v_ingest_request / ops.v_osv_querybatch_body juga memakai stg.manifest_entries()
```
Workflow pembungkus: `wf_01_repo_to_raw_manifest.hwf` = GitHub dulu, lalu file lokal, lalu publish + cek gagal.
Parameter `MANIFEST_DIR` (default `${PROJECT_HOME}/../data/manifests/private`). `lab.ps1 ingest manifest` / `lab.sh ingest manifest`.

## 4. File yang berubah / baru
| File | Isi |
| --- | --- |
| `.gitignore` | `workspace/data/manifests/private/*` kecuali README |
| `workspace/data/manifests/private/README.md` | Cara menaruh file private |
| `workspace/data/manifests/fixtures/` | 4 lockfile buatan (bun, npm, pip, php) + README, untuk uji offline |
| `sql/postgres-init/03-dep-core.sql` | `ops.app_inventory` + 6 baris; endpoint MANIFEST `lockfile` (GET) dan `file`; SRC-01 diperbarui; aturan DQ-MAN-01 (WARNING), DQ-MAN-02 (CRITICAL) |
| `sql/postgres-init/04-dep-staging.sql` | PK manifest jadi (project, package, version) + `install_path`; `ops.try_jsonb` dipindah ke sini juga; `stg.bun_json`, `stg.v_manifest_file`, `stg.manifest_entries()`, `stg.v_manifest_unresolved`; `refresh_manifest` baru (prune); DQ-MAN-01/02 di `dq.run_checks` |
| `sql/postgres-init/05-dep-mart.sql` | `dim_project.is_active`, view `mart.v_dim_project_active`; semua view `semantic.*` hanya aplikasi aktif |
| `sql/postgres-init/06-dep-ingest.sql` | `dep` CTE dari parser; cabang MANIFEST; OSV vuln dari semua querybatch terbaru; `v_osv_querybatch_body` per 1.000 (`manifest-batch-NN`); publish membungkus teks non-JSON; `ops.file_landing` + `ops.stage_manifest_files` |
| `workspace/hop-project/pipelines/pl_01_file_to_raw_manifest.hpl` | Baru |
| `workspace/hop-project/workflows/wf_01_repo_to_raw_manifest.hwf` | Baru |
| `pl_01_api_to_raw_rest.hpl` | Base URL `MANIFEST` → `${GITHUB_RAW_URL}` |
| `pl_01_api_to_raw_osv_querybatch.hpl` | Satu request per batch (`b.batch_key`) |
| `environments/docker-local.json` | `GITHUB_RAW_URL` |
| `dep_risk_dag.py`, `lab.ps1`, `lab.sh`, `validate_package.py` | Workflow manifest terdaftar; target `ingest manifest` |
| `workspace/python/verify_kpis.py` | Parser lockfile Python sendiri (independen dari SQL); hanya aplikasi aktif; KPI-01/06 runtime, KPI-03 direct runtime; semua querybatch |
| `workspace/python/load_sample_to_raw.py` | Menyalakan aplikasi SAMPLE |
| `tests/run_mart_tests.sh` | TEST-19 (ingestion file + rerun 0 baris), TEST-20 (hasil 4 parser, entri non-registry, folder tidak sah = 422) |

## 5. Yang sudah terbukti
- `wf_01_repo_to_raw_manifest` di labdata: 5 file GitHub + 1 bun.lock fixture masuk raw; bun.lock dan Pipfile tersimpan sebagai teks.
- Parser (labdata): Node 773 entri (664 dev, 39 direct), Flask 47 (13 dev, 20 direct), Laravel 90 (43 dev, 9 direct). 878 versi unik → 1 batch OSV.
- Fixture bun.lock: alias `npm:minimist`, key bersarang `vite/lodash` (dev), `workspace:` ditandai tidak bisa dicek, koma di dalam string tidak rusak.
- Parser Python verifier = hasil yang diharapkan di 4 fixture. `python tests/validate_package.py` PASS; unit test verifier OK.
- Fixture bun.lock sudah dihapus lagi dari raw labdata (hanya data uji).

## 6. Yang BELUM selesai (lanjutkan dari sini)
1. **Perbaiki uji TEST-20 terakhir** di `tests/run_mart_tests.sh` (sekitar baris 150): perintah `val` menjalankan dua SELECT sekaligus. Ganti jadi:
   ```bash
   must psql_ -q -c "INSERT INTO ops.file_landing VALUES ('MAN3', '/x/manifests/private/Bad Name/bun.lock', '{}')" \
     -c "SELECT ops.stage_manifest_files('MAN3')"
   check_value TEST-20 'NEGATIVE an unsupported folder name is rejected (HTTP 422)' '422' \
     val "SELECT http_status FROM ops.ingest_landing WHERE run_id='MAN3'"
   ```
   (Hapus juga baris `DELETE FROM ops.file_landing` di sana.)
2. **Jalankan `bash tests/run_mart_tests.sh`** sampai semua lulus (sebelumnya 32; sekarang + TEST-19/20). Run terakhir terputus.
   Database uji sisa run terputus perlu dihapus: `DROP DATABASE labtest_mart_20261126070455_1570;`
3. **Ingestion penuh labdata** (`wf_01_api_to_raw_all`, RUN_ID `WP2-LIVE-1`, 18 menit) **berhenti di GitHub**:
   registry 822 request (815 baru), OSV querybatch 1 + 204 advisory, deps.dev 794 versi + 430 project: semua SUCCESS.
   GitHub gagal sebelum request pertama: `cannot call jsonb_each_text on a non-object`. Penyebab: sebagian paket PyPI
   punya `info.project_urls = null` (JSON null, bukan SQL NULL). `COALESCE(x, '{}')` tidak menangkapnya.
   Perbaikan: ganti `jsonb_each_text(COALESCE(<expr>, '{}'))` untuk `project_urls` menjadi
   `jsonb_each_text(CASE jsonb_typeof(<expr>) WHEN 'object' THEN <expr> ELSE '{}' END)` di
   `06-dep-ingest.sql` (cabang GITHUB di `ops.v_ingest_request`) **dan** `04-dep-staging.sql` (`stg.refresh_pypi`). Cek juga
   pola `COALESCE(..., '{}')` / `'[]'` lain pada data registry yang bisa berisi JSON null.
   Lalu jalankan ulang dengan RUN_ID `WP2-LIVE-1` (yang sudah sukses dilewati): GitHub (~600 repo × 1 s), KEV, EPSS.
   Cek: `SELECT source_system, status, message FROM ops.pipeline_runs WHERE run_ref='WP2-LIVE-1';`
4. **Terapkan SQL terbaru ke labdata** (`lab.ps1 apply-sql`): 04 (perbaikan filter `node_modules/`) dan 05 (is_active) belum diterapkan ulang setelah perubahan terakhir.
5. Lalu `wf_02` … `wf_06` di labdata, cek `semantic.v_kpi` (sekarang 3 aplikasi RealWorld), jalankan `verify_kpis.py`, cek DQ-VER-01 (versi npm yang tidak ditemukan bisa memicu karantina CRITICAL), DQ-MAN-01/02.
6. **Taruh bun.lock asli** di `workspace/data/manifests/private/app-private-01/bun.lock` (jangan di-commit, jangan ditempel ke chat), lalu `lab.ps1 ingest manifest` dan pipeline lanjutan.
7. Dokumen: README (bagian WP2), ADR baru (cara B / app_inventory), SOURCE_ACCESS SRC-01, workbook (Sources SRC-01, DQ_Rules DQ-MAN-01/02, Tests TEST-19/20, KPIs angka final, Evidence_Index), bukti `docs/evidence/EV-WP2-01_*.txt`.
8. Commit (dipecah seperti WP1) dan PR; PR ini bergantung pada PR #4.

## 7. Catatan penting
- Batasan parser bun.lock: resolusi dependency hanya `K/N` lalu `N` (hoisting lebih dalam diperkirakan). Pipfile tanpa companion → semua dianggap direct.
- `is_direct` pada npm: paket di `devDependencies` yang juga dibutuhkan runtime dihitung sebagai direct runtime (flag `dev` npm = false), jadi Node punya 13 direct runtime, bukan 11.
- Ambang EPSS 0,1 dan prioritas masih perlu disetujui kelompok (dari WP1).
- Lisensi repo Node tidak terdeteksi GitHub; `package.json` menyebut MIT.
