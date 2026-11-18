# Apache Hop project `capstone-local` (Dependency Risk Mart)

| Path | Isi |
| --- | --- |
| `workflows/wf_dep_ingest.hwf` | API → `raw.api_response` (parameter `RUN_ID`, `SOURCE_SYSTEM`) |
| `pipelines/pl_dep_ingest_rest.hpl` | Table input `ops.v_ingest_request` → Delay → REST client → `ops.ingest_landing` |
| `environments/docker-local.json` | Variabel environment: host DB, base URL API, throttle, User-Agent (tanpa password/token) |
| `metadata/rdbms/lab-postgres.json` | Koneksi PostgreSQL; password lewat `${LAB_DB_PASSWORD}` (dikirim `HOP_OPTIONS`) |
| `metadata/*-run-configuration/local.json` | Run configuration `local` yang dipakai `hop-run -r local` dan Airflow |

Setup sekali: `.\scripts\lab.ps1 hop-setup` (mendaftarkan project `capstone-local` dan environment `docker-local`).

Jalankan: `.\scripts\lab.ps1 ingest PYPI`, atau di Hop GUI buka `wf_dep_ingest.hwf` → Run → isi parameter `RUN_ID`.

Workflow yang masih harus dibuat (dipanggil DAG `dep_risk`): `wf_dep_manifest`, `wf_dep_staging`,
`wf_dep_crosswalk`, `wf_dep_quality`, `wf_dep_mart`, `wf_dep_reconcile`. Cek dengan `python tests/validate_package.py`.

Aturan: jangan simpan password atau token di file `.hpl`/`.hwf`/metadata; retry hanya di Airflow, bukan di Hop.
