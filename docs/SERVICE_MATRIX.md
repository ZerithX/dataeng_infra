# Service Matrix

| Profile | Service | Image | Port (localhost) | Dipakai untuk |
| --- | --- | --- | --- | --- |
| core | PostgreSQL | `postgres:16` | 55432 | Semua layer DepRisk (`raw`, `stg`, `mdm`, `dq`, `mart`, `semantic`, `ops`) |
| core | Workbench: Webtop XFCE + Hop 2.19 + VSCodium + Java 21 + Python | `dep-risk-lab-workbench` (build `docker/workbench`) | 3001 HTTPS | Membuat dan menjalankan workflow Hop, script Python |
| core | CloudBeaver Community | `dbeaver/cloudbeaver:latest` | 8978 | Query dan cek data |
| orchestration | Airflow 3.1.2 + Hop CLI | `dep-risk-lab-airflow` (build `docker/airflow`) | 8086 | DAG `dep_risk` harian 03:17 WIB |
| bi | Superset | `dep-risk-lab-superset` (build `docker/superset`) | 8088 | Dashboard konsumen dari `semantic.*` (G7) |

**Wajib:** core. **Opsional:** orchestration (G6), bi (G7). RAM host: core 16 GB, semua profil 16–24 GB.

Image build punya nama tetap, jadi `up` memakai image yang sudah ada dan hanya build bila belum ada.
`cloudbeaver:latest` tidak di-pin; kunci digest bila butuh reproducibility penuh.

Airflow memakai `standalone` dengan metadata SQLite: cukup untuk lab lokal satu pengguna, bukan scheduler multi-user yang aman.
Superset memakai metadata SQLite lokal (`superset_data`).

Dihapus 18 Nov 2026 karena tidak dipakai DepRisk (lihat riwayat git): MySQL, Kafka, Flink, Spark/Iceberg, MinIO, Grafana, Keycloak, OpenMetadata.
