# Dependency Risk Mart — Paket G2 (Arsitektur, Kontrak Data, Akses)

Versi 0.1 · 12 November 2026 · disiapkan dengan bantuan AI (Claude), wajib direview kelompok.

> Status: **ide alternatif**. Tim belum memutuskan antara F1 Pitwall (`../f1_pitwall_infra`) dan Dependency Risk.
> Gate G2 tetap butuh persetujuan tertulis dosen (jangan tandai APPROVED sendiri).

## 1. Yang ditambahkan ke paket infra dosen

| File | Isi |
| --- | --- |
| `sql/postgres-init/03-dep-core.sql` | `raw.api_response` (JSONB), `ops.source_inventory`, `ops.endpoint_registry` (9 endpoint), `ops.load_log`, `ops.reconciliation`, `mdm.*`, `dq.rule_catalog` (10 aturan), `dq.quarantine`, `dq.scorecard` |
| `sql/postgres-init/04-dep-staging.sql` | 19 tabel `stg.*`, fungsi refresh (idempoten), crosswalk `mdm`, `dq.run_checks()`, `ops.reconcile()`, view ekspor workbook |
| `sql/postgres-init/05-dep-mart.sql` | Star schema: 4 fakta, 8 dimensi (SCD2 `dim_package`), role `dep_loader`, `dep_transformer`, `analyst_ro` |
| `modules/airflow/dags/dep_risk_dag.py` | DAG harian 03:17 WIB, 10 task `hop-run`, retry 2× |
| `workspace/hop-project/environments/docker-local.json` | Variabel URL API (tanpa token) |
| `workspace/python/load_sample_to_raw.py` | Memuat sampel `workspace/data/dep_sample` ke raw (untuk dev/test) |
| `workspace/data/dep_sample/` | Sampel EV-G1-01 (337 respons API, 11 MB) |
| `compose.yaml` | Hanya tambah `GITHUB_TOKEN: ${GITHUB_TOKEN:-}` di workbench dan airflow |
| `.env.example`, `.gitignore` | `GITHUB_TOKEN=` kosong; abaikan backups/, file lock Office |
| `docs/ARCHITECTURE_DEPRISK.md` + `architecture_deprisk.png` | EV-G2-01: layer, alur, ADR-01..05, target NFR |
| `docs/SOURCE_ACCESS_DEPRISK.md` | EV-G2-04: akses per sumber, checklist terms, secret, role |
| `docs/03_..._Workbook_DepRisk_v0.1.xlsx` | EV-G2-02: draf Sources, Data_Contract (25 CDE), Mapping_Lineage, DQ_Rules, KPIs, Tests, Governance |

## 2. Setup

```powershell
cd dep_risk_infra
.\scripts\lab.ps1 init          # buat .env (password acak)
# opsional: isi GITHUB_TOKEN di .env (fine-grained, public repo, read-only)
.\scripts\lab.ps1 up core       # PostgreSQL + Workbench + CloudBeaver
.\scripts\lab.ps1 up orchestration   # Airflow (G6)
```

Script 03–05 jalan otomatis saat volume PostgreSQL pertama kali dibuat. Jika volume sudah ada, jalankan manual via CloudBeaver/psql.

## 3. Profil yang dipakai

`core` (PostgreSQL, Hop Workbench, CloudBeaver) dan `orchestration` (Airflow). Profil lain (Kafka, Spark, MinIO, Superset, dll.) tidak wajib; Superset opsional untuk konsumen di G7.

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
- **Infra dosen:** hanya ditambah, tidak ada service yang diubah selain variabel `GITHUB_TOKEN`.

## 7. Sisa pekerjaan tim

1. Putuskan F1 vs Dependency Risk, lalu minta persetujuan dosen.
2. Cek dan catat terms/lisensi tiap sumber (SOURCE_ACCESS bagian 2) di sheet Sources.
3. Review semua baris draf di workbook; isi Rule_Owner dengan nama asli.
4. Jalankan bagian 4 di laptop, ambil screenshot sebagai bukti.
5. G3+: bangun workflow Hop `wf_dep_*.hwf` (daftar di docstring DAG).
6. ADR-04: langkah GitHub harus meminta kedua URL kandidat jika registry dan deps.dev berbeda.

## 8. Pengungkapan AI

SQL, DAG, dokumen, dan draf workbook disiapkan dengan bantuan Claude (AI) lalu diuji pada data sampel. Kelompok bertanggung jawab mereview, memahami, dan memiliki seluruh isi sebelum dikumpulkan.
