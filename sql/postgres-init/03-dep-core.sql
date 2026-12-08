-- =====================================================================
-- Dependency Risk Mart - 03: raw, ops, mdm, dq  (G2)
-- Runs automatically ONLY when the PostgreSQL volume is empty; otherwise run it
-- manually (CloudBeaver / psql). Idempotent: safe to run again.
-- Vocabulary follows the lecturer's evidence workbook.
-- Prepared with AI assistance (Claude); reviewed and owned by the group.
-- =====================================================================

-- ---------------------------------------------------------------- RAW
-- Every API response / manifest exactly as received (append-only).
-- request_body keeps POST queries (OSV querybatch), so results can be traced
-- back to the exact package versions that were asked for.
CREATE TABLE IF NOT EXISTS raw.api_response (
  response_id    bigserial PRIMARY KEY,
  run_id         text        NOT NULL,
  source_system  text        NOT NULL CHECK (source_system IN ('MANIFEST','PYPI','NPM','PACKAGIST','OSV','DEPSDEV','GITHUB','KEV','EPSS')),
  endpoint       text        NOT NULL,     -- package | vuln | querybatch | version | project | repo | manifest
  request_key    text        NOT NULL,     -- e.g. 'requests', 'GHSA-j8r2-6x86-q33q', 'pypi/requests/2.25.1', 'psf/requests'
  request_url    text,
  request_body   jsonb,
  http_status    integer,
  fetched_at     timestamptz NOT NULL DEFAULT now(),
  payload        jsonb       NOT NULL,
  payload_sha256 text        NOT NULL,
  UNIQUE (source_system, endpoint, request_key, payload_sha256)
);
-- Databases created before KEV/EPSS (26 Nov 2026): widen the source check in place
DO $$
DECLARE c text;
BEGIN
  SELECT conname INTO c FROM pg_constraint
  WHERE conrelid = 'raw.api_response'::regclass AND contype = 'c' AND pg_get_constraintdef(oid) LIKE '%source_system%';
  IF c IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = c AND pg_get_constraintdef(oid) LIKE '%EPSS%') THEN
    EXECUTE format('ALTER TABLE raw.api_response DROP CONSTRAINT %I', c);
    ALTER TABLE raw.api_response ADD CONSTRAINT api_response_source_system_check
      CHECK (source_system IN ('MANIFEST','PYPI','NPM','PACKAGIST','OSV','DEPSDEV','GITHUB','KEV','EPSS'));
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS ix_dep_raw_lookup ON raw.api_response (source_system, endpoint, request_key, fetched_at DESC);

