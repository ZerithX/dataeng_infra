# Dependency Risk Mart — Architecture and Decision Records (G2, EV-G2-01)

Version 0.1 · 12 November 2026 · prepared with AI assistance (Claude), reviewed by the group.

![Architecture](architecture_deprisk.png)

## 1. Layers and responsibilities

| Layer | Objects | Responsibility | Never does |
| --- | --- | --- | --- |
| Source | SRC-01..05 | Provide data through read-only calls or files | Receive writes from us |
| Raw | `raw.api_response` | Keep every response as received (JSONB), with request key, request body and SHA-256; append-only | Change or delete data |
| Staging | 19 `stg.*` tables | Flatten JSON, cast types, convert to UTC, normalise names (PEP 503, `v` prefix), upsert on natural keys | Merge identities across sources |
| Master data | `mdm.package_identity`, `mdm.vuln_identity` | One identity per package (name ↔ purl ↔ repository) and per vulnerability (CVE ↔ GHSA ↔ PYSEC) | Hide conflicts: they are labelled (`CONFLICT`, `RESOLVED_BY_GITHUB`) |
| Quality | `dq.rule_catalog`, `dq.quarantine`, `dq.scorecard` | Evaluate 8 rules per run; quarantine failing records; block the mart on CRITICAL failures | Delete failing records |
| Reconciliation | `ops.reconciliation` | Compare sources (REC-ADV-01, REC-REL-01) and the alias merge (REC-VUL-01) | Silently accept mismatches |
| Mart | `mart.*` (4 facts, 8 dimensions) | Star schema with declared grain and SCD Type 2 for packages | Expose raw or staging columns |
| Serving | `semantic.*` views | KPI answers for the consumer through role `analyst_ro` | Grant access to other schemas |
| Operations | `ops.endpoint_registry`, `ops.load_log`, `ops.pipeline_runs` | Drive ingestion from metadata; watermark; run log | Store secrets |

## 2. Data flow and schedule

Airflow DAG `dep_risk` runs daily at 03:17 WIB and triggers one Hop workflow per step:

1. `load_manifests` (SRC-01) — re-read only when the file hash changes.
2. `ingest_registry` (SRC-02) — PyPI, npm, Packagist per package in the manifests.
3. `ingest_osv` (SRC-03) — one `querybatch` with the exact pinned versions, then `GET /v1/vulns/{id}` for ids whose `modified` is newer than the watermark.
4. `ingest_depsdev` (SRC-04) and `ingest_github` (SRC-05) — after step 2, because repository URLs come from the registries.
5. `raw_to_staging` → `identity_crosswalk` → `quality_gate` → `build_mart` → `reconcile_and_freshness`.

Retries live in Airflow only (2 retries, 5 minutes apart). The load log is written only after a request succeeds, so a failed run resumes where it stopped.

## 3. Architecture decision records

### ADR-01 — Raw layer as JSONB in PostgreSQL
- **Decision:** store every response in `raw.api_response` (JSONB) with request key, request body and payload hash.
- **Alternatives:** JSON files on a volume; MinIO object storage.
- **Rationale:** volume is small (11 MB for 20 dependencies in EV-G1-01); reconciliation and lineage need SQL access to raw data; the hash makes reloads idempotent (a second load of the sample inserted 0 rows).
- **Consequences:** raw grows with every changed response; retention is "until project closure". Large documents (one PyPI document is 3.3 MB) are acceptable at this scale.

### ADR-02 — Let OSV match versions to vulnerabilities
- **Decision:** send exact pinned versions to `POST /v1/querybatch`; keep the queries in `request_body`.
- **Alternatives:** download all advisories and evaluate version ranges ourselves.
- **Rationale:** range semantics differ by ecosystem (SemVer, PEP 440, Composer); re-implementing them is error-prone and out of scope.
- **Consequences:** exposure depends on OSV's matcher; it is cross-checked against deps.dev advisory keys (REC-ADV-01: 15 PASS, 1 FAIL, 4 EXCEPTION in the sample).

### ADR-03 — Vulnerability key = CVE
- **Decision:** `mdm.vuln_identity.vuln_key` is the smallest CVE among the record's id and aliases, else a CVE borrowed through a shared alias, else the OSV id.
- **Alternatives:** count OSV ids as they come.
- **Rationale:** in the sample 265 OSV ids are 178 unique vulnerabilities; counting ids would inflate KPIs by 49%.
- **Consequences:** severity is taken from the highest-severity record with the same key (86 PYSEC records filled from GHSA aliases; 2 remain unknown and are quarantined as WARNING).

### ADR-04 — Canonical repository resolved through GitHub
- **Decision:** the canonical repository is the `full_name` GitHub returns for the registry or deps.dev URL (it follows renames); conflicts are labelled, not overwritten.
- **Alternatives:** trust the registry URL or the deps.dev URL alone.
- **Rationale:** sample: `bitinn/node-fetch` (deps.dev) redirects to `node-fetch/node-fetch` (registry) → `RESOLVED_BY_GITHUB`; `substack/minimist` (deps.dev) returns HTTP 404 → `CONFLICT`, quarantined by DQ-REPO-01.
- **Consequences:** the GitHub step requests both candidate URLs when they differ (`ops.v_ingest_request`, since 18 Nov 2026; the EV-G1-01 sample requested only one). Live result: `node-fetch` RESOLVED_BY_GITHUB, `minimist` CONFLICT.

