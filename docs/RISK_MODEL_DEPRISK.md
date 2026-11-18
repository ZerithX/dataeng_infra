# Dependency Risk Mart — Model Risiko: Runtime vs Dev, Identitas Vulnerability

**Status: DRAF v0.1** · 19 November 2026 · disiapkan dengan bantuan AI (Claude), wajib direview dan diputuskan kelompok.

Dokumen ini menjelaskan cara proyek membaca lockfile aplikasi, membedakan dependency runtime dan dev,
menghitung vulnerability tanpa dobel, dan memprioritaskan risiko. Bagian bertanda **[KEPUTUSAN]** belum disepakati.

---

## 1. Tujuan

Pertanyaan bisnis: *"Library yang dipakai aplikasi kita, seberapa berisiko, dan mana yang harus diperbaiki duluan?"*

Angka mentah ("aplikasi punya 40 vulnerability") tidak cukup untuk mengambil keputusan, karena:
1. tidak semua library berjalan di production (sebagian hanya alat build/test);
2. satu vulnerability bisa tercatat dengan beberapa ID;
3. skor keparahan (CVSS) tidak mengenal konteks aplikasi.

## 2. Aplikasi uji [KEPUTUSAN]

| Item | Nilai |
| --- | --- |
| Repo | `gothinkster/node-express-realworld-example-app` (publik, contoh resmi RealWorld: Express + Prisma) |
| Branch / file | `master` / `package-lock.json` (lockfileVersion 3, 9.898 baris) |
| Alasan | 773 paket (di bawah batas 1.000 query OSV querybatch), repo publik, hanya lockfile yang dibaca |
| Kandidat berikutnya | `OWASP/NodeGoat` (1.479 paket, sengaja rentan; perlu querybatch dipecah per 1.000) |
| Data sampel lama | 3 aplikasi contoh EV-G1-01 tetap di raw sebagai bukti G1; manifest aktif diganti |

Komposisi lockfile (dibaca 19 Nov 2026):

| Kelompok | Jumlah |
| --- | --- |
| Dependency langsung runtime (`dependencies`) | 11 |
| Dependency langsung dev (`devDependencies`) | 28 |
| Semua paket runtime (langsung + tidak langsung) | 109 |
| Semua paket dev saja (`"dev": true`) | 664 |
| Total entri `node_modules/...` | 773 (687 nama unik; sebagian paket terpasang dalam lebih dari satu versi) |

## 3. Cara membaca `package-lock.json`

| Bagian | Lokasi (contoh RealWorld) | Isi | Dipakai untuk |
| --- | --- | --- | --- |
| Root `packages[""]` | mulai baris 7 (`dependencies` 11–23, `devDependencies` mulai 24) | `dependencies` / `devDependencies` dengan **range** (`^1.0.0`, `~4.18.1`) — sama dengan `package.json` | flag `is_direct` |
| `packages["node_modules/<nama>"]` | mis. `axios` baris 4552 | `version` **pasti** (`1.6.2`), `dev: true` jika hanya dev, `dependencies` milik paket itu | versi untuk OSV, flag `is_dev` |
| Paket bersarang `node_modules/a/node_modules/b` | — | versi kedua dari paket yang sama | baris terpisah (versi berbeda) |

Contoh: `package.json` menulis `axios ^1.0.0` ("versi 1.x apa pun"), lockfile mencatat yang terpasang `1.6.2`.
OSV hanya bisa mencocokkan vulnerability dengan **versi pasti**, karena itu sumber utama adalah lockfile.

Dependency runtime langsung aplikasi uji:

| Paket | `package.json` | Terpasang | Baris | Fungsi |
| --- | --- | --- | --- | --- |
| `@ngneat/falso` | ^7.1.1 | 7.1.1 | 2941 | data palsu (seed) |
| `@prisma/client` | ^4.16.1 | 4.16.2 | 3459 | akses database (ORM) |
| `axios` | ^1.0.0 | 1.6.2 | 4552 | HTTP client |
| `bcryptjs` | ^2.4.3 | 2.4.3 | 4792 | hash password |
| `body-parser` | ^1.20.2 | 1.20.2 | 4808 | membaca body request |
| `cors` | ^2.8.5 | 2.8.5 | 5242 | izin lintas domain |
| `express` | ~4.18.1 | 4.18.2 | 5992 | web framework |
| `express-jwt` | ^8.4.1 | 8.4.1 | 6033 | validasi login JWT |
| `jsonwebtoken` | ^9.0.2 | 9.0.2 | 7752 | token login |
| `slugify` | ^1.6.0 | 1.6.6 | 9135 | slug URL artikel |
| `tslib` | ^2.3.0 | 2.6.2 | 9535 | helper TypeScript |