-- Registry names and GitHub repositories are case-insensitive (PyPI also treats - _ . alike, PEP 503):
-- 'Django' (sample files) and 'django' (Hop ingestion) are one key, or staging would see the package twice.
CREATE OR REPLACE FUNCTION raw.canonical_key(p_source text, p_key text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_source = 'PYPI' THEN lower(regexp_replace(p_key, '[-_.]+', '-', 'g'))
              WHEN p_source IN ('NPM','PACKAGIST','GITHUB') THEN lower(p_key) ELSE p_key END $$;

CREATE OR REPLACE VIEW raw.v_api_response_latest AS
SELECT DISTINCT ON (source_system, endpoint, raw.canonical_key(source_system, request_key)) *
FROM raw.api_response
WHERE http_status IS NULL OR http_status = 200
ORDER BY source_system, endpoint, raw.canonical_key(source_system, request_key), fetched_at DESC, response_id DESC;

-- ---------------------------------------------------------------- OPS
-- Source inventory = workbook sheet "Sources" (9 sources: SRC-01, SRC-02A/B/C, SRC-03..SRC-07)
CREATE TABLE IF NOT EXISTS ops.source_inventory (
  source_id      text PRIMARY KEY,
  source_name    text NOT NULL,
  systems        text[] NOT NULL,          -- raw.source_system values covered
  system_type    text NOT NULL,
  provider       text NOT NULL,
  access_method  text NOT NULL,
  authentication text NOT NULL,
  rate_limit     text NOT NULL,
  terms_status   text NOT NULL,
  update_pattern text NOT NULL
);
DELETE FROM ops.source_inventory WHERE source_id = 'SRC-02';
INSERT INTO ops.source_inventory VALUES
 ('SRC-01','Application dependency manifests', ARRAY['MANIFEST'],'Files (requirements.txt, package.json, composer.json)','Application owners (group repositories)','File read; hash-based change detection','None (own repositories)','n/a','Own data','When an application changes its dependencies'),
 ('SRC-02A','PyPI JSON API', ARRAY['PYPI'],'REST API, JSON','Python Software Foundation','Read-only GET /pypi/{name}/json per package; User-Agent with contact','None','PyPI 0.2 s polite throttle','PyPI Terms of Use + Acceptable Use Policy (API collection allowed, no spam use of personal data). Checked 2026-11-12','Continuous: new releases at any time'),
 ('SRC-02B','npm Registry API', ARRAY['NPM'],'REST API, JSON','npm, Inc. (GitHub)','Read-only GET /{name} per package; User-Agent with contact','None','npm 1 s (npm crawler policy: 1 req/s or less)','npm Open-Source Terms + crawler policy (1 req/s or less). Checked 2026-11-12','Continuous: new releases at any time'),
 ('SRC-02C','Packagist p2 API', ARRAY['PACKAGIST'],'REST API, JSON','Packagist','Read-only GET /p2/{vendor}/{package}.json; User-Agent with mailto required','None','Packagist 0.2 s; max 10 concurrent; avoid XX:00','Packagist apidoc (User-Agent with mailto, avoid XX:00). Checked 2026-11-12','Continuous: new releases at any time'),
 ('SRC-03','OSV.dev vulnerability database', ARRAY['OSV'],'REST API, JSON','OSV.dev (Google open source)','POST /v1/querybatch with exact versions; GET /v1/vulns/{id}','None','Polite throttle 0.2 s','GHSA and PyPA advisory data CC-BY 4.0 (attribution in report and dashboard); NVD-derived records: see OSV data sources page. Checked 2026-11-12','Continuous; "modified" changes daily'),
 ('SRC-04','deps.dev API (Open Source Insights)', ARRAY['DEPSDEV'],'REST API, JSON','Google','Read-only GET (versions, projects)','None','Polite throttle 0.2 s','Google APIs Terms of Service; generated data CC-BY 4.0; caching expressly permitted. Checked 2026-11-12','Continuous; Scorecard refreshed periodically'),
 ('SRC-05','GitHub REST API', ARRAY['GITHUB'],'REST API, JSON','GitHub','Read-only GET /repos/{owner}/{repo}','Fine-grained token (public repositories, read-only) from .env','60 req/h without token, 5,000 req/h with token; secondary: 900 points/min, honour retry-after','GitHub Terms of Service (API terms); public repository data only; rate limits per docs.github.com. Checked 2026-11-12','Continuous; pushed_at changes on every push'),
 ('SRC-06','CISA Known Exploited Vulnerabilities (KEV) catalog', ARRAY['KEV'],'JSON feed (one file, full catalog)','Cybersecurity and Infrastructure Security Agency (CISA)','GET known_exploited_vulnerabilities.json once per run','None','One request per run','CC0 1.0 (public domain dedication, cisa.gov/sites/default/files/licenses/kev/license.txt); CISA logo and DHS seal not used. Checked 2026-11-26','Whenever CISA adds an entry, typically on US weekdays; catalogVersion identifies the release'),
 ('SRC-07','FIRST Exploit Prediction Scoring System (EPSS) API', ARRAY['EPSS'],'REST API, JSON','Forum of Incident Response and Security Teams (FIRST)','GET /data/v1/epss?cve=<comma-separated list> for the CVEs of the exposures; <= 80 CVEs per call (cve parameter max 2000 characters)','None (no registration)','No published rate limit; 1 s between calls. The API is meant for lookup, not bulk: only CVEs that affect the manifests are requested','Free of charge; attribution requested when EPSS data is used in publications or products (first.org/epss/faq). Checked 2026-11-26','Daily, shortly after 13:30 UTC; model version changes separately')
ON CONFLICT (source_id) DO UPDATE SET source_name = EXCLUDED.source_name, systems = EXCLUDED.systems,
  provider = EXCLUDED.provider, rate_limit = EXCLUDED.rate_limit, terms_status = EXCLUDED.terms_status,
  access_method = EXCLUDED.access_method;
UPDATE ops.source_inventory SET
  source_name = 'Application lockfiles (3 public RealWorld apps + private apps with written owner permission)',
  system_type = 'Lockfiles: package-lock.json, Pipfile.lock + Pipfile, composer.lock + composer.json, bun.lock',
  provider = 'gothinkster RealWorld repositories (MIT); private application owners',
  access_method = 'Public: GET raw.githubusercontent.com at a pinned commit (ops.app_inventory). Private: Hop reads files placed in workspace/data/manifests/private (Git-ignored)',
  authentication = 'None (public repositories); private lockfiles are copied by the permitted user, no token in the pipeline',
  terms_status = 'Public repositories under MIT. Private application: written owner permission, including sending package names/versions to OSV, npm, deps.dev, GitHub and EPSS; pseudonym in all outputs. Checked 2026-11-26'
WHERE source_id = 'SRC-01';

-- Applications whose dependencies are analysed (SRC-01). GITHUB rows are fetched by Hop from
-- raw.githubusercontent.com at a pinned commit; FILE applications are lockfiles placed in
-- workspace/data/manifests/private/<app>/ (Git-ignored) and need no row here (active by default).
-- SAMPLE rows are the G1 feasibility manifests: inactive, load_sample_to_raw.py switches them on.
CREATE TABLE IF NOT EXISTS ops.app_inventory (
  app_id        text PRIMARY KEY CHECK (app_id ~ '^[a-z0-9][a-z0-9-]*$'),   -- also the pseudonym shown in reports
  source_kind   text NOT NULL CHECK (source_kind IN ('GITHUB','FILE','SAMPLE')),
  repo          text,              -- owner/repo (GITHUB only; never a private repository)
  ref           text,              -- commit SHA, so a rerun reads the same file
  lockfile_path text,              -- package-lock.json | Pipfile.lock | composer.lock | bun.lock
  manifest_path text,              -- Pipfile | composer.json: tells which dependencies are direct
  ecosystem     text NOT NULL CHECK (ecosystem IN ('npm','PyPI','Packagist')),
  include_dev   boolean NOT NULL DEFAULT true,
  active        boolean NOT NULL DEFAULT true,
  note          text);
INSERT INTO ops.app_inventory VALUES
 ('realworld-node','GITHUB','gothinkster/node-express-realworld-example-app','30b68e1e881462b2f4164ea09ab4c4f5699c7b0b','package-lock.json',NULL,'npm',true,true,'RealWorld Express + Prisma; lockfileVersion 3; licence MIT in package.json'),
 ('realworld-flask','GITHUB','gothinkster/flask-realworld-example-app','4b95fb2227dfeb5dd1a45d89b2bf48630b93fd28','Pipfile.lock','Pipfile','PyPI',true,true,'RealWorld Flask; archived repository; MIT'),
 ('realworld-laravel','GITHUB','gothinkster/laravel-realworld-example-app','e45c37c8a5f57131c9d239f1fc104c227e66b6ee','composer.lock','composer.json','Packagist',true,true,'RealWorld Laravel; archived repository; MIT'),
 ('js-shop-web','SAMPLE',NULL,NULL,'package.json',NULL,'npm',true,false,'G1 feasibility sample (EV-G1-01)'),
 ('py-campus-app','SAMPLE',NULL,NULL,'requirements.txt',NULL,'PyPI',true,false,'G1 feasibility sample (EV-G1-01)'),
 ('php-admin','SAMPLE',NULL,NULL,'composer.json',NULL,'Packagist',true,false,'G1 feasibility sample (EV-G1-01)')
ON CONFLICT (app_id) DO NOTHING;

-- Metadata-driven ingestion: one row per endpoint the Hop pipeline calls
CREATE TABLE IF NOT EXISTS ops.endpoint_registry (
  source_system  text    NOT NULL,
  endpoint       text    NOT NULL,
  http_method    text    NOT NULL DEFAULT 'GET',
  url_template   text    NOT NULL,
  key_param      text    NOT NULL,
  min_interval_s numeric NOT NULL,
  stg_tables     text    NOT NULL,
  watermark      text,
  active         boolean NOT NULL DEFAULT true,
  PRIMARY KEY (source_system, endpoint)
);
INSERT INTO ops.endpoint_registry VALUES
 ('MANIFEST','manifest','FILE','file://${PROJECT_HOME}/../data/manifests/{project}/{file}','project/file',0,'stg.manifest_dependency','sha256 of the file',true),
 ('PYPI','package','GET','${PYPI_BASE_URL}/pypi/{name}/json','name',0.2,'stg.pypi_package, stg.pypi_release_file, stg.pypi_classifier','max upload_time',true),
 ('NPM','package','GET','${NPM_BASE_URL}/{name_urlencoded}','name',1.0,'stg.npm_package, stg.npm_version_time, stg.npm_dist_tag','time.modified',true),
 ('PACKAGIST','package','GET','${PACKAGIST_BASE_URL}/p2/{vendor}/{package}.json','vendor/package',0.2,'stg.packagist_version','max version time',true),
 ('OSV','querybatch','POST','${OSV_BASE_URL}/v1/querybatch','manifest snapshot',0.2,'stg.osv_exposure','per run (exact versions)',true),
 ('OSV','vuln','GET','${OSV_BASE_URL}/v1/vulns/{id}','vuln id',0.2,'stg.osv_vulnerability, stg.osv_alias, stg.osv_range_event','modified',true),
 ('DEPSDEV','version','GET','${DEPSDEV_BASE_URL}/v3/systems/{system}/packages/{name}/versions/{version}','system/name/version',0.2,'stg.depsdev_version, stg.depsdev_version_advisory, stg.depsdev_related_project','snapshot',true),
 ('DEPSDEV','project','GET','${DEPSDEV_BASE_URL}/v3/projects/{project_id_urlencoded}','project id',0.2,'stg.depsdev_project','scorecard.date',true),
 ('GITHUB','repo','GET','${GITHUB_API_URL}/repos/{owner}/{repo}','owner/repo',1.0,'stg.github_repo','daily snapshot',true),
 ('MANIFEST','lockfile','GET','${GITHUB_RAW_URL}/{owner}/{repo}/{ref}/{path}','app/file',1.0,'stg.manifest_dependency','commit pinned in ops.app_inventory',true),
 ('MANIFEST','file','FILE','file://${PROJECT_HOME}/../data/manifests/private/{app}/{file}','app/file',0,'stg.manifest_dependency','sha256 of the file',true),
 ('KEV','catalog','GET','${KEV_BASE_URL}/sites/default/files/feeds/known_exploited_vulnerabilities.json','catalog',1.0,'stg.kev_vulnerability','catalogVersion',true),
 ('EPSS','scores','GET','${EPSS_BASE_URL}/data/v1/epss?cve={cves}&limit=100','first..last CVE of a batch',1.0,'stg.epss_score','score date (daily)',true)
ON CONFLICT (source_system, endpoint) DO UPDATE SET min_interval_s = EXCLUDED.min_interval_s;

CREATE TABLE IF NOT EXISTS ops.load_log (
  source_system    text        NOT NULL,
  endpoint         text        NOT NULL,
  request_key      text        NOT NULL,
  status           text        NOT NULL CHECK (status IN ('SUCCESS','FAILED','EMPTY','NOT_FOUND')),
  last_response_id bigint,
  attempts         integer     NOT NULL DEFAULT 1,
  watermark_value  text,                    -- e.g. max OSV modified seen
  last_run_id      text,
  last_success_at  timestamptz,
  message          text,
  PRIMARY KEY (source_system, endpoint, request_key)
);

ALTER TABLE ops.pipeline_runs ADD COLUMN IF NOT EXISTS run_ref        text;
ALTER TABLE ops.pipeline_runs ADD COLUMN IF NOT EXISTS source_system  text;
ALTER TABLE ops.pipeline_runs ADD COLUMN IF NOT EXISTS rows_rejected  bigint;
ALTER TABLE ops.pipeline_runs ADD COLUMN IF NOT EXISTS watermark_from text;
ALTER TABLE ops.pipeline_runs ADD COLUMN IF NOT EXISTS watermark_to   text;

CREATE TABLE IF NOT EXISTS ops.reconciliation (
  recon_id    bigserial PRIMARY KEY,
  run_id      text        NOT NULL,
  check_id    text        NOT NULL,      -- REC-xx
  scope_key   text        NOT NULL,
  expected    numeric,
  actual      numeric,
  difference  numeric GENERATED ALWAYS AS (actual - expected) STORED,
  tolerance   numeric     NOT NULL DEFAULT 0,
  status      text        NOT NULL CHECK (status IN ('PASS','FAIL','EXCEPTION')),
  note        text,
  checked_at  timestamptz NOT NULL DEFAULT now()
);

-- One row per step of a run: which job moved which rows from where to where, on which data version.
-- data_version = highest raw.response_id visible when the step was logged ('raw<=471').
CREATE TABLE IF NOT EXISTS ops.step_log (
  step_log_id   bigserial PRIMARY KEY,
  run_id        text        NOT NULL,
  workflow      text        NOT NULL,
  step          text        NOT NULL,
  source_table  text,
  target_table  text,
  rows_in       bigint,
  rows_out      bigint,
  rows_rejected bigint,
  started_at    timestamptz NOT NULL,
  ended_at      timestamptz NOT NULL,
  data_version  text
);
CREATE INDEX IF NOT EXISTS ix_step_log_run ON ops.step_log (run_id, workflow);

CREATE OR REPLACE FUNCTION ops.data_version() RETURNS text LANGUAGE sql STABLE AS
$$ SELECT 'raw<=' || COALESCE(max(response_id), 0) FROM raw.api_response $$;

CREATE OR REPLACE FUNCTION ops.log_step(p_run text, p_wf text, p_step text, p_src text, p_tgt text,
  p_in bigint, p_out bigint, p_rej bigint, p_started timestamptz) RETURNS void LANGUAGE sql AS $$
  INSERT INTO ops.step_log (run_id, workflow, step, source_table, target_table, rows_in, rows_out, rows_rejected, started_at, ended_at, data_version)
  VALUES (p_run, p_wf, p_step, p_src, p_tgt, p_in, p_out, p_rej, p_started, clock_timestamp(), ops.data_version()) $$;

-- Run log of a workflow: one ops.pipeline_runs row per attempt; totals come from ops.step_log
CREATE OR REPLACE FUNCTION ops.run_start(p_run text, p_wf text) RETURNS bigint LANGUAGE sql AS $$
  INSERT INTO ops.pipeline_runs (pipeline_name, run_ref, started_at, status) VALUES (p_wf, p_run, clock_timestamp(), 'RUNNING') RETURNING run_id $$;

CREATE OR REPLACE FUNCTION ops.run_end(p_run text, p_wf text, p_status text) RETURNS void LANGUAGE sql AS $$
  UPDATE ops.pipeline_runs r SET completed_at = clock_timestamp(), status = p_status,
         rows_processed = s.rows_in, rows_rejected = s.rows_rejected, message = s.steps || ' step(s) logged, ' || ops.data_version()
  FROM (SELECT count(*) AS steps, sum(l.rows_in) AS rows_in, sum(l.rows_rejected) AS rows_rejected
        FROM ops.step_log l
        WHERE l.run_id = p_run AND l.workflow = p_wf
          AND l.started_at >= (SELECT max(x.started_at) FROM ops.pipeline_runs x WHERE x.run_ref = p_run AND x.pipeline_name = p_wf)) s
  WHERE r.run_id = (SELECT max(x.run_id) FROM ops.pipeline_runs x WHERE x.run_ref = p_run AND x.pipeline_name = p_wf) $$;

-- Freshness measured at the end of every run (SLO: 24 h since the last successful request of a source)
CREATE TABLE IF NOT EXISTS ops.freshness_log (
  run_id text NOT NULL, source_system text NOT NULL, last_success_at timestamptz,
  age_hours numeric, slo_hours numeric NOT NULL DEFAULT 24,
  slo_status text NOT NULL CHECK (slo_status IN ('MET','BREACHED','NO_DATA')),
  measured_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id, source_system));

