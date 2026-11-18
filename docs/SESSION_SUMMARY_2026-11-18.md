# Ringkasan Sesi Kerja — Infra & Ingestion DepRisk

Tanggal: 18–19 November 2026 · Disiapkan dengan bantuan AI (Claude), wajib direview kelompok.

## 1. Konteks dan keputusan

| Topik | Keputusan |
| --- | --- |
| Studi kasus | **Dependency Risk Mart** (bukan F1 Pitwall); progress sudah dipresentasikan |
| Batch vs streaming | **Batch harian** (sumber semua REST API pull, data kecil, target freshness ≤ 24 jam). Streaming wajib/tidak: **belum ditanyakan ke dosen** |
| Ingestion | Di Apache Hop, *metadata-driven* (ADR-05); Python boleh sebagai cadangan (ADR-05a) |
| Infra | Dirampingkan: hanya service yang dipakai DepRisk |
| Superset | Disimpan untuk dashboard G7 |
| MySQL + demo dosen | Dihapus (masih ada di riwayat git) |

## 2. Infra setelah dirampingkan

| Profile | Service | URL / port |
| --- | --- | --- |
| core | PostgreSQL 16 | `localhost:55432` |
| core | Workbench (Hop 2.19 GUI/CLI, VSCodium, Python) | https://localhost:3001 |
| core | CloudBeaver | http://localhost:8978 |
| orchestration | Airflow 3 + Hop CLI | http://localhost:8086 |
| bi | Superset | http://localhost:8088 |

Dihapus: MySQL, Kafka, Flink, Spark/Iceberg, MinIO, Grafana, Keycloak, OpenMetadata, demo sales/LABFIK/Zabbix/OCS, Java sample, manual & QA dosen, `FILE_MANIFEST*`.

Perubahan script/compose:
- `up` **tidak lagi `--build`**; image build punya nama tetap (`dep-risk-lab-workbench`, `-airflow`, `-superset`) sehingga image lama dipakai ulang. Rebuild sengaja: `lab.ps1 build <service>`.
- Build context per folder `docker/<service>` (tidak mengirim seluruh repo).
- Perintah baru: `apply-sql`, `load-sample`, `ingest`, `build`; dihapus: `hop-demo`, `seed`, `reset-demo`.

## 3. Masalah paket dosen yang diperbaiki

| Gejala | Penyebab | Perbaikan |
| --- | --- | --- |
| `Workflow run configuration 'local' could not be found` | metadata run configuration tidak ada | `hop-project/metadata/*-run-configuration/local.json` |
| Hop: `password authentication failed` | Hop tidak membaca env OS sebagai `${VAR}` | `HOP_OPTIONS=-DLAB_DB_PASSWORD=...` di `compose.yaml` |
| Hop GUI: `Unable to write event ... ./audit` | folder audit default `/opt/hop/audit` milik root | `HOP_AUDIT_FOLDER=/config/hop-audit` |
| Hop GUI: `No database connection is defined` | GUI terbuka di project `default` | `hop-setup` men-set default project `capstone-local` + env `docker-local` |
| `Unable to parse URL jdbc:postgresql://${LAB_DB_HOST}...` | environment `docker-local` belum dipilih | pilih environment (ikon kubus, kiri bawah Hop) |
| Project duplikat `hop-project` | folder dibuka sebagai project baru di GUI | dihapus dari config; jangan "add project" untuk folder ini |

## 4. Ingestion API → raw (selesai)

```
manifest di raw ─► ops.v_ingest_request (daftar request dari manifest + ops.endpoint_registry)
                   │
   ┌───────────────┼──────────────────────────┬──────────────────────────┐
pl_01_api_to_raw_rest.hpl            pl_01_api_to_raw_osv_querybatch.hpl   pl_01_api_to_raw_github.hpl
(GET: PyPI, npm, Packagist,       (POST 1 body, 20 query)            (token opsional, 22 repo)
 OSV vuln, deps.dev ver/proj)
   └───────────────┴──────────────────────────┴──────────────────────────┘
                   ▼
           ops.ingest_landing ─► ops.publish_landing() ─► raw.api_response (JSON utuh, SHA-256)
                                                        ─► ops.load_log / ops.pipeline_runs
```

