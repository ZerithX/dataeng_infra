# Dependency Risk Mart — Data Engineering Final Project

Pipeline batch harian yang mengumpulkan data dependency (manifest aplikasi, PyPI/npm/Packagist,
OSV, deps.dev, GitHub) ke PostgreSQL: `raw → stg → mdm → dq → mart → semantic`.
Detail proyek, bukti gate, dan hasil uji ada di **[README_DEPRISK.md](README_DEPRISK.md)**.

## Isi lab

| Profile | Service | Fungsi | URL / port |
| --- | --- | --- | --- |
| core | PostgreSQL 16 | Semua layer data (`labdata`) | `localhost:55432` |
| core | Workbench (Webtop XFCE) | Apache Hop 2.19 GUI + `hop-run`, VSCodium, Python, Java 21 | https://localhost:3001 |
| core | CloudBeaver | SQL client di browser | http://localhost:8978 |
| orchestration | Airflow 3 (+ Hop CLI) | Jadwal DAG `dep_risk` 03:17 WIB, retry | http://localhost:8086 |
| bi | Superset | Dashboard konsumen (G7) | http://localhost:8088 |

Image yang di-build (`dep-risk-lab-workbench`, `-airflow`, `-superset`) punya nama tetap:
`up` hanya mem-build kalau image belum ada. Rebuild sengaja: `lab.ps1 build <service>`.

## Mulai

PowerShell, dari folder repo (Git Bash/Linux: `bash scripts/lab.sh <perintah>` sama persis):

```powershell
.\scripts\lab.ps1 init          # sekali: buat .env dengan password acak
.\scripts\lab.ps1 up core       # PostgreSQL + Workbench + CloudBeaver
.\scripts\lab.ps1 apply-sql     # hanya jika volume PostgreSQL sudah ada dari sebelumnya
.\scripts\lab.ps1 hop-setup     # sekali: daftarkan project Hop capstone-local
.\scripts\lab.ps1 preflight     # cek container, objek DepRisk, tools Workbench
.\scripts\lab.ps1 load-sample   # sampel EV-G1-01 -> raw (manifest + respons API)
.\scripts\lab.ps1 ingest all    # PyPI/npm/Packagist, OSV, deps.dev -> raw.api_response
```

Opsional: `.\scripts\lab.ps1 up orchestration` (Airflow), `.\scripts\lab.ps1 up bi` (Superset).
Semua perintah: `.\scripts\lab.ps1 help`.

Jika PowerShell memblokir script: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\lab.ps1 <perintah>`.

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

Resource: core nyaman di RAM host 16 GB; tambah Airflow/Superset → 16–24 GB.
Masalah umum: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).