## 4. Klasifikasi dependency

| | Langsung (`is_direct = true`) | Tidak langsung (`is_direct = false`) |
| --- | --- | --- |
| **Runtime** (`is_dev = false`) | ditulis tim di `dependencies`; berjalan di server | dibawa oleh dependency runtime; juga berjalan di server |
| **Dev** (`is_dev = true`) | ditulis tim di `devDependencies`; build/test/lint | dibawa oleh alat dev |

Aturan turunan dari lockfile:
- `is_direct` = nama paket ada di `packages[""].dependencies` atau `devDependencies` **dan** entri berada di `node_modules/<nama>` tingkat atas.
- `is_dev` = atribut `"dev": true` pada entri (npm menandai paket yang hanya dibutuhkan dev).

## 5. Jenis risiko

| Jenis | Sumber data | Runtime | Dev |
| --- | --- | --- | --- |
| **Vulnerability diketahui** (CVE/GHSA) | OSV querybatch + `/v1/vulns`, deps.dev advisory | dapat dieksploitasi lewat request ke aplikasi → **paparan langsung** | biasanya tidak terjangkau pengguna; relevan bila alat dijalankan pada input tak tepercaya |
| **Supply chain** (versi paket disusupi kode jahat) | tidak terdeteksi OSV sebelum dilaporkan; sinyal tidak langsung: repo pindah/diambil alih, rilis mendadak | kode jahat ikut berjalan di server | kode jahat berjalan di laptop/CI saat `npm install` atau build: mencuri token, mengubah hasil build |
| **Perawatan** (abandonment) | registry (rilis terakhir), GitHub (`archived`, `pushed_at`), libyears | celah baru tidak akan diperbaiki | alat usang menghambat upgrade |
| **Identitas repo tidak jelas** | ADR-04: registry vs deps.dev vs GitHub (`CONFLICT`) | sulit memverifikasi asal kode | idem |

Contoh insiden supply chain npm sebagai latar: `event-stream` (2018, dependency `flatmap-stream` disusupi) dan
`ua-parser-js` (2021, versi yang dibajak berisi malware). Keduanya menunjukkan paket dev pun dapat menjadi jalur serangan.

Analogi: runtime = kunci pintu depan (siapa pun dari jalan bisa mencoba); dev = gudang perkakas
(tidak terjangkau dari jalan, tetapi perkakas palsu bisa merusak dari dalam).

## 6. Identitas vulnerability

- **CVE** adalah nomor identitas resmi sebuah vulnerability. Sistemnya sama untuk paket runtime maupun dev.
- Satu vulnerability dapat muncul dengan beberapa ID (CVE, GHSA dari GitHub, PYSEC dari PyPA) karena OSV menggabungkan beberapa database.
- **ADR-03**: `mdm.vuln_identity.vuln_key` = CVE terkecil dari id + alias, jika tidak ada maka CVE yang dipinjam lewat alias, jika tidak ada maka id OSV.
  Pada sampel EV-G1-01: 265 id OSV = 178 vulnerability unik (tanpa penggabungan KPI membengkak 49%).
- **CVSS** menilai keparahan secara umum dan **tidak mengenal konteks** (runtime/dev, apakah fungsi rentan dipakai). Konteks ditambahkan proyek lewat `is_dev` dan `is_direct`.

## 7. Prioritas [KEPUTUSAN]

Usulan matriks prioritas (P1 = tangani duluan):

| | Runtime | Dev |
| --- | --- | --- |
| Vulnerability CRITICAL / HIGH | **P1** — perbaiki segera | P2 |
| Vulnerability MEDIUM / LOW | P3 | P4 — pantau |
| Severity tidak diketahui | P3 (dikarantina WARNING oleh DQ) | P4 |
| Repo `archived` atau tanpa rilis > 1 tahun | P3 — risiko jangka panjang | P4 — risiko supply chain |
| Repo `CONFLICT` (ADR-04) | P3 — verifikasi asal | P4 |

Usulan tambahan untuk dibahas: P1 dinaikkan bila ada **fix tersedia** (`fix_available`) karena upgrade murah,
dan dependency langsung didahulukan dari tidak langsung (tim hanya bisa meng-upgrade dependency langsung secara langsung).