CREATE OR REPLACE VIEW ops.v_freshness AS
SELECT source_system, max(last_success_at) AS last_success_at,
       round((extract(epoch FROM now() - max(last_success_at)) / 3600)::numeric, 1) AS age_hours
FROM ops.load_log GROUP BY source_system;

-- ---------------------------------------------------------------- MDM
-- One identity per package across manifest, registry, deps.dev and GitHub
CREATE TABLE IF NOT EXISTS mdm.package_identity (
  package_key        text PRIMARY KEY,        -- 'PYPI:flask-login', 'NPM:axios', 'PACKAGIST:guzzlehttp/guzzle'
  ecosystem          text NOT NULL,
  manifest_names     text[],                  -- spellings seen in manifests, e.g. {Flask_Login}
  purl               text,                    -- 'pkg:pypi/flask-login'
  repo_key_registry  text,
  repo_key_depsdev   text,
  repo_key_github    text,                    -- full_name GitHub actually returns (follows renames)
  repo_key_canonical text,
  repo_match         text NOT NULL,           -- ALL_EQUAL, RESOLVED_BY_GITHUB, CONFLICT, SINGLE_SOURCE, NONE
  review_status      text NOT NULL DEFAULT 'AUTO',
  updated_at         timestamptz NOT NULL DEFAULT now()
);

