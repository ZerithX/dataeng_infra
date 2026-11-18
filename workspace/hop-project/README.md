# Apache Hop project `capstone-local` (Dependency Risk Mart)

| Path | Isi |
| --- | --- |
| `workflows/wf_dep_ingest.hwf` | API → `raw.api_response` (parameter `RUN_ID`, `SOURCE_SYSTEM`) |
| `pipelines/pl_dep_ingest_rest.hpl` | Generik GET: Table input `ops.v_ingest_request` → Delay → REST client → `ops.ingest_landing` |
| `pipelines/pl_dep_ingest_osv_querybatch.hpl` | OSV POST querybatch (body dari `ops.v_osv_querybatch_body`) → `ops.ingest_landing` |
| `pipelines/pl_dep_ingest_github.hpl` | GitHub: Get variables (token) → Throttle → Filter (token?) → REST dengan/tanpa Authorization → landing |
| `workflows/wf_dep_ingest_registry.hwf`, `_osv.hwf`, `_depsdev.hwf`, `_github.hwf` | Satu workflow per sumber (dipanggil DAG) |
| `workflows/wf_dep_ingest_all.hwf` | Semua ingestion berurutan (demo/manual) |
| `environments/docker-local.json` | Variabel environment: host DB, base URL API, throttle, User-Agent (tanpa password/token) |
| `metadata/rdbms/lab-postgres.json` | Koneksi PostgreSQL; password lewat `${LAB_DB_PASSWORD}` (dikirim `HOP_OPTIONS`) |
| `metadata/*-run-configuration/local.json` | Run configuration `local` yang dipakai `hop-run -r local` dan Airflow |

Setup sekali: `.\scripts\lab.ps1 hop-setup` (mendaftarkan project `capstone-local` dan environment `docker-local`).

Jalankan: `.\scripts\lab.ps1 ingest all` (atau `registry`, `osv`, `depsdev`, `github`), atau di Hop GUI buka `wf_dep_ingest_all.hwf` → Run → isi parameter `RUN_ID`.

Workflow yang masih harus dibuat (dipanggil DAG `dep_risk`): `wf_dep_manifest`, `wf_dep_staging`,
`wf_dep_crosswalk`, `wf_dep_quality`, `wf_dep_mart`, `wf_dep_reconcile`. Cek dengan `python tests/validate_package.py`.

Aturan: jangan simpan password atau token di file `.hpl`/`.hwf`/metadata; retry hanya di Airflow, bukan di Hop.