## 8. Pilihan cakupan [KEPUTUSAN]

| Pilihan | Paket dianalisis | Kelebihan | Kekurangan |
| --- | --- | --- | --- |
| **A. Semua paket + flag `is_dev`/`is_direct`** (usulan) | 773 | data lengkap; dashboard dapat memisahkan risiko production vs build; volume data memadai | ingestion lebih lama (npm ± 12 menit dengan jeda 1 s, estimasi) |
| B. Runtime saja | 109 | fokus, cepat | kehilangan risiko supply chain alat build; volume kecil |

## 9. Dampak ke model data

Perubahan yang diperlukan bila pilihan A disetujui:

| Objek | Sekarang | Perlu |
| --- | --- | --- |
| `stg.manifest_dependency` | PK `(project_id, package_key)`; tanpa flag | tambah `is_dev`, `is_direct`, `install_path`; PK `(project_id, package_key, version_used)` karena satu paket dapat terpasang dalam beberapa versi |
| `mart.fact_dependency_snapshot` | sudah ada `is_direct`; PK `(date_sk, project_sk, package_sk)` | tambah `is_dev`; PK memakai `package_version_sk` |
| `mart.fact_vulnerability_exposure` | tanpa konteks runtime/dev | tambah `is_dev`, `is_direct` (atau turunkan lewat join ke snapshot) dan `priority` |
| `ops.v_osv_querybatch_body` | satu body | dipecah per 1.000 query untuk aplikasi > 1.000 paket |
| `ops.app_inventory` (baru) | — | daftar aplikasi: repo, branch, path lockfile, ekosistem, `include_dev` |
| `wf_01_repo_to_raw_manifest` (baru) | — | ambil lockfile lewat GitHub API → raw `MANIFEST` |

## 10. KPI usulan

| KPI | Definisi | Tabel |
| --- | --- | --- |
| Vulnerability unik di production | jumlah `vuln_key` unik pada paket `is_dev = false` | `fact_vulnerability_exposure` |
| Porsi risiko di production | vulnerability runtime / semua vulnerability | idem |
| Antrian P1 | jumlah pasangan paket–vulnerability berprioritas P1 | idem |
| Libyears runtime | total libyears paket runtime [Cox et al. 2015] | `fact_dependency_snapshot` |
| Paket tidak terawat | paket dengan repo `archived` atau tanpa rilis > 1 tahun, per runtime/dev | `fact_repo_health_snapshot` |
| Patch lag | hari sejak fix tersedia sampai snapshot | `fact_vulnerability_exposure.patch_lag_days` |

## 11. Pertanyaan terbuka

1. Aplikasi final: RealWorld saja, ditambah NodeGoat, atau aplikasi milik kelompok?
2. Pilihan cakupan A atau B (bagian 8)?
3. Matriks prioritas (bagian 7) disetujui atau diubah?
4. `minimist` berstatus `CONFLICT` (deps.dev menunjuk repo 404, registry terkonfirmasi): tetap CONFLICT atau dianggap RESOLVED?
5. Apakah dosen mensyaratkan volume data minimum?

## 12. Referensi

- OSV schema dan API: https://ossf.github.io/osv-schema/ · https://google.github.io/osv.dev/api/
- CVE Program: https://www.cve.org/
- CVSS v3.1 specification (FIRST): https://www.first.org/cvss/
- npm `package-lock.json`: https://docs.npmjs.com/cli/configuring-npm/package-lock-json
- Cox, J., Bouwers, E., van Eekelen, M., & Visser, J. (2015). *Measuring Dependency Freshness in Software Systems.* ICSE 2015 (libyears).
- Dokumen terkait: `ARCHITECTURE_DEPRISK.md` (ADR-03, ADR-04), `SOURCE_ACCESS_DEPRISK.md`, `SESSION_SUMMARY_2026-11-18.md`.

## 13. Pengungkapan AI

Draf ini disusun dengan bantuan Claude (AI) dari analisis lockfile aplikasi uji dan skema proyek. Angka komposisi lockfile
dihitung dari file pada 19 Nov 2026; perkiraan durasi ingestion adalah estimasi. Kelompok bertanggung jawab memverifikasi,
memutuskan bagian [KEPUTUSAN], dan memiliki isi dokumen sebelum dikumpulkan.