-- One identity per vulnerability: CVE when available, else the OSV id
CREATE TABLE IF NOT EXISTS mdm.vuln_identity (
  vuln_id        text PRIMARY KEY,            -- OSV id (GHSA-, PYSEC-, ...)
  vuln_key       text NOT NULL,               -- 'CVE-2023-32681' or the OSV id
  key_method     text NOT NULL,               -- CVE_ALIAS, SHARED_ALIAS, OWN_ID
  severity_own   text,
  severity_final text,                        -- after filling from aliases
  severity_from  text,                        -- OWN, ALIAS:<id>, NONE
  updated_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ix_vuln_identity_key ON mdm.vuln_identity (vuln_key);

-- ---------------------------------------------------------------- DQ
CREATE TABLE IF NOT EXISTS dq.rule_catalog (
  rule_id         text PRIMARY KEY,
  dataset         text NOT NULL,
  field           text,
  dq_dimension    text NOT NULL,
  rule_condition  text NOT NULL,
  severity        text NOT NULL CHECK (severity IN ('INFO','WARNING','CRITICAL')),
  failure_action  text NOT NULL CHECK (failure_action IN ('WARN','QUARANTINE','REJECT','EXCEPTION','PASS')),
  rule_owner      text NOT NULL,
  pass_target     numeric NOT NULL CHECK (pass_target BETWEEN 0 AND 1),
  business_reason text NOT NULL,
  status          text NOT NULL DEFAULT 'DRAFT' CHECK (status IN ('DRAFT','ACTIVE','RETIRED'))
);
INSERT INTO dq.rule_catalog VALUES
 ('DQ-VER-01','stg.manifest_dependency','version_used','Validity','Pinned version exists in its registry release list','CRITICAL','QUARANTINE','Lead B (staging)',1,'A version that does not exist cannot be matched to vulnerabilities or ages','ACTIVE'),
 ('DQ-PKG-01','mdm.package_identity','package_key','Uniqueness','One package_key per normalised package name and ecosystem','CRITICAL','QUARANTINE','Lead B (staging)',1,'Flask_Login and flask-login must be the same package','ACTIVE'),
 ('DQ-VUL-01','mdm.vuln_identity','vuln_key','Uniqueness','KPIs count vuln_key, never raw OSV ids (alias merge)','CRITICAL','EXCEPTION','Lead C (quality)',1,'265 OSV ids in the sample are 178 unique vulnerabilities','ACTIVE'),
 ('DQ-VUL-02','mdm.vuln_identity','severity_final','Completeness','Severity known after filling from aliases','WARNING','WARN','Lead C (quality)',0.98,'All PYSEC records lack severity; GHSA aliases provide it','ACTIVE'),
 ('DQ-VUL-03','stg.osv_vulnerability','withdrawn_utc','Validity','Withdrawn advisories are excluded from exposure KPIs','WARNING','EXCEPTION','Lead C (quality)',1,'A withdrawn advisory is not a real vulnerability','ACTIVE'),
 ('DQ-REPO-01','mdm.package_identity','repo_key_canonical','Referential integrity','Canonical repository resolves on GitHub (HTTP 200)','WARNING','WARN','Lead A (ingestion)',0.95,'Moved or deleted repositories (e.g. substack/minimist 404) break health KPIs','ACTIVE'),
 ('DQ-REL-01','stg.pypi_release_file','upload_time_utc','Completeness','Release used for libyears has a timestamp','WARNING','WARN','Lead B (staging)',0.98,'Releases without files have no date (23 in the sample)','ACTIVE'),
 ('DQ-LIC-01','stg.pypi_package / stg.npm_package / stg.packagist_version','license','Completeness','Licence present, with PyPI classifier fallback','INFO','WARN','Lead C (quality)',0.95,'Licence risk (Q3 context) needs a value; jinja2 has it only in classifiers','ACTIVE'),
 ('REC-ADV-01','stg.depsdev_version_advisory vs stg.osv_exposure','advisory ids','Consistency','Advisory ids per package version: deps.dev = OSV','WARNING','EXCEPTION','Lead A (ingestion)',0.9,'Two sources must agree on which advisories affect a version; Packagist is not covered by deps.dev','ACTIVE'),
 ('REC-REL-01','stg.depsdev_version vs registry release tables','published date','Consistency','Pinned version publish date: deps.dev = registry (same day)','INFO','WARN','Lead A (ingestion)',0.95,'Checks that both sources describe the same release','DRAFT'),
 ('DQ-MAN-01','stg.manifest_entries()','version','Validity','Lockfile entry resolves to a registry version (git, file, workspace and link entries are not checked against OSV)','WARNING','WARN','Lead A (ingestion)',0.98,'A dependency that is not on a registry cannot be matched to vulnerabilities; it is reported instead of silently dropped','ACTIVE'),
 ('DQ-MAN-02','raw.api_response (MANIFEST)','lockfile','Completeness','Every active application with a lockfile in raw has at least one staged dependency','CRITICAL','REJECT','Lead A (ingestion)',1,'A lockfile that cannot be parsed would make an application look free of risk','ACTIVE'),
 ('DQ-KEV-01','stg.kev_vulnerability','cve_id','Validity','KEV entry has a well-formed CVE id (CVE-YYYY-NNNN+)','WARNING','QUARANTINE','Lead A (ingestion)',1,'A malformed id can never match a vulnerability, so a KEV listing would be silently lost','ACTIVE'),
 ('DQ-EPSS-01','stg.epss_score','epss, percentile','Validity','EPSS score and percentile are numbers between 0 and 1','WARNING','QUARANTINE','Lead A (ingestion)',1,'Priority P1 uses EPSS >= 0.1; an invalid score must not raise or lower a priority','ACTIVE'),
 ('REC-EPSS-01','stg.osv_alias vs stg.epss_score','cve','Coverage','CVEs of exposed vulnerabilities that EPSS returned a score for','INFO','EXCEPTION','Lead A (ingestion)',0.9,'EPSS does not score reserved or rejected CVEs; unscored CVEs fall back to severity alone','ACTIVE'),
 ('REC-ROW-01','stg.manifest_dependency vs mart.fact_dependency_snapshot','row count','Consistency','Staged dependencies = fact rows + quarantined rows, per application','CRITICAL','EXCEPTION','Lead D (model)',1,'No dependency may disappear between staging and the mart without a quarantine record','ACTIVE'),
 ('REC-SUM-01','stg.v_exposure_unique vs mart.fact_dependency_snapshot','unique_vulns','Consistency','Sum of unique_vulns = exposure rows in staging = exposure fact rows, per application and date','CRITICAL','EXCEPTION','Lead D (model)',1,'The additive measure behind the vulnerability KPIs must survive the load','ACTIVE')
ON CONFLICT (rule_id) DO NOTHING;

CREATE TABLE IF NOT EXISTS dq.quarantine (
  quarantine_id     bigserial PRIMARY KEY,
  run_id            text        NOT NULL,
  source_system     text        NOT NULL,
  dataset           text        NOT NULL,
  business_key      text        NOT NULL,
  rule_id           text        NOT NULL REFERENCES dq.rule_catalog(rule_id),
  severity          text        NOT NULL,
  failure_reason    text        NOT NULL,
  detected_at       timestamptz NOT NULL DEFAULT now(),
  payload           jsonb,
  resolution_status text        NOT NULL DEFAULT 'OPEN' CHECK (resolution_status IN ('OPEN','TRIAGED','FIXED','ACCEPTED','REPROCESSED')),
  resolved_at       timestamptz,
  resolution_note   text,
  UNIQUE (rule_id, business_key, resolution_status)
);

CREATE TABLE IF NOT EXISTS dq.scorecard (
  run_id       text        NOT NULL,
  dataset      text        NOT NULL,
  rule_id      text        NOT NULL,
  checked_rows bigint      NOT NULL,
  passed_rows  bigint      NOT NULL,
  pass_pct     numeric GENERATED ALWAYS AS (round(100.0 * passed_rows / NULLIF(checked_rows,0), 2)) STORED,
  computed_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id, dataset, rule_id)
);