### ADR-05 — Ingestion in Apache Hop, Python in Airflow as fallback
- **Decision:** ingestion workflows are built in Hop (REST client, JSON input, Delay row), driven by `ops.endpoint_registry`; transformations are SQL functions called from Hop.
- **Alternatives:** Python tasks in Airflow for all ingestion.
- **Rationale:** the course is built on Hop; metadata-driven ingestion keeps one generic workflow for all endpoints.
- **Consequences:** if the OSV batch POST or pagination proves impractical in Hop, a Python task may replace that single step, with instructor approval, documented as ADR-05a.

### ADR-06 — SCD2 in Hop, the other mart loads in SQL
- **Decision:** `dim_package` (licence, canonical repository) is loaded by Hop's *Dimension lookup/update* as SCD Type 2; other dimensions are Type 1 and facts are periodic snapshots, loaded by SQL functions and replaced per snapshot date.
- **Alternatives:** SCD2 in SQL (`MERGE`); full-history facts; everything in Hop transforms.
- **Rationale:** the standard transform handles version, validity and current flag visibly in the course tool; the facts need set operations over JSON-derived staging, where SQL is shorter and testable.
- **Consequences:** the mart keeps history only for days on which the pipeline ran; a past `SNAPSHOT_DATE` is rebuilt from current staging. Row `package_sk = 0` (UNKNOWN) is required by Hop.

#### PR #3 correction — snapshot dates and observation dates
- `ops.snapshot_context` pins a snapshot date and an observation date once per `RUN_ID`; retries and reconciliation reuse it. A conflicting explicit snapshot is rejected.
- SCD2 changes take effect on the run observation date, independently of a historical fact snapshot. A backfill looks up the historically valid dimension member and does not replay today's attributes into an old version.
- Missing release dates remain NULL in libyears and patch lag. Registry releases have one row per package/version before joining facts. Fixed-version ordering uses ecosystem-specific prerelease identifiers; OSV remains responsible for affected-version matching.

### ADR-07 — Exploitation context from KEV and EPSS, looked up per CVE
- **Decision:** CISA KEV is fetched as one catalog per run; FIRST EPSS is queried only for the CVEs of the OSV advisories, 80 per call. Both raise priority: KEV or EPSS >= 0.1 makes an exposure P1 (runtime) or P2 (dev).
- **Alternatives:** EPSS daily bulk CSV (~300k CVEs); priority from CVSS severity only.
- **Rationale:** the project needs a few hundred CVEs, which is a lookup, as FIRST asks; severity alone cannot tell which vulnerabilities are being exploited.
- **Consequences:** EPSS depends on OSV, so the DAG runs `osv >> epss`. Rejected or reserved CVEs have no score (REC-EPSS-01 lists them). The 0.1 threshold is a group decision to confirm.

### ADR-08 — Real lockfiles from an application inventory; private lockfiles as local files
- **Decision:** the analysed applications are listed in `ops.app_inventory`. Three public RealWorld apps (Node `package-lock.json`, Flask `Pipfile.lock`, Laravel `composer.lock`) are fetched from `raw.githubusercontent.com` at a pinned commit SHA. A private application's `bun.lock` is copied by the permitted owner into the Git-ignored folder `workspace/data/manifests/private/<pseudonym>/` and read by Hop from disk ("option B"). Lockfiles, not manifests, are parsed, so every installed version is analysed with `is_dev` and `is_direct` flags.
- **Alternatives:** (A) fetch the private repository through the GitHub API with a fine-grained token; keep the three G1 sample manifests; parse only `package.json` / `requirements.txt` ranges.
- **Rationale:** a pinned SHA makes reruns read the same bytes; three ecosystems keep PyPI and Packagist active, so all source systems carry real data. Option B needs no token with access to a private repository and never stores the real repository name. Lockfiles give exact versions, which OSV needs.
- **Consequences:** the private file is refreshed by hand, not on schedule. Raw stays JSONB: non-JSON lockfiles (`bun.lock`, `Pipfile`) are wrapped as `{"raw_text": ...}`. A lockfile that yields no dependency fails DQ-MAN-02 (CRITICAL); git, file and workspace entries are reported by DQ-MAN-01 instead of being sent to OSV. The G1 sample applications stay in raw with `active = false`; semantic views show active applications only.

## 4. Non-functional targets (proposed, to confirm at G6)

| Signal | Target |
| --- | --- |
| Advisory freshness | ≤ 24 hours between OSV `modified` and availability in `semantic` |
| DAG success rate | ≥ 95% of scheduled runs per week |
| Rebuild from empty database | One bootstrap + one manual trigger, reconciliation report produced |
| Access | `analyst_ro` denied on `raw`, `stg`, `mdm`, `dq`, `mart`, `ops` (tested: denied on `raw` and `mart`) |