| File | Fungsi |
| --- | --- |
| `sql/postgres-init/06-dep-ingest.sql` | landing, view request, body OSV, publish, assert, helper URL |
| `pl_01_api_to_raw_rest.hpl` | generik GET (6 endpoint); GitHub sengaja dikecualikan |
| `pl_01_api_to_raw_osv_querybatch.hpl` | OSV POST querybatch; `request_body` ikut disimpan (staging memasangkan hasil per urutan) |
| `pl_01_api_to_raw_github.hpl` | GitHub; token via *Get variables* (tidak lewat DB), cabang token/anonim, simpan response header |
| `wf_01_api_to_raw.hwf` | Clear landing → pipeline → Publish → Check → Success (gagal: Publish partial → Abort) |
| `wf_01_api_to_raw_registry/_osv/_depsdev/_github.hwf` | satu workflow per sumber (dipanggil DAG) |
| `wf_01_api_to_raw_all.hwf` | registry → osv → depsdev → github (demo/manual) |

Kenapa hanya 3 `.hpl`: 6 endpoint GET bentuknya sama (URL dan jeda dari database), jadi satu pipeline. OSV (POST) dan GitHub (token) berbeda bentuk sehingga dipisah.

Sifat yang dibangun:
- **Idempoten**: payload sama tidak disimpan dua kali (SHA-256).
- **Resume**: retry dengan `RUN_ID` sama hanya mengambil request yang belum `SUCCESS`.
- **Watermark OSV**: detail advisory diambil ulang hanya jika `modified` lebih baru dari yang di raw.
- **Throttle per sumber** dari `ops.endpoint_registry` (npm & GitHub 1 s, lainnya 0,2 s).
- **ADR-04**: kandidat repo dari registry **dan** deps.dev diminta ke GitHub bila berbeda.
- **Status**: 200 JSON → `SUCCESS`; 404 → `NOT_FOUND` (tidak gagal); lainnya/non-JSON → `FAILED` (workflow gagal → Airflow retry), plus `ratelimit-remaining`/`retry-after` untuk GitHub.

## 5. Hasil uji (API asli)

| Uji | Hasil |
| --- | --- |
| Registry (`LIVE-1`) | 20 request: 12 baru (npm, Packagist), 8 PyPI sama |
| OSV (`LIVE-1`) | querybatch 20 query/20 hasil; hanya 8 advisory berubah yang diambil |
| deps.dev (`LIVE-1`) | 32 request (16 versi + 16 project) |
| GitHub tanpa token (`GH-1`) | 21 sukses, `substack/minimist` 404 → `NOT_FOUND` |
| GitHub token palsu | 401 lewat jalur token; token tidak tersimpan di DB (state dikembalikan) |
| GitHub token asli (`GH-TOKEN-1`) | 22 lewat jalur token, kuota 5.000/jam, 0 kebocoran token |
| Semua sumber diulang (`LIVE-2`, `LIVE-3`) | 0 baris baru (idempoten) |
| Gangguan jaringan nyata (OSV timeout) | jalur Publish partial → Abort; run ulang `RUN_ID` sama melanjutkan |
| Data live → staging/DQ | `stg.refresh_all()` OK, `dq.run_checks()` 0 CRITICAL |
| Crosswalk repo | `node-fetch` RESOLVED_BY_GITHUB, `minimist` CONFLICT |
| DB dari volume kosong | 01, 03–06 jalan tanpa error |

## 6. Status pipeline

