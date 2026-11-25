# Apache Hop project `capstone-local` (Dependency Risk Mart)

| Path | Isi |
| --- | --- |
| `workflows/wf_01_api_to_raw.hwf` | API → `raw.api_response` (parameter `RUN_ID`, `SOURCE_SYSTEM`) |
| `pipelines/pl_01_api_to_raw_rest.hpl` | Generik GET: Table input `ops.v_ingest_request` → Delay → REST client → `ops.ingest_landing` |
| `pipelines/pl_01_api_to_raw_osv_querybatch.hpl` | OSV POST querybatch (body dari `ops.v_osv_querybatch_body`) → `ops.ingest_landing` |
| `pipelines/pl_01_api_to_raw_github.hpl` | GitHub: Get variables (token) → Throttle → Filter (token?) → REST dengan/tanpa Authorization → landing |
| `workflows/wf_01_api_to_raw_registry.hwf`, `_osv.hwf`, `_depsdev.hwf`, `_github.hwf` | Satu workflow per sumber (dipanggil DAG) |
| `workflows/wf_01_api_to_raw_all.hwf` | Semua ingestion berurutan (demo/manual) |
| `workflows/wf_02_raw_to_stg.hwf` | Refresh semua tabel staging dengan `SELECT * FROM stg.refresh_all()` |
| `workflows/wf_03_stg_to_mdm.hwf` | Refresh identitas package dan vulnerability dengan fungsi `mdm.refresh_*()` |
| `workflows/wf_04_dq_quality_gate.hwf` | Jalankan `dq.run_checks()` dan blokir bila ada kegagalan CRITICAL |
| `environments/docker-local.json` | Variabel environment: host DB, base URL API, throttle, User-Agent (tanpa password/token) |
| `metadata/rdbms/lab-postgres.json` | Koneksi PostgreSQL; password lewat `${LAB_DB_PASSWORD}` (dikirim `HOP_OPTIONS`) |
| `metadata/*-run-configuration/local.json` | Run configuration `local` yang dipakai `hop-run -r local` dan Airflow |

Setup sekali: `.\scripts\lab.ps1 hop-setup` (mendaftarkan project `capstone-local` dan environment `docker-local`).

Jalankan: `.\scripts\lab.ps1 ingest all` (atau `registry`, `osv`, `depsdev`, `github`), atau di Hop GUI buka `wf_01_api_to_raw_all.hwf` → Run → isi parameter `RUN_ID`.

Workflow yang masih harus dibuat (dipanggil DAG `dep_risk`): `wf_01_repo_to_raw_manifest`,
`wf_05_stg_to_mart`, `wf_06_reconcile`. Cek dengan `python tests/validate_package.py`.

Aturan: jangan simpan password atau token di file `.hpl`/`.hwf`/metadata; retry hanya di Airflow, bukan di Hop.