| Tahap | Workflow Hop | Logika SQL |
| --- | --- | --- |
| Manifest → raw | ❌ `wf_01_repo_to_raw_manifest` (manifest masih dari sampel) | ❌ |
| API → raw | ✅ 6 `.hwf` + 3 `.hpl` | ✅ |
| raw → stg | ❌ `wf_02_raw_to_stg` | ✅ `stg.refresh_all()` |
| stg → mdm | ❌ `wf_03_stg_to_mdm` | ✅ `mdm.refresh_*()` |
| Data quality | ❌ `wf_04_dq_quality_gate` | ✅ `dq.run_checks()` |
| stg → mart → semantic | ❌ `wf_05_stg_to_mart` | ❌ (baru tabel di `05`) |
| Reconcile | ❌ `wf_06_reconcile` | ✅ `ops.reconcile()` |

`python tests/validate_package.py` menampilkan workflow yang masih dipanggil DAG tapi belum ada.

## 7. Langkah berikutnya

1. `wf_02_raw_to_stg`, `wf_03_stg_to_mdm`, `wf_04_dq_quality_gate`, `wf_06_reconcile` (cepat: memanggil fungsi yang ada).
2. `wf_05_stg_to_mart`: tulis pengisian dimensi/fakta + view `semantic.*`. Opsi: `.hpl` dengan *Dimension lookup/update* untuk SCD2 `dim_package` (bagus untuk demo Hop).
3. `wf_01_repo_to_raw_manifest`: **putuskan aplikasi yang dianalisis** (3 aplikasi contoh vs aplikasi nyata kelompok).
4. Jalankan DAG `dep_risk` penuh di Airflow (`lab.ps1 up orchestration`).
5. Dashboard Superset dari `semantic.*` (G7), dengan atribusi OSV/deps.dev CC-BY 4.0.

Keputusan terbuka:
- Streaming wajib atau tidak → tanya dosen.
- `minimist` CONFLICT vs RESOLVED (aturan di `mdm.refresh_package_identity`).
- Isi `DEP_USER_AGENT` di `environments/docker-local.json` dengan email kelompok (masih `GROUP_EMAIL_HERE`).

## 8. Cara menjalankan

```powershell
.\scripts\lab.ps1 init          # sekali per laptop (password acak, .env sendiri)
.\scripts\lab.ps1 up core       # tanpa build paksa
.\scripts\lab.ps1 apply-sql     # volume PostgreSQL lama
.\scripts\lab.ps1 hop-setup     # sekali: project capstone-local + env docker-local
.\scripts\lab.ps1 load-sample   # manifest + sampel -> raw
.\scripts\lab.ps1 ingest all    # atau registry | osv | depsdev | github | PYPI
```

Hop GUI: https://localhost:3001 → Applications → Development → Apache Hop GUI → kiri bawah pastikan project `capstone-local` dan environment `docker-local` → buka `workflows/wf_01_api_to_raw_all.hwf` (Ctrl+O atau Explorer) → Run, isi `RUN_ID` baru.

## 9. Catatan untuk anggota tim

- **Token GitHub**: fine-grained, *public repositories read-only*, isi di `.env` (`GITHUB_TOKEN=`), lalu `lab.ps1 up core`. Jangan commit/screenshot; jangan *Preview* transform setelah "Token from environment" di Hop GUI. Tanpa token tetap jalan (60 request/jam).
- **Login Workbench 401**: pakai `WEBTOP_USER`/`WEBTOP_PASSWORD` dari `.env` milik sendiri; coba jendela Incognito.
- **`port is already allocated`**: port dipakai container lab lain (`docker ps`); hentikan atau ganti `WORKBENCH_PORT`/`CLOUDBEAVER_PORT`/`PG_PORT` di `.env`.
- **Gangguan koneksi sesaat** ke Google/GitHub dapat terjadi; workflow gagal dengan aman dan cukup dijalankan ulang (Airflow retry otomatis).
- Perubahan sejak commit `1a66581` (pipeline OSV/deps.dev/GitHub, workflow per sumber, update DAG/script/docs) **belum di-commit**.
