-- =====================================================================
-- Dependency Risk Mart - 04: canonical staging, crosswalks, DQ, reconciliation (G2 -> G3/G4)
-- 19 staging tables (17 core + 2 extra) from 5 sources. Loads are SQL functions
-- (ELT) that Hop calls with an "Execute SQL" action, e.g. SELECT stg.refresh_osv();
-- Each refresh upserts from raw.v_api_response_latest and returns the number of
-- rows inserted or changed: a rerun without new data returns 0.
-- Tested on the real feasibility sample (EV-G1-01, 11 Nov 2026).
-- Prepared with AI assistance (Claude); reviewed and owned by the group.
-- =====================================================================

-- ---------------------------------------------------------------- helpers
-- Safe casts: a malformed source value becomes NULL and is caught by a DQ rule, instead of failing the load
CREATE OR REPLACE FUNCTION ops.try_numeric(t text) RETURNS numeric LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN RETURN t::numeric; EXCEPTION WHEN others THEN RETURN NULL; END $$;
CREATE OR REPLACE FUNCTION ops.try_jsonb(t text) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN RETURN t::jsonb; EXCEPTION WHEN others THEN RETURN NULL; END $$;
CREATE OR REPLACE FUNCTION ops.try_date(t text) RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN RETURN t::date; EXCEPTION WHEN others THEN RETURN NULL; END $$;

CREATE OR REPLACE FUNCTION stg.norm_pypi(n text) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT lower(regexp_replace(n, '[-_.]+', '-', 'g')) $$;            -- PEP 503: Flask_Login -> flask-login

CREATE OR REPLACE FUNCTION stg.package_key(eco text, n text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE upper(eco)
           WHEN 'PYPI' THEN 'PYPI:' || stg.norm_pypi(n)
           WHEN 'NPM' THEN 'NPM:' || lower(n)
           WHEN 'PACKAGIST' THEN 'PACKAGIST:' || lower(n) END $$;

CREATE OR REPLACE FUNCTION stg.purl(eco text, n text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE upper(eco)
           WHEN 'PYPI' THEN 'pkg:pypi/' || stg.norm_pypi(n)
           WHEN 'NPM' THEN 'pkg:npm/' || replace(lower(n), '@', '%40')
           WHEN 'PACKAGIST' THEN 'pkg:composer/' || lower(n) END $$;

-- Any GitHub reference -> 'owner/repo' (lower case): https/ssh/git+ URLs, 'github:owner/repo', 'owner/repo'
CREATE OR REPLACE FUNCTION stg.norm_repo(u text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT lower(regexp_replace(
           COALESCE((regexp_match(u, 'github\.com[/:]([^/\s]+/[^/\s#?]+)'))[1],
                    (regexp_match(u, '^github:([^/\s]+/[^/\s#?]+)$'))[1],
                    (regexp_match(u, '^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$'))[1]),
           '\.git$', '')) $$;

CREATE OR REPLACE FUNCTION stg.strip_v(v text) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT regexp_replace(v, '^v(?=\d)', '') $$;                       -- Packagist 'v7.2.0' -> '7.2.0'

-- Composer v2 metadata is minified: every entry lists only the keys that changed
CREATE OR REPLACE FUNCTION stg.composer_expand(arr jsonb) RETURNS TABLE (seq int, v jsonb) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE cur jsonb := '{}'; item jsonb; k text; val jsonb; i int := 0;
BEGIN
  FOR item IN SELECT e FROM jsonb_array_elements(arr) e LOOP
    i := i + 1;
    FOR k, val IN SELECT * FROM jsonb_each(item) LOOP
      IF val = '"__unset"'::jsonb THEN cur := cur - k; ELSE cur := cur || jsonb_build_object(k, val); END IF;
    END LOOP;
    seq := i; v := cur; RETURN NEXT;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION stg.sev_rank(s text) RETURNS int LANGUAGE sql IMMUTABLE AS
$$ SELECT CASE upper(s) WHEN 'CRITICAL' THEN 4 WHEN 'HIGH' THEN 3 WHEN 'MODERATE' THEN 2 WHEN 'MEDIUM' THEN 2 WHEN 'LOW' THEN 1 ELSE 0 END $$;

-- ================================================================ TABLES
-- SRC-01 manifests
CREATE TABLE IF NOT EXISTS stg.manifest_dependency (
  project_id text NOT NULL, package_key text NOT NULL,
  ecosystem text NOT NULL, package_name text NOT NULL, version_used text NOT NULL,
  manifest_file text, manifest_sha256 text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (project_id, package_key));
-- Context from the lockfile; the G1 sample manifests list direct runtime dependencies only, hence the defaults
ALTER TABLE stg.manifest_dependency ADD COLUMN IF NOT EXISTS is_dev    boolean NOT NULL DEFAULT false;
ALTER TABLE stg.manifest_dependency ADD COLUMN IF NOT EXISTS is_direct boolean NOT NULL DEFAULT true;
ALTER TABLE stg.manifest_dependency ADD COLUMN IF NOT EXISTS install_path text;
-- One package can be installed in several versions (npm nesting): the version is part of the key
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.key_column_usage
                 WHERE table_schema = 'stg' AND table_name = 'manifest_dependency'
                   AND constraint_name = 'manifest_dependency_pkey' AND column_name = 'version_used') THEN
    ALTER TABLE stg.manifest_dependency DROP CONSTRAINT manifest_dependency_pkey;
    ALTER TABLE stg.manifest_dependency ADD PRIMARY KEY (project_id, package_key, version_used);
  END IF;
END $$;

-- SRC-02 PyPI
CREATE TABLE IF NOT EXISTS stg.pypi_package (
  package_key text PRIMARY KEY, name text, summary text, license text, license_expression text,
  license_classifier text, requires_python text, home_page text, latest_version text, repo_key text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS stg.pypi_release_file (
  package_key text NOT NULL, version text NOT NULL, filename text NOT NULL,
  packagetype text, python_version text, requires_python text, size_bytes bigint,
  upload_time_utc timestamptz, yanked boolean, yanked_reason text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version, filename));
CREATE TABLE IF NOT EXISTS stg.pypi_classifier (
  package_key text NOT NULL, classifier text NOT NULL,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, classifier));

-- SRC-02 npm
CREATE TABLE IF NOT EXISTS stg.npm_package (
  package_key text PRIMARY KEY, name text, license text, repository_url text, repo_key text,
  latest_version text, created_utc timestamptz, modified_utc timestamptz,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS stg.npm_version_time (
  package_key text NOT NULL, version text NOT NULL, released_at_utc timestamptz,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version));
CREATE TABLE IF NOT EXISTS stg.npm_dist_tag (
  package_key text NOT NULL, tag text NOT NULL, version text NOT NULL,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, tag));

-- SRC-02 Packagist
CREATE TABLE IF NOT EXISTS stg.packagist_version (
  package_key text NOT NULL, version text NOT NULL, version_raw text, version_normalized text,
  released_at_utc timestamptz, license text, source_url text, repo_key text, package_type text, abandoned text,
  is_stable boolean, source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version));

-- SRC-04 deps.dev
CREATE TABLE IF NOT EXISTS stg.depsdev_version (
  package_key text NOT NULL, version text NOT NULL, system text NOT NULL,
  published_at_utc timestamptz, is_default boolean, is_deprecated boolean, deprecated_reason text, licenses text[],
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version));
CREATE TABLE IF NOT EXISTS stg.depsdev_version_advisory (
  package_key text NOT NULL, version text NOT NULL, advisory_id text NOT NULL,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version, advisory_id));
CREATE TABLE IF NOT EXISTS stg.depsdev_related_project (
  package_key text NOT NULL, version text NOT NULL, project_id text NOT NULL,
  relation_type text NOT NULL, relation_provenance text, repo_key text,   -- one project can be SOURCE_REPO and ISSUE_TRACKER
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version, project_id, relation_type));
CREATE TABLE IF NOT EXISTS stg.depsdev_project (
  project_id text PRIMARY KEY, repo_key text, stars int, forks int, open_issues int, license text,
  description text, scorecard_overall numeric, scorecard_date date,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS stg.depsdev_scorecard_check (            -- extra
  project_id text NOT NULL, scorecard_date date NOT NULL, check_name text NOT NULL, score int, reason text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (project_id, scorecard_date, check_name));

-- SRC-03 OSV
CREATE TABLE IF NOT EXISTS stg.osv_vulnerability (
  vuln_id text PRIMARY KEY, source_db text, summary text,
  published_utc timestamptz, modified_utc timestamptz NOT NULL, withdrawn_utc timestamptz,
  severity_label text, cvss_vector text, github_reviewed boolean, nvd_published_utc timestamptz,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS stg.osv_alias (
  vuln_id text NOT NULL, alias text NOT NULL,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (vuln_id, alias));
CREATE TABLE IF NOT EXISTS stg.osv_range_event (
  vuln_id text NOT NULL, affected_seq int NOT NULL, range_seq int NOT NULL, event_seq int NOT NULL,
  ecosystem text, package_name text, package_key text, range_type text,
  introduced text, fixed text, last_affected text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (vuln_id, affected_seq, range_seq, event_seq));
CREATE TABLE IF NOT EXISTS stg.osv_cwe (                            -- extra
  vuln_id text NOT NULL, cwe_id text NOT NULL,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (vuln_id, cwe_id));
CREATE TABLE IF NOT EXISTS stg.osv_exposure (
  package_key text NOT NULL, version_used text NOT NULL, vuln_id text NOT NULL,
  osv_modified_utc timestamptz, queried_at_utc timestamptz,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (package_key, version_used, vuln_id));

-- SRC-05 GitHub
CREATE TABLE IF NOT EXISTS stg.github_repo (
  repo_key_requested text PRIMARY KEY, full_name text, moved boolean, archived boolean, is_fork boolean,
  pushed_at_utc timestamptz, created_at_utc timestamptz, stars int, forks int, open_issues int,
  license_spdx text, default_branch text, http_status int,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());

-- SRC-06 CISA KEV: one row per CVE in the latest catalog
CREATE TABLE IF NOT EXISTS stg.kev_vulnerability (
  cve_id text PRIMARY KEY, vendor_project text, product text, vulnerability_name text,
  date_added date, due_date date, known_ransomware text, cwes text[], catalog_version text,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());

-- SRC-07 FIRST EPSS: latest score per CVE (scores change daily; raw keeps every distinct response)
CREATE TABLE IF NOT EXISTS stg.epss_score (
  cve_id text PRIMARY KEY, epss_raw text, percentile_raw text, epss numeric, percentile numeric, score_date date,
  source_response_id bigint, loaded_at timestamptz NOT NULL DEFAULT now());

-- ================================================================ LOCKFILE PARSERS (SRC-01)
-- One row per lockfile entry of every active application, from the latest raw copy of each file.
-- Formats: G1 sample manifest (JSON {project, ecosystem, dependencies}), package-lock.json (v2/v3),
-- Pipfile.lock (+ Pipfile for direct dependencies), composer.lock (+ composer.json), bun.lock (text, JSONC).
-- resolvable = false for git/file/workspace/link entries: kept for DQ-MAN-01, never sent to OSV.
CREATE OR REPLACE FUNCTION stg.bun_json(t text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  -- bun.lock allows trailing commas. Remove a comma only when it is followed by } or ] and is not
  -- inside a string: strings are matched first and kept as they are.
  SELECT ops.try_jsonb(regexp_replace(t, '("(?:[^"\\]|\\.)*")|,(\s*[}\]])', '\1\2', 'g')) $$;

CREATE OR REPLACE VIEW stg.v_manifest_file AS
SELECT r.response_id, r.payload, r.payload_sha256, r.endpoint, r.request_url,
       CASE WHEN r.endpoint = 'manifest' THEN r.request_key ELSE split_part(r.request_key, '/', 1) END AS app_id,
       CASE WHEN r.endpoint = 'manifest' THEN 'g1-sample' ELSE lower(regexp_replace(r.request_key, '^.*/', '')) END AS file_name
FROM raw.v_api_response_latest r
LEFT JOIN ops.app_inventory i ON i.app_id = CASE WHEN r.endpoint = 'manifest' THEN r.request_key ELSE split_part(r.request_key, '/', 1) END
WHERE r.source_system = 'MANIFEST' AND r.endpoint IN ('manifest', 'lockfile', 'file') AND COALESCE(i.active, true);

CREATE OR REPLACE FUNCTION stg.manifest_entries()
RETURNS TABLE (project_id text, ecosystem text, package_name text, version_raw text, version_used text,
               is_dev boolean, is_direct boolean, install_path text, manifest_file text, manifest_sha256 text,
               source_response_id bigint, resolvable boolean)
LANGUAGE sql STABLE AS $$
WITH f AS (SELECT * FROM stg.v_manifest_file),
-- ---- G1 sample manifests: direct runtime dependencies only
sample AS (
  SELECT f.app_id, f.payload->>'ecosystem' AS eco, d.key AS name, d.value AS ver, false AS dev, true AS direct, d.key AS path,
         COALESCE(f.payload->>'file', 'manifest') AS file, f.payload_sha256 AS sha, f.response_id AS rid
  FROM f CROSS JOIN LATERAL jsonb_each_text(f.payload->'dependencies') d WHERE f.file_name = 'g1-sample'),
-- ---- npm package-lock.json (lockfileVersion 2/3): packages{"node_modules/a/node_modules/b": {...}}
npm AS (
  SELECT f.app_id, 'npm' AS eco, COALESCE(v->>'name', regexp_replace(e.key, '^.*node_modules/', '')) AS name, v->>'version' AS ver,
         COALESCE((v->>'dev')::boolean, false) AS dev,
         e.key = 'node_modules/' || regexp_replace(e.key, '^.*node_modules/', '')
           AND regexp_replace(e.key, '^.*node_modules/', '') IN (SELECT jsonb_object_keys(COALESCE(f.payload#>'{packages,""}'->k, '{}'))
                                                               FROM unnest(ARRAY['dependencies','devDependencies','optionalDependencies','peerDependencies']) k) AS direct,
         e.key AS path, 'package-lock.json' AS file, f.payload_sha256 AS sha, f.response_id AS rid,
         COALESCE(v->>'resolved', '') AS resolved
  FROM f CROSS JOIN LATERAL jsonb_each(COALESCE(f.payload->'packages', '{}')) e(key, v)
  WHERE f.file_name = 'package-lock.json' AND e.key LIKE '%node_modules/%' AND NOT COALESCE((v->>'link')::boolean, false) AND v ? 'version'),
-- ---- Pipfile.lock: default (runtime) and develop sections; direct = listed in Pipfile
pipfile_direct AS (
  SELECT f.app_id, stg.norm_pypi((regexp_match(l.line, '^\s*"?([A-Za-z0-9_.\-]+)"?\s*='))[1]) AS name
  FROM f CROSS JOIN LATERAL (
         SELECT line, max(section) OVER (ORDER BY n ROWS UNBOUNDED PRECEDING) AS section_seen, n,
                (array_agg(section) FILTER (WHERE section IS NOT NULL) OVER (ORDER BY n ROWS UNBOUNDED PRECEDING)) AS sections
         FROM (SELECT line, n, (regexp_match(line, '^\s*\[([^\]]+)\]\s*$'))[1] AS section
               FROM regexp_split_to_table(f.payload->>'raw_text', '\r?\n') WITH ORDINALITY t(line, n)) s) l
  WHERE f.file_name = 'pipfile' AND l.sections[array_length(l.sections, 1)] IN ('packages', 'dev-packages')
    AND l.line ~ '^\s*"?[A-Za-z0-9_.\-]+"?\s*='),
pipenv AS (
  SELECT f.app_id, 'PyPI' AS eco, e.key AS name, regexp_replace(COALESCE(e.value->>'version', ''), '^==', '') AS ver,
         s.section = 'develop' AND NOT (f.payload->'default') ? e.key AS dev,
         CASE WHEN EXISTS (SELECT 1 FROM f p WHERE p.app_id = f.app_id AND p.file_name = 'pipfile')
              THEN stg.norm_pypi(e.key) IN (SELECT d.name FROM pipfile_direct d WHERE d.app_id = f.app_id) ELSE true END AS direct,
         s.section || '/' || e.key AS path, 'Pipfile.lock' AS file, f.payload_sha256 AS sha, f.response_id AS rid,
         COALESCE(e.value->>'version', '') ~ '^==\d' AS ok
  FROM f CROSS JOIN LATERAL unnest(ARRAY['default', 'develop']) s(section)
  CROSS JOIN LATERAL jsonb_each(COALESCE(f.payload->s.section, '{}')) e
  WHERE f.file_name = 'pipfile.lock'),
-- ---- composer.lock: packages (runtime) and packages-dev; direct = require/require-dev of composer.json
composer AS (
  SELECT f.app_id, 'Packagist' AS eco, lower(p->>'name') AS name, stg.strip_v(p->>'version') AS ver, s.section = 'packages-dev' AS dev,
         CASE WHEN c.payload IS NULL THEN true
              ELSE lower(p->>'name') IN (SELECT lower(k) FROM jsonb_object_keys(COALESCE(c.payload->'require', '{}') || COALESCE(c.payload->'require-dev', '{}')) k)
         END AS direct,
         s.section || '/' || lower(p->>'name') AS path, 'composer.lock' AS file, f.payload_sha256 AS sha, f.response_id AS rid
  FROM f CROSS JOIN LATERAL unnest(ARRAY['packages', 'packages-dev']) s(section)
  CROSS JOIN LATERAL jsonb_array_elements(CASE jsonb_typeof(f.payload->s.section) WHEN 'array' THEN f.payload->s.section ELSE '[]' END) p
  LEFT JOIN f c ON c.app_id = f.app_id AND c.file_name = 'composer.json'
  WHERE f.file_name = 'composer.lock'),
-- ---- bun.lock (text format, Bun >= 1.2): packages{"key": ["name@version", registry, {dependencies...}, integrity]}
bun_doc AS (
  SELECT f.app_id, stg.bun_json(f.payload->>'raw_text') AS j, f.payload_sha256 AS sha, f.response_id AS rid
  FROM f WHERE f.file_name = 'bun.lock'),
bun_pkg AS (
  SELECT b.app_id, e.key, e.value AS arr, b.sha, b.rid,
         -- "name@version"; npm aliases are "alias@npm:real@version"
         (regexp_match(CASE WHEN e.value->>0 ~ '^@?[^@]+@npm:' THEN substring(e.value->>0 FROM '@npm:(.*)$') ELSE e.value->>0 END,
                       '^(@?[^@]+)@(.*)$')) AS nv
  FROM bun_doc b CROSS JOIN LATERAL jsonb_each(COALESCE(b.j->'packages', '{}')) e
  WHERE jsonb_typeof(e.value) = 'array'),
bun_root AS (
  SELECT b.app_id, k AS kind, n AS name
  FROM bun_doc b CROSS JOIN LATERAL unnest(ARRAY['dependencies','optionalDependencies','peerDependencies','devDependencies']) k
  CROSS JOIN LATERAL jsonb_object_keys(COALESCE(b.j#>ARRAY['workspaces', '', k], '{}')) n),
-- runtime = reachable from the non-dev root dependencies. A dependency N of package K resolves to the
-- nested key "K/N" when it exists, else to the top-level key "N" (deeper hoisting is approximated)
bun_runtime AS (
  WITH RECURSIVE reach(app_id, key) AS (
    SELECT r.app_id, r.name FROM bun_root r
    WHERE r.kind <> 'devDependencies' AND EXISTS (SELECT 1 FROM bun_pkg p WHERE p.app_id = r.app_id AND p.key = r.name)
    UNION
    SELECT p.app_id, CASE WHEN EXISTS (SELECT 1 FROM bun_pkg q WHERE q.app_id = p.app_id AND q.key = p.key || '/' || d.name)
                          THEN p.key || '/' || d.name ELSE d.name END
    FROM reach JOIN bun_pkg p ON p.app_id = reach.app_id AND p.key = reach.key
    CROSS JOIN LATERAL (SELECT jsonb_object_keys(CASE jsonb_typeof(p.arr->2) WHEN 'object'
                          THEN COALESCE(p.arr->2->'dependencies', '{}') || COALESCE(p.arr->2->'optionalDependencies', '{}')
                               || COALESCE(p.arr->2->'peerDependencies', '{}') ELSE '{}' END)) d(name))
  SELECT * FROM reach),
bun AS (
  SELECT p.app_id, 'npm' AS eco, p.nv[1] AS name, p.nv[2] AS ver,
         NOT EXISTS (SELECT 1 FROM bun_runtime r WHERE r.app_id = p.app_id AND r.key = p.key) AS dev,
         EXISTS (SELECT 1 FROM bun_root r WHERE r.app_id = p.app_id AND r.name = p.key) AS direct,
         p.key AS path, 'bun.lock' AS file, p.sha, p.rid
  FROM bun_pkg p WHERE p.nv IS NOT NULL)
SELECT app_id, eco, name, ver, stg.strip_v(ver), dev, direct, path, file, sha, rid, true FROM sample
UNION ALL SELECT app_id, eco, name, ver, ver, dev, direct, path, file, sha, rid,
                 ver ~ '^\d+\.\d+' AND resolved !~ '^(git|file|link|https?://(?!registry\.npmjs\.org))' FROM npm
UNION ALL SELECT app_id, eco, name, ver, ver, dev, direct, path, file, sha, rid, ok FROM pipenv
UNION ALL SELECT app_id, eco, name, ver, ver, dev, direct, path, file, sha, rid, ver ~ '^\d' FROM composer
UNION ALL SELECT app_id, eco, name, ver, ver, dev, direct, path, file, sha, rid, ver ~ '^\d' FROM bun
$$;

-- Entries that cannot be checked against a registry (DQ-MAN-01 evidence)
CREATE OR REPLACE VIEW stg.v_manifest_unresolved AS
SELECT project_id, ecosystem, package_name, version_raw, install_path, manifest_file
FROM stg.manifest_entries() WHERE NOT resolvable;

-- Registry documents with the parts that are expanded row by row (versions, release files) taken out once.
-- An npm packument can be several MB; reading r.payload->>'name' next to jsonb_each(r.payload->'time')
-- decompresses the whole document again for every version (177k rows on the RealWorld apps: hours).
-- OFFSET 0 keeps the planner from inlining the subquery, so each document is read once.
CREATE OR REPLACE VIEW stg.v_raw_doc AS
SELECT response_id, source_system, name, releases, classifiers, npm_time, npm_dist_tags
FROM (SELECT r.response_id, r.source_system,
             CASE r.source_system WHEN 'PYPI' THEN r.payload#>>'{info,name}' ELSE r.payload->>'name' END AS name,
             CASE WHEN r.source_system = 'PYPI' THEN r.payload->'releases' END AS releases,
             CASE WHEN r.source_system = 'PYPI' THEN r.payload#>'{info,classifiers}' END AS classifiers,
             CASE WHEN r.source_system = 'NPM' THEN r.payload->'time' END AS npm_time,
             CASE WHEN r.source_system = 'NPM' THEN r.payload->'dist-tags' END AS npm_dist_tags
      FROM raw.v_api_response_latest r
      WHERE r.source_system IN ('PYPI', 'NPM')
      OFFSET 0) d;

-- ================================================================ REFRESH FUNCTIONS
-- Pattern: INSERT ... ON CONFLICT DO UPDATE ... WHERE the business columns changed.
-- Audit columns (source_response_id, loaded_at) are ignored in the comparison.

-- Staged = latest lockfile of every active application. Entries that disappear from the lockfile, and
-- applications that are switched off in ops.app_inventory, are deleted (staging mirrors the source).
CREATE OR REPLACE FUNCTION stg.refresh_manifest() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; total int := 0;
BEGIN
  CREATE TEMP TABLE _m ON COMMIT DROP AS
  SELECT e.project_id, stg.package_key(e.ecosystem, e.package_name) AS package_key, e.ecosystem, min(e.package_name) AS package_name,
         e.version_used, bool_and(e.is_dev) AS is_dev, bool_or(e.is_direct) AS is_direct, min(e.install_path) AS install_path,
         min(e.manifest_file) AS manifest_file, min(e.manifest_sha256) AS manifest_sha256, min(e.source_response_id) AS source_response_id
  FROM stg.manifest_entries() e
  WHERE e.resolvable AND stg.package_key(e.ecosystem, e.package_name) IS NOT NULL
  GROUP BY e.project_id, stg.package_key(e.ecosystem, e.package_name), e.ecosystem, e.version_used;

  INSERT INTO stg.manifest_dependency AS t (project_id, package_key, ecosystem, package_name, version_used, is_dev, is_direct,
         install_path, manifest_file, manifest_sha256, source_response_id)
  SELECT project_id, package_key, ecosystem, package_name, version_used, is_dev, is_direct, install_path, manifest_file, manifest_sha256, source_response_id
  FROM _m
  ON CONFLICT (project_id, package_key, version_used) DO UPDATE SET package_name = EXCLUDED.package_name, is_dev = EXCLUDED.is_dev,
    is_direct = EXCLUDED.is_direct, install_path = EXCLUDED.install_path, manifest_file = EXCLUDED.manifest_file,
    manifest_sha256 = EXCLUDED.manifest_sha256, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.package_name, t.is_dev, t.is_direct, t.manifest_sha256) IS DISTINCT FROM (EXCLUDED.package_name, EXCLUDED.is_dev, EXCLUDED.is_direct, EXCLUDED.manifest_sha256);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  DELETE FROM stg.manifest_dependency t
  WHERE NOT EXISTS (SELECT 1 FROM _m WHERE _m.project_id = t.project_id AND _m.package_key = t.package_key AND _m.version_used = t.version_used);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN total + n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_pypi() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; m int; total int := 0;
BEGIN
  INSERT INTO stg.pypi_package AS t (package_key, name, summary, license, license_expression, license_classifier, requires_python, home_page, latest_version, repo_key, source_response_id)
  SELECT stg.package_key('PYPI', i->>'name'), i->>'name', left(i->>'summary', 300), NULLIF(left(i->>'license', 200), ''), i->>'license_expression',
         (SELECT string_agg(split_part(c, ' :: ', array_length(string_to_array(c, ' :: '), 1)), '; ')
            FROM jsonb_array_elements_text(i->'classifiers') c WHERE c LIKE 'License ::%'),
         i->>'requires_python', i->>'home_page', i->>'version',
         (SELECT stg.norm_repo(u) FROM (SELECT value AS u FROM jsonb_each_text(CASE jsonb_typeof(i->'project_urls') WHEN 'object' THEN i->'project_urls' ELSE '{}' END)
                                        UNION ALL SELECT i->>'home_page') x WHERE stg.norm_repo(u) IS NOT NULL LIMIT 1),
         r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload->'info' AS i) x
  WHERE r.source_system = 'PYPI'
  ON CONFLICT (package_key) DO UPDATE SET name = EXCLUDED.name, summary = EXCLUDED.summary, license = EXCLUDED.license,
    license_expression = EXCLUDED.license_expression, license_classifier = EXCLUDED.license_classifier, requires_python = EXCLUDED.requires_python,
    home_page = EXCLUDED.home_page, latest_version = EXCLUDED.latest_version, repo_key = EXCLUDED.repo_key,
    source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.license, t.license_expression, t.license_classifier, t.latest_version, t.repo_key)
        IS DISTINCT FROM (EXCLUDED.license, EXCLUDED.license_expression, EXCLUDED.license_classifier, EXCLUDED.latest_version, EXCLUDED.repo_key);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.pypi_release_file AS t (package_key, version, filename, packagetype, python_version, requires_python, size_bytes, upload_time_utc, yanked, yanked_reason, source_response_id)
  SELECT stg.package_key('PYPI', r.name), rel.key, f->>'filename', f->>'packagetype', f->>'python_version', f->>'requires_python',
         (f->>'size')::bigint, (f->>'upload_time_iso_8601')::timestamptz, (f->>'yanked')::boolean, f->>'yanked_reason', r.response_id
  FROM stg.v_raw_doc r
  CROSS JOIN LATERAL jsonb_each(r.releases) rel
  CROSS JOIN LATERAL jsonb_array_elements(rel.value) f
  WHERE r.source_system = 'PYPI'
  ON CONFLICT (package_key, version, filename) DO UPDATE SET yanked = EXCLUDED.yanked, yanked_reason = EXCLUDED.yanked_reason,
    source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.yanked, t.yanked_reason) IS DISTINCT FROM (EXCLUDED.yanked, EXCLUDED.yanked_reason);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.pypi_classifier (package_key, classifier, source_response_id)
  SELECT stg.package_key('PYPI', r.name), c, r.response_id
  FROM stg.v_raw_doc r CROSS JOIN LATERAL jsonb_array_elements_text(r.classifiers) c
  WHERE r.source_system = 'PYPI'
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS m = ROW_COUNT; RETURN total + m;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_npm() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; total int := 0;
BEGIN
  INSERT INTO stg.npm_package AS t (package_key, name, license, repository_url, repo_key, latest_version, created_utc, modified_utc, source_response_id)
  SELECT stg.package_key('NPM', p->>'name'), p->>'name',
         CASE jsonb_typeof(p->'license') WHEN 'string' THEN p->>'license' WHEN 'object' THEN p#>>'{license,type}' END,
         COALESCE(p#>>'{repository,url}', CASE jsonb_typeof(p->'repository') WHEN 'string' THEN p->>'repository' END),
         stg.norm_repo(COALESCE(p#>>'{repository,url}', CASE jsonb_typeof(p->'repository') WHEN 'string' THEN p->>'repository' END)),
         p#>>'{dist-tags,latest}', (p#>>'{time,created}')::timestamptz, (p#>>'{time,modified}')::timestamptz, r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload AS p) x
  WHERE r.source_system = 'NPM'
  ON CONFLICT (package_key) DO UPDATE SET license = EXCLUDED.license, repository_url = EXCLUDED.repository_url, repo_key = EXCLUDED.repo_key,
    latest_version = EXCLUDED.latest_version, modified_utc = EXCLUDED.modified_utc, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.license, t.repo_key, t.latest_version, t.modified_utc) IS DISTINCT FROM (EXCLUDED.license, EXCLUDED.repo_key, EXCLUDED.latest_version, EXCLUDED.modified_utc);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.npm_version_time AS t (package_key, version, released_at_utc, source_response_id)
  SELECT stg.package_key('NPM', r.name), e.key, (e.value #>> '{}')::timestamptz, r.response_id
  FROM stg.v_raw_doc r CROSS JOIN LATERAL jsonb_each(r.npm_time) e
  WHERE r.source_system = 'NPM' AND e.key NOT IN ('created', 'modified')
  ON CONFLICT (package_key, version) DO UPDATE SET released_at_utc = EXCLUDED.released_at_utc, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE t.released_at_utc IS DISTINCT FROM EXCLUDED.released_at_utc;
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.npm_dist_tag AS t (package_key, tag, version, source_response_id)
  SELECT stg.package_key('NPM', r.name), e.key, e.value #>> '{}', r.response_id
  FROM stg.v_raw_doc r CROSS JOIN LATERAL jsonb_each(r.npm_dist_tags) e
  WHERE r.source_system = 'NPM'
  ON CONFLICT (package_key, tag) DO UPDATE SET version = EXCLUDED.version, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE t.version IS DISTINCT FROM EXCLUDED.version;
  GET DIAGNOSTICS n = ROW_COUNT; RETURN total + n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_packagist() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  INSERT INTO stg.packagist_version AS t (package_key, version, version_raw, version_normalized, released_at_utc, license, source_url, repo_key, package_type, abandoned, is_stable, source_response_id)
  SELECT DISTINCT ON (stg.package_key('PACKAGIST', pk.key), stg.strip_v(x.v->>'version'))
         stg.package_key('PACKAGIST', pk.key), stg.strip_v(x.v->>'version'), x.v->>'version', x.v->>'version_normalized',
         (x.v->>'time')::timestamptz,
         (SELECT string_agg(l, ',') FROM jsonb_array_elements_text(CASE jsonb_typeof(x.v->'license') WHEN 'array' THEN x.v->'license' ELSE '[]' END) l),
         x.v#>>'{source,url}', stg.norm_repo(x.v#>>'{source,url}'), x.v->>'type', x.v->>'abandoned',
         (x.v->>'version') !~* '(dev|alpha|beta|rc)', r.response_id
  FROM raw.v_api_response_latest r
  CROSS JOIN LATERAL jsonb_each(r.payload->'packages') pk
  CROSS JOIN LATERAL stg.composer_expand(pk.value) x
  WHERE r.source_system = 'PACKAGIST'
  ORDER BY stg.package_key('PACKAGIST', pk.key), stg.strip_v(x.v->>'version'), x.seq
  ON CONFLICT (package_key, version) DO UPDATE SET released_at_utc = EXCLUDED.released_at_utc, license = EXCLUDED.license, repo_key = EXCLUDED.repo_key,
    abandoned = EXCLUDED.abandoned, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.released_at_utc, t.license, t.repo_key, t.abandoned) IS DISTINCT FROM (EXCLUDED.released_at_utc, EXCLUDED.license, EXCLUDED.repo_key, EXCLUDED.abandoned);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_depsdev() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; total int := 0;
BEGIN
  INSERT INTO stg.depsdev_version AS t (package_key, version, system, published_at_utc, is_default, is_deprecated, deprecated_reason, licenses, source_response_id)
  SELECT stg.package_key(p#>>'{versionKey,system}', p#>>'{versionKey,name}'), p#>>'{versionKey,version}', p#>>'{versionKey,system}',
         (p->>'publishedAt')::timestamptz, (p->>'isDefault')::boolean, (p->>'isDeprecated')::boolean, NULLIF(p->>'deprecatedReason', ''),
         ARRAY(SELECT jsonb_array_elements_text(COALESCE(p->'licenses', '[]'))), r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload AS p) x
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'version'
  ON CONFLICT (package_key, version) DO UPDATE SET is_default = EXCLUDED.is_default, is_deprecated = EXCLUDED.is_deprecated,
    deprecated_reason = EXCLUDED.deprecated_reason, licenses = EXCLUDED.licenses, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.is_default, t.is_deprecated, t.licenses) IS DISTINCT FROM (EXCLUDED.is_default, EXCLUDED.is_deprecated, EXCLUDED.licenses);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.depsdev_version_advisory (package_key, version, advisory_id, source_response_id)
  SELECT stg.package_key(r.payload#>>'{versionKey,system}', r.payload#>>'{versionKey,name}'), r.payload#>>'{versionKey,version}', a->>'id', r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'advisoryKeys', '[]')) a
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'version'
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.depsdev_related_project AS t (package_key, version, project_id, relation_type, relation_provenance, repo_key, source_response_id)
  -- deps.dev can list the same project twice with different provenance (e.g. SLSA_ATTESTATION and
  -- UNVERIFIED_METADATA for axios 1.6.2): keep one row, the attested one first.
  SELECT DISTINCT ON (1, 2, 3, 4)
         stg.package_key(r.payload#>>'{versionKey,system}', r.payload#>>'{versionKey,name}'), r.payload#>>'{versionKey,version}',
         rp#>>'{projectKey,id}', rp->>'relationType', rp->>'relationProvenance', stg.norm_repo('https://' || (rp#>>'{projectKey,id}')), r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'relatedProjects', '[]')) rp
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'version'
  ORDER BY 1, 2, 3, 4, CASE rp->>'relationProvenance' WHEN 'SLSA_ATTESTATION' THEN 0 WHEN 'UNVERIFIED_METADATA' THEN 2 ELSE 1 END, 5
  ON CONFLICT (package_key, version, project_id, relation_type) DO UPDATE SET relation_provenance = EXCLUDED.relation_provenance,
    source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE t.relation_provenance IS DISTINCT FROM EXCLUDED.relation_provenance;
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.depsdev_project AS t (project_id, repo_key, stars, forks, open_issues, license, description, scorecard_overall, scorecard_date, source_response_id)
  SELECT p#>>'{projectKey,id}', stg.norm_repo('https://' || (p#>>'{projectKey,id}')), (p->>'starsCount')::int, (p->>'forksCount')::int,
         (p->>'openIssuesCount')::int, p->>'license', left(p->>'description', 300),
         (p#>>'{scorecard,overallScore}')::numeric, (p#>>'{scorecard,date}')::timestamptz::date, r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload AS p) x
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'project'
  ON CONFLICT (project_id) DO UPDATE SET stars = EXCLUDED.stars, forks = EXCLUDED.forks, open_issues = EXCLUDED.open_issues, license = EXCLUDED.license,
    scorecard_overall = EXCLUDED.scorecard_overall, scorecard_date = EXCLUDED.scorecard_date, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.stars, t.forks, t.open_issues, t.scorecard_overall, t.scorecard_date)
        IS DISTINCT FROM (EXCLUDED.stars, EXCLUDED.forks, EXCLUDED.open_issues, EXCLUDED.scorecard_overall, EXCLUDED.scorecard_date);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.depsdev_scorecard_check (project_id, scorecard_date, check_name, score, reason, source_response_id)
  SELECT r.payload#>>'{projectKey,id}', (r.payload#>>'{scorecard,date}')::timestamptz::date, c->>'name', (c->>'score')::int, left(c->>'reason', 300), r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload#>'{scorecard,checks}', '[]')) c
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'project' AND r.payload#>>'{scorecard,date}' IS NOT NULL
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT; RETURN total + n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_osv() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; total int := 0;
BEGIN
  INSERT INTO stg.osv_vulnerability AS t (vuln_id, source_db, summary, published_utc, modified_utc, withdrawn_utc, severity_label, cvss_vector, github_reviewed, nvd_published_utc, source_response_id)
  SELECT p->>'id', split_part(p->>'id', '-', 1), left(p->>'summary', 300), (p->>'published')::timestamptz, (p->>'modified')::timestamptz,
         (p->>'withdrawn')::timestamptz, upper(p#>>'{database_specific,severity}'),
         (SELECT s->>'score' FROM jsonb_array_elements(COALESCE(p->'severity', '[]')) s ORDER BY s->>'type' DESC LIMIT 1),
         (p#>>'{database_specific,github_reviewed}')::boolean, (p#>>'{database_specific,nvd_published_at}')::timestamptz, r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload AS p) x
  WHERE r.source_system = 'OSV' AND r.endpoint = 'vuln'
  ON CONFLICT (vuln_id) DO UPDATE SET summary = EXCLUDED.summary, modified_utc = EXCLUDED.modified_utc, withdrawn_utc = EXCLUDED.withdrawn_utc,
    severity_label = EXCLUDED.severity_label, cvss_vector = EXCLUDED.cvss_vector, github_reviewed = EXCLUDED.github_reviewed,
    source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.modified_utc, t.withdrawn_utc, t.severity_label, t.cvss_vector) IS DISTINCT FROM (EXCLUDED.modified_utc, EXCLUDED.withdrawn_utc, EXCLUDED.severity_label, EXCLUDED.cvss_vector);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.osv_alias (vuln_id, alias, source_response_id)
  SELECT r.payload->>'id', a, r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements_text(COALESCE(r.payload->'aliases', '[]')) a
  WHERE r.source_system = 'OSV' AND r.endpoint = 'vuln'
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.osv_range_event AS t (vuln_id, affected_seq, range_seq, event_seq, ecosystem, package_name, package_key, range_type, introduced, fixed, last_affected, source_response_id)
  SELECT r.payload->>'id', af.o::int, rg.o::int, ev.o::int, af.a#>>'{package,ecosystem}', af.a#>>'{package,name}',
         stg.package_key(af.a#>>'{package,ecosystem}', af.a#>>'{package,name}'), rg.g->>'type',
         ev.e->>'introduced', ev.e->>'fixed', ev.e->>'last_affected', r.response_id
  FROM raw.v_api_response_latest r
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'affected', '[]')) WITH ORDINALITY af(a, o)
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(af.a->'ranges', '[]')) WITH ORDINALITY rg(g, o)
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(rg.g->'events', '[]')) WITH ORDINALITY ev(e, o)
  WHERE r.source_system = 'OSV' AND r.endpoint = 'vuln'
  ON CONFLICT (vuln_id, affected_seq, range_seq, event_seq) DO UPDATE SET introduced = EXCLUDED.introduced, fixed = EXCLUDED.fixed,
    last_affected = EXCLUDED.last_affected, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.introduced, t.fixed, t.last_affected) IS DISTINCT FROM (EXCLUDED.introduced, EXCLUDED.fixed, EXCLUDED.last_affected);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  INSERT INTO stg.osv_cwe (vuln_id, cwe_id, source_response_id)
  SELECT r.payload->>'id', c, r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements_text(COALESCE(r.payload#>'{database_specific,cwe_ids}', '[]')) c
  WHERE r.source_system = 'OSV' AND r.endpoint = 'vuln'
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;

  -- exposure: querybatch results are in the same order as the queries kept in request_body
  INSERT INTO stg.osv_exposure AS t (package_key, version_used, vuln_id, osv_modified_utc, queried_at_utc, source_response_id)
  SELECT DISTINCT ON (stg.package_key(q.q#>>'{package,ecosystem}', q.q#>>'{package,name}'), q.q->>'version', v->>'id')
         stg.package_key(q.q#>>'{package,ecosystem}', q.q#>>'{package,name}'), q.q->>'version', v->>'id',
         (v->>'modified')::timestamptz, r.fetched_at, r.response_id
  FROM raw.v_api_response_latest r
  CROSS JOIN LATERAL jsonb_array_elements(r.request_body->'queries') WITH ORDINALITY q(q, o)
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'results'->((q.o - 1)::int)->'vulns', '[]')) v
  WHERE r.source_system = 'OSV' AND r.endpoint = 'querybatch'
  ORDER BY stg.package_key(q.q#>>'{package,ecosystem}', q.q#>>'{package,name}'), q.q->>'version', v->>'id', r.fetched_at DESC
  ON CONFLICT (package_key, version_used, vuln_id) DO UPDATE SET osv_modified_utc = EXCLUDED.osv_modified_utc, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE t.osv_modified_utc IS DISTINCT FROM EXCLUDED.osv_modified_utc;
  GET DIAGNOSTICS n = ROW_COUNT; RETURN total + n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_github() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  INSERT INTO stg.github_repo AS t (repo_key_requested, full_name, moved, archived, is_fork, pushed_at_utc, created_at_utc, stars, forks, open_issues, license_spdx, default_branch, http_status, source_response_id)
  SELECT lower(r.request_key), lower(p->>'full_name'), lower(p->>'full_name') <> lower(r.request_key), (p->>'archived')::boolean, (p->>'fork')::boolean,
         (p->>'pushed_at')::timestamptz, (p->>'created_at')::timestamptz, (p->>'stargazers_count')::int, (p->>'forks_count')::int,
         (p->>'open_issues_count')::int, p#>>'{license,spdx_id}', p->>'default_branch', COALESCE(r.http_status, 200), r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL (SELECT r.payload AS p) x
  WHERE r.source_system = 'GITHUB'
  ON CONFLICT (repo_key_requested) DO UPDATE SET full_name = EXCLUDED.full_name, moved = EXCLUDED.moved, archived = EXCLUDED.archived,
    pushed_at_utc = EXCLUDED.pushed_at_utc, stars = EXCLUDED.stars, forks = EXCLUDED.forks, open_issues = EXCLUDED.open_issues,
    license_spdx = EXCLUDED.license_spdx, http_status = EXCLUDED.http_status, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.full_name, t.archived, t.pushed_at_utc, t.stars, t.open_issues, t.license_spdx)
        IS DISTINCT FROM (EXCLUDED.full_name, EXCLUDED.archived, EXCLUDED.pushed_at_utc, EXCLUDED.stars, EXCLUDED.open_issues, EXCLUDED.license_spdx);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

-- KEV is a full catalog: entries missing from the latest catalog are removed (CISA rarely withdraws one)
CREATE OR REPLACE FUNCTION stg.refresh_kev() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int; total int := 0; latest raw.api_response%ROWTYPE;
BEGIN
  SELECT * INTO latest FROM raw.v_api_response_latest WHERE source_system = 'KEV' AND endpoint = 'catalog';
  IF NOT FOUND THEN RETURN 0; END IF;
  INSERT INTO stg.kev_vulnerability AS t (cve_id, vendor_project, product, vulnerability_name, date_added, due_date,
         known_ransomware, cwes, catalog_version, source_response_id)
  SELECT DISTINCT ON (btrim(v->>'cveID')) btrim(v->>'cveID'), v->>'vendorProject', v->>'product', v->>'vulnerabilityName',
         ops.try_date(v->>'dateAdded'), ops.try_date(v->>'dueDate'), v->>'knownRansomwareCampaignUse',
         ARRAY(SELECT jsonb_array_elements_text(CASE jsonb_typeof(v->'cwes') WHEN 'array' THEN v->'cwes' ELSE '[]' END)),
         latest.payload->>'catalogVersion', latest.response_id
  FROM jsonb_array_elements(COALESCE(latest.payload->'vulnerabilities', '[]')) v
  WHERE NULLIF(btrim(v->>'cveID'), '') IS NOT NULL
  ORDER BY btrim(v->>'cveID'), ops.try_date(v->>'dateAdded') DESC NULLS LAST
  ON CONFLICT (cve_id) DO UPDATE SET vendor_project = EXCLUDED.vendor_project, product = EXCLUDED.product,
    vulnerability_name = EXCLUDED.vulnerability_name, date_added = EXCLUDED.date_added, due_date = EXCLUDED.due_date,
    known_ransomware = EXCLUDED.known_ransomware, cwes = EXCLUDED.cwes, catalog_version = EXCLUDED.catalog_version,
    source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.date_added, t.due_date, t.known_ransomware, t.cwes, t.vulnerability_name)
        IS DISTINCT FROM (EXCLUDED.date_added, EXCLUDED.due_date, EXCLUDED.known_ransomware, EXCLUDED.cwes, EXCLUDED.vulnerability_name);
  GET DIAGNOSTICS n = ROW_COUNT; total := total + n;
  DELETE FROM stg.kev_vulnerability k
  WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(latest.payload->'vulnerabilities', '[]')) v WHERE btrim(v->>'cveID') = k.cve_id);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN total + n;
END $$;

-- EPSS: newest score date per CVE over every batch response (batches change when CVEs are added)
CREATE OR REPLACE FUNCTION stg.refresh_epss() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  INSERT INTO stg.epss_score AS t (cve_id, epss_raw, percentile_raw, epss, percentile, score_date, source_response_id)
  SELECT DISTINCT ON (upper(d->>'cve')) upper(d->>'cve'), d->>'epss', d->>'percentile',
         ops.try_numeric(d->>'epss'), ops.try_numeric(d->>'percentile'), ops.try_date(COALESCE(d->>'date', d->>'created')), r.response_id
  FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'data', '[]')) d
  WHERE r.source_system = 'EPSS' AND r.endpoint = 'scores' AND d->>'cve' IS NOT NULL
  ORDER BY upper(d->>'cve'), ops.try_date(COALESCE(d->>'date', d->>'created')) DESC NULLS LAST, r.fetched_at DESC
  ON CONFLICT (cve_id) DO UPDATE SET epss_raw = EXCLUDED.epss_raw, percentile_raw = EXCLUDED.percentile_raw, epss = EXCLUDED.epss,
    percentile = EXCLUDED.percentile, score_date = EXCLUDED.score_date, source_response_id = EXCLUDED.source_response_id, loaded_at = now()
  WHERE (t.epss_raw, t.percentile_raw, t.score_date) IS DISTINCT FROM (EXCLUDED.epss_raw, EXCLUDED.percentile_raw, EXCLUDED.score_date);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

CREATE OR REPLACE FUNCTION stg.refresh_all() RETURNS TABLE (step text, rows_changed int) LANGUAGE sql AS $$
  SELECT 'manifest', stg.refresh_manifest() UNION ALL SELECT 'pypi', stg.refresh_pypi() UNION ALL SELECT 'npm', stg.refresh_npm()
  UNION ALL SELECT 'packagist', stg.refresh_packagist() UNION ALL SELECT 'depsdev', stg.refresh_depsdev()
  UNION ALL SELECT 'osv', stg.refresh_osv() UNION ALL SELECT 'github', stg.refresh_github()
  UNION ALL SELECT 'kev', stg.refresh_kev() UNION ALL SELECT 'epss', stg.refresh_epss() $$;

-- Unified release list (all registries) used by DQ-VER-01, DQ-REL-01 and libyears
CREATE OR REPLACE VIEW stg.v_registry_release AS
SELECT package_key, version, min(released_at_utc) AS released_at_utc
FROM (
SELECT package_key, version, min(upload_time_utc) AS released_at_utc FROM stg.pypi_release_file GROUP BY 1, 2
UNION ALL
SELECT stg.package_key('PYPI', r.name), rel.key, NULL::timestamptz      -- PyPI versions without files (no date)
FROM stg.v_raw_doc r CROSS JOIN LATERAL jsonb_each(r.releases) rel
WHERE r.source_system = 'PYPI' AND jsonb_array_length(rel.value) = 0
UNION ALL
SELECT package_key, version, released_at_utc FROM stg.npm_version_time
UNION ALL
SELECT package_key, version, released_at_utc FROM stg.packagist_version
) releases GROUP BY package_key, version;

-- ================================================================ MDM (crosswalks)
CREATE OR REPLACE FUNCTION mdm.refresh_package_identity() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  WITH m AS (
    SELECT package_key, min(ecosystem) AS ecosystem, array_agg(DISTINCT package_name ORDER BY package_name) AS names,
           min(package_name) AS any_name
    FROM stg.manifest_dependency GROUP BY package_key),
  reg AS (
    SELECT package_key, repo_key FROM stg.pypi_package
    UNION ALL SELECT package_key, repo_key FROM stg.npm_package
    UNION ALL (SELECT DISTINCT ON (package_key) package_key, repo_key FROM stg.packagist_version
               WHERE is_stable ORDER BY package_key, released_at_utc DESC NULLS LAST)),
  dd AS (SELECT DISTINCT ON (package_key) package_key, repo_key FROM stg.depsdev_related_project
         WHERE relation_type = 'SOURCE_REPO' AND repo_key IS NOT NULL ORDER BY package_key, version DESC),
  x AS (
    SELECT m.package_key, m.ecosystem, m.names, stg.purl(m.ecosystem, m.any_name) AS purl, reg.repo_key AS r_reg, dd.repo_key AS r_dd,
           gr.full_name AS gh_reg, gd.full_name AS gh_dd
    FROM m LEFT JOIN reg USING (package_key) LEFT JOIN dd USING (package_key)
    LEFT JOIN stg.github_repo gr ON gr.repo_key_requested = reg.repo_key AND gr.http_status = 200
    LEFT JOIN stg.github_repo gd ON gd.repo_key_requested = dd.repo_key AND gd.http_status = 200)
  INSERT INTO mdm.package_identity AS t (package_key, ecosystem, manifest_names, purl, repo_key_registry, repo_key_depsdev, repo_key_github, repo_key_canonical, repo_match)
  SELECT package_key, ecosystem, names, purl, r_reg, r_dd, COALESCE(gh_reg, gh_dd),
         COALESCE(gh_reg, gh_dd, r_reg, r_dd),
         CASE WHEN r_reg IS NOT NULL AND r_reg = r_dd THEN 'ALL_EQUAL'
              WHEN r_reg IS NOT NULL AND r_dd IS NOT NULL AND COALESCE(gh_reg, r_reg) = COALESCE(gh_dd, r_dd) THEN 'RESOLVED_BY_GITHUB'
              WHEN r_reg IS NOT NULL AND r_dd IS NOT NULL THEN 'CONFLICT'
              WHEN COALESCE(r_reg, r_dd) IS NOT NULL THEN 'SINGLE_SOURCE'
              ELSE 'NONE' END
  FROM x
  ON CONFLICT (package_key) DO UPDATE SET manifest_names = EXCLUDED.manifest_names, repo_key_registry = EXCLUDED.repo_key_registry,
    repo_key_depsdev = EXCLUDED.repo_key_depsdev, repo_key_github = EXCLUDED.repo_key_github, repo_key_canonical = EXCLUDED.repo_key_canonical,
    repo_match = EXCLUDED.repo_match, updated_at = now()
  WHERE t.review_status <> 'MANUAL'
    AND (t.manifest_names, t.repo_key_registry, t.repo_key_depsdev, t.repo_key_github, t.repo_key_canonical, t.repo_match)
        IS DISTINCT FROM (EXCLUDED.manifest_names, EXCLUDED.repo_key_registry, EXCLUDED.repo_key_depsdev, EXCLUDED.repo_key_github, EXCLUDED.repo_key_canonical, EXCLUDED.repo_match);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

CREATE OR REPLACE FUNCTION mdm.refresh_vuln_identity() RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  WITH own_cve AS (                -- smallest CVE among the record's own id and aliases
    SELECT v.vuln_id,
           (SELECT min(a) FROM (SELECT v.vuln_id AS a UNION ALL SELECT alias FROM stg.osv_alias x WHERE x.vuln_id = v.vuln_id) q WHERE a LIKE 'CVE-%') AS cve
    FROM stg.osv_vulnerability v),
  shared AS (                      -- no own CVE: borrow it from another record that lists this id, or shares an alias
    SELECT o.vuln_id, COALESCE(o.cve,
             (SELECT min(o2.cve) FROM stg.osv_alias a1 JOIN stg.osv_alias a2 ON a2.alias = a1.alias JOIN own_cve o2 ON o2.vuln_id = a2.vuln_id
               WHERE a1.vuln_id = o.vuln_id AND o2.cve IS NOT NULL),
             (SELECT min(o3.cve) FROM stg.osv_alias a3 JOIN own_cve o3 ON o3.vuln_id = a3.vuln_id WHERE a3.alias = o.vuln_id AND o3.cve IS NOT NULL)) AS cve,
           o.cve IS NOT NULL AS own
    FROM own_cve o),
  keyed AS (
    SELECT s.vuln_id, COALESCE(s.cve, s.vuln_id) AS vuln_key,
           CASE WHEN s.own THEN 'CVE_ALIAS' WHEN s.cve IS NOT NULL THEN 'SHARED_ALIAS' ELSE 'OWN_ID' END AS key_method,
           v.severity_label AS sev_own
    FROM shared s JOIN stg.osv_vulnerability v USING (vuln_id)),
  best AS (                        -- highest severity known for the same vulnerability key
    SELECT DISTINCT ON (vuln_key) vuln_key, sev_own AS sev, vuln_id AS from_id
    FROM keyed WHERE sev_own IS NOT NULL ORDER BY vuln_key, stg.sev_rank(sev_own) DESC, vuln_id)
  INSERT INTO mdm.vuln_identity AS t (vuln_id, vuln_key, key_method, severity_own, severity_final, severity_from)
  SELECT k.vuln_id, k.vuln_key, k.key_method, k.sev_own, COALESCE(k.sev_own, b.sev),
         CASE WHEN k.sev_own IS NOT NULL THEN 'OWN' WHEN b.sev IS NOT NULL THEN 'ALIAS:' || b.from_id ELSE 'NONE' END
  FROM keyed k LEFT JOIN best b USING (vuln_key)
  ON CONFLICT (vuln_id) DO UPDATE SET vuln_key = EXCLUDED.vuln_key, key_method = EXCLUDED.key_method, severity_own = EXCLUDED.severity_own,
    severity_final = EXCLUDED.severity_final, severity_from = EXCLUDED.severity_from, updated_at = now()
  WHERE (t.vuln_key, t.key_method, t.severity_own, t.severity_final, t.severity_from)
        IS DISTINCT FROM (EXCLUDED.vuln_key, EXCLUDED.key_method, EXCLUDED.severity_own, EXCLUDED.severity_final, EXCLUDED.severity_from);
  GET DIAGNOSTICS n = ROW_COUNT; RETURN n;
END $$;

-- Exposure after alias merge: one row per package version per unique vulnerability (DQ-VUL-01)
CREATE OR REPLACE VIEW stg.v_exposure_unique AS
SELECT e.package_key, e.version_used, vi.vuln_key,
       (array_agg(vi.severity_final ORDER BY stg.sev_rank(vi.severity_final) DESC))[1] AS severity,
       array_agg(e.vuln_id ORDER BY e.vuln_id) AS osv_ids,
       bool_and(ov.withdrawn_utc IS NOT NULL) AS all_withdrawn
FROM stg.osv_exposure e JOIN mdm.vuln_identity vi USING (vuln_id) JOIN stg.osv_vulnerability ov USING (vuln_id)
GROUP BY e.package_key, e.version_used, vi.vuln_key;

-- ================================================================ DATA QUALITY
CREATE OR REPLACE FUNCTION dq.record(p_run text, p_rule text, p_dataset text, p_checked bigint, p_failed bigint) RETURNS void LANGUAGE sql AS $$
  INSERT INTO dq.scorecard (run_id, dataset, rule_id, checked_rows, passed_rows) VALUES (p_run, p_dataset, p_rule, p_checked, p_checked - p_failed)
  ON CONFLICT (run_id, dataset, rule_id) DO UPDATE SET checked_rows = EXCLUDED.checked_rows, passed_rows = EXCLUDED.passed_rows, computed_at = now() $$;

CREATE OR REPLACE FUNCTION dq.quarantine_add(p_run text, p_src text, p_dataset text, p_key text, p_rule text, p_reason text, p_payload jsonb) RETURNS void LANGUAGE sql AS $$
  INSERT INTO dq.quarantine (run_id, source_system, dataset, business_key, rule_id, severity, failure_reason, payload)
  SELECT p_run, p_src, p_dataset, p_key, p_rule, severity, p_reason, p_payload FROM dq.rule_catalog WHERE rule_id = p_rule
  ON CONFLICT (rule_id, business_key, resolution_status) DO NOTHING $$;

-- Runs every ACTIVE row-level rule; returns the number of CRITICAL failures (>0 = Hop failure path)
CREATE OR REPLACE FUNCTION dq.run_checks(p_run text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE c bigint; f bigint; crit int := 0; rec record;
BEGIN
  -- DQ-VER-01 pinned version exists in its registry. A join, not a correlated NOT EXISTS: the release
  -- view aggregates ~200k registry rows and would be recomputed for every lockfile entry.
  SELECT count(*), count(*) FILTER (WHERE r.package_key IS NULL)
    INTO c, f FROM stg.manifest_dependency m
    LEFT JOIN stg.v_registry_release r ON r.package_key = m.package_key AND r.version = m.version_used;
  PERFORM dq.record(p_run, 'DQ-VER-01', 'stg.manifest_dependency', c, f); crit := crit + f;
  FOR rec IN SELECT m.* FROM stg.manifest_dependency m
             LEFT JOIN stg.v_registry_release r ON r.package_key = m.package_key AND r.version = m.version_used
             WHERE f > 0 AND r.package_key IS NULL LOOP
    PERFORM dq.quarantine_add(p_run, 'MANIFEST', 'stg.manifest_dependency', rec.project_id || '|' || rec.package_key || '@' || rec.version_used, 'DQ-VER-01', 'version not found in registry', to_jsonb(rec));
  END LOOP;

  -- DQ-PKG-01 one package_key per normalised name: two spellings of the same package in one manifest
  -- (e.g. Flask_Login and flask-login) would silently collapse, so check the raw manifest
  SELECT count(*), count(*) FILTER (WHERE n > 1) INTO c, f FROM (
    SELECT r.payload->>'project' AS project, stg.package_key(r.payload->>'ecosystem', d.key) AS pk, count(*) AS n
    FROM raw.v_api_response_latest r CROSS JOIN LATERAL jsonb_object_keys(r.payload->'dependencies') d(key)
    WHERE r.source_system = 'MANIFEST' GROUP BY 1, 2) x;
  PERFORM dq.record(p_run, 'DQ-PKG-01', 'stg.manifest_dependency', c, f); crit := crit + f;

  -- DQ-VUL-01 KPIs count vuln_key: the unique view must have one row per key
  SELECT count(*), count(*) - count(DISTINCT (package_key, version_used, vuln_key)) INTO c, f FROM stg.v_exposure_unique;
  PERFORM dq.record(p_run, 'DQ-VUL-01', 'mdm.vuln_identity', c, f); crit := crit + f;

  -- DQ-VUL-02 severity known after alias fill (only for vulnerabilities that expose a pinned version)
  SELECT count(DISTINCT vi.vuln_id), count(DISTINCT vi.vuln_id) FILTER (WHERE vi.severity_final IS NULL)
    INTO c, f FROM mdm.vuln_identity vi JOIN stg.osv_exposure e USING (vuln_id);
  PERFORM dq.record(p_run, 'DQ-VUL-02', 'mdm.vuln_identity', c, f);
  FOR rec IN SELECT DISTINCT vi.* FROM mdm.vuln_identity vi JOIN stg.osv_exposure e USING (vuln_id) WHERE vi.severity_final IS NULL LOOP
    PERFORM dq.quarantine_add(p_run, 'OSV', 'mdm.vuln_identity', rec.vuln_id, 'DQ-VUL-02', 'no severity on the record or any alias', to_jsonb(rec));
  END LOOP;

  -- DQ-VUL-03 withdrawn advisories excluded
  SELECT count(*), count(*) FILTER (WHERE ov.withdrawn_utc IS NOT NULL) INTO c, f
  FROM stg.osv_exposure e JOIN stg.osv_vulnerability ov USING (vuln_id);
  PERFORM dq.record(p_run, 'DQ-VUL-03', 'stg.osv_vulnerability', c, f);

  -- DQ-REPO-01 canonical repository resolves on GitHub
  SELECT count(*) FILTER (WHERE repo_key_canonical IS NOT NULL),
         count(*) FILTER (WHERE repo_key_canonical IS NOT NULL AND repo_key_github IS NULL)
    INTO c, f FROM mdm.package_identity;
  PERFORM dq.record(p_run, 'DQ-REPO-01', 'mdm.package_identity', c, f);
  FOR rec IN SELECT * FROM mdm.package_identity WHERE repo_key_canonical IS NOT NULL AND repo_key_github IS NULL LOOP
    PERFORM dq.quarantine_add(p_run, 'GITHUB', 'mdm.package_identity', rec.package_key, 'DQ-REPO-01',
      'repository not confirmed on GitHub (registry=' || COALESCE(rec.repo_key_registry, '-') || ', deps.dev=' || COALESCE(rec.repo_key_depsdev, '-') || ')', to_jsonb(rec));
  END LOOP;

  -- DQ-REL-01 pinned release has a timestamp
  SELECT count(*), count(*) FILTER (WHERE r.released_at_utc IS NULL) INTO c, f
  FROM stg.manifest_dependency m JOIN stg.v_registry_release r ON r.package_key = m.package_key AND r.version = m.version_used;
  PERFORM dq.record(p_run, 'DQ-REL-01', 'stg.v_registry_release', c, f);

  -- DQ-LIC-01 licence present (PyPI classifier fallback)
  SELECT count(*), count(*) FILTER (WHERE lic IS NULL) INTO c, f FROM (
    SELECT COALESCE(license_expression, license, license_classifier) AS lic FROM stg.pypi_package
    UNION ALL SELECT license FROM stg.npm_package
    UNION ALL SELECT (SELECT license FROM stg.packagist_version v WHERE v.package_key = p.package_key AND is_stable ORDER BY released_at_utc DESC NULLS LAST LIMIT 1)
              FROM (SELECT DISTINCT package_key FROM stg.packagist_version) p) l;
  PERFORM dq.record(p_run, 'DQ-LIC-01', 'registry packages', c, f);

  -- DQ-MAN-01 lockfile entries that resolve to a registry version
  SELECT count(*), count(*) FILTER (WHERE NOT resolvable) INTO c, f FROM stg.manifest_entries();
  PERFORM dq.record(p_run, 'DQ-MAN-01', 'stg.manifest_entries()', c, f);

  -- DQ-MAN-02 every active application with a lockfile in raw has staged dependencies (unparseable file = CRITICAL)
  SELECT count(*), count(*) FILTER (WHERE NOT EXISTS (SELECT 1 FROM stg.manifest_dependency m WHERE m.project_id = l.app_id))
    INTO c, f
  FROM (SELECT DISTINCT app_id FROM stg.v_manifest_file
        WHERE file_name IN ('g1-sample', 'package-lock.json', 'pipfile.lock', 'composer.lock', 'bun.lock')) l;
  PERFORM dq.record(p_run, 'DQ-MAN-02', 'raw.api_response (MANIFEST)', c, f); crit := crit + f;

  -- DQ-KEV-01 well-formed CVE id in the KEV catalog
  SELECT count(*), count(*) FILTER (WHERE cve_id !~ '^CVE-\d{4}-\d{4,}$') INTO c, f FROM stg.kev_vulnerability;
  PERFORM dq.record(p_run, 'DQ-KEV-01', 'stg.kev_vulnerability', c, f);
  FOR rec IN SELECT * FROM stg.kev_vulnerability WHERE cve_id !~ '^CVE-\d{4}-\d{4,}$' LOOP
    PERFORM dq.quarantine_add(p_run, 'KEV', 'stg.kev_vulnerability', rec.cve_id, 'DQ-KEV-01', 'malformed CVE id', to_jsonb(rec));
  END LOOP;

  -- DQ-EPSS-01 score and percentile within [0, 1]
  SELECT count(*), count(*) FILTER (WHERE epss IS NULL OR epss NOT BETWEEN 0 AND 1 OR percentile IS NULL OR percentile NOT BETWEEN 0 AND 1)
    INTO c, f FROM stg.epss_score;
  PERFORM dq.record(p_run, 'DQ-EPSS-01', 'stg.epss_score', c, f);
  FOR rec IN SELECT * FROM stg.epss_score
             WHERE epss IS NULL OR epss NOT BETWEEN 0 AND 1 OR percentile IS NULL OR percentile NOT BETWEEN 0 AND 1 LOOP
    PERFORM dq.quarantine_add(p_run, 'EPSS', 'stg.epss_score', rec.cve_id, 'DQ-EPSS-01',
      'epss=' || COALESCE(rec.epss_raw, 'null') || ' percentile=' || COALESCE(rec.percentile_raw, 'null'), to_jsonb(rec));
  END LOOP;

  RETURN crit;
END $$;

-- Gate for wf_04: called after dq.run_checks committed its evidence.
-- reads the scorecard, so it also works when the check and the gate are separate statements.
CREATE OR REPLACE FUNCTION dq.assert_gate(p_run text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE msg text;
BEGIN
  SELECT string_agg(s.rule_id || ': ' || (s.checked_rows - s.passed_rows) || ' of ' || s.checked_rows || ' failed', '; ' ORDER BY s.rule_id) INTO msg
  FROM dq.scorecard s JOIN dq.rule_catalog r USING (rule_id)
  WHERE s.run_id = p_run AND r.severity = 'CRITICAL' AND r.status = 'ACTIVE' AND s.passed_rows < s.checked_rows;
  IF msg IS NOT NULL THEN RAISE EXCEPTION 'DQ quality gate failed (%): %', p_run, msg; END IF;
END $$;

-- ================================================================ RECONCILIATION
CREATE OR REPLACE FUNCTION ops.reconcile(p_run text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n_bad int;
BEGIN
  -- Re-running the same run_id replaces its results instead of stacking duplicates
  DELETE FROM ops.reconciliation WHERE run_id = p_run;
  -- REC-ADV-01: advisory ids per pinned package version, deps.dev vs OSV (set comparison)
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-ADV-01', m.package_key || '@' || m.version_used,
         (SELECT count(*) FROM stg.depsdev_version_advisory d WHERE d.package_key = m.package_key AND d.version = m.version_used),
         (SELECT count(*) FROM stg.osv_exposure e WHERE e.package_key = m.package_key AND e.version_used = m.version_used),
         CASE WHEN m.ecosystem = 'Packagist' THEN 'EXCEPTION'
              WHEN NOT EXISTS (SELECT 1 FROM stg.depsdev_version v WHERE v.package_key = m.package_key AND v.version = m.version_used) THEN 'EXCEPTION'
              WHEN NOT EXISTS (SELECT advisory_id FROM stg.depsdev_version_advisory d WHERE d.package_key = m.package_key AND d.version = m.version_used
                               EXCEPT SELECT vuln_id FROM stg.osv_exposure e WHERE e.package_key = m.package_key AND e.version_used = m.version_used)
               AND NOT EXISTS (SELECT vuln_id FROM stg.osv_exposure e WHERE e.package_key = m.package_key AND e.version_used = m.version_used
                               EXCEPT SELECT advisory_id FROM stg.depsdev_version_advisory d WHERE d.package_key = m.package_key AND d.version = m.version_used)
              THEN 'PASS' ELSE 'FAIL' END,
         CASE WHEN m.ecosystem = 'Packagist' THEN 'deps.dev does not cover Packagist'
              ELSE 'only in deps.dev: ' || (SELECT count(*) FROM (SELECT advisory_id FROM stg.depsdev_version_advisory d WHERE d.package_key = m.package_key AND d.version = m.version_used
                                                                  EXCEPT SELECT vuln_id FROM stg.osv_exposure e WHERE e.package_key = m.package_key AND e.version_used = m.version_used) z)
                || '; only in OSV: ' || (SELECT count(*) FROM (SELECT vuln_id FROM stg.osv_exposure e WHERE e.package_key = m.package_key AND e.version_used = m.version_used
                                                               EXCEPT SELECT advisory_id FROM stg.depsdev_version_advisory d WHERE d.package_key = m.package_key AND d.version = m.version_used) z) END
  FROM (SELECT DISTINCT package_key, version_used, ecosystem FROM stg.manifest_dependency) m;

  -- REC-VUL-01: alias merge (raw OSV ids vs unique vulnerability keys) - informational, must not increase
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-VUL-01', 'all pinned versions', count(*), count(DISTINCT (package_key, version_used, vuln_key)),
         CASE WHEN count(DISTINCT (package_key, version_used, vuln_key)) <= count(*) THEN 'PASS' ELSE 'FAIL' END,
         'expected = OSV exposure rows, actual = unique vulnerabilities after alias merge'
  FROM stg.osv_exposure e JOIN mdm.vuln_identity vi USING (vuln_id);

  -- REC-REL-01: publish date of the pinned version, deps.dev vs registry (same UTC day)
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-REL-01', d.package_key || '@' || d.version, extract(epoch FROM d.published_at_utc)::bigint, extract(epoch FROM r.released_at_utc)::bigint,
         CASE WHEN r.released_at_utc IS NULL THEN 'EXCEPTION' WHEN d.published_at_utc::date = r.released_at_utc::date THEN 'PASS' ELSE 'FAIL' END,
         'deps.dev ' || d.published_at_utc || ' vs registry ' || COALESCE(r.released_at_utc::text, 'none')
  FROM stg.depsdev_version d LEFT JOIN stg.v_registry_release r ON r.package_key = d.package_key AND r.version = d.version;

  -- REC-EPSS-01: coverage of the CVEs behind the exposures (informational; EPSS skips reserved/rejected CVEs)
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-EPSS-01', 'CVEs of exposed vulnerabilities', count(*), count(s.cve_id),
         CASE WHEN count(*) = count(s.cve_id) THEN 'PASS' ELSE 'EXCEPTION' END,
         'not scored: ' || COALESCE(string_agg(c.cve, ', ' ORDER BY c.cve) FILTER (WHERE s.cve_id IS NULL), 'none')
  FROM (SELECT DISTINCT x.cve FROM stg.osv_exposure e
        CROSS JOIN LATERAL (SELECT e.vuln_id UNION SELECT a.alias FROM stg.osv_alias a WHERE a.vuln_id = e.vuln_id) x(cve)
        WHERE x.cve LIKE 'CVE-%') c
  LEFT JOIN stg.epss_score s ON s.cve_id = c.cve
  HAVING EXISTS (SELECT 1 FROM stg.epss_score);

  SELECT count(*) INTO n_bad FROM ops.reconciliation WHERE run_id = p_run AND status = 'FAIL';
  RETURN n_bad;
END $$;

-- ================================================================ WORKBOOK EXPORT VIEWS
CREATE OR REPLACE VIEW dq.v_wb_dq_results AS
SELECT s.run_id AS "Run_ID", s.rule_id AS "Rule_ID", s.dataset AS "Dataset", s.checked_rows AS "Rows_Checked",
       s.checked_rows - s.passed_rows AS "Rows_Failed", s.passed_rows AS "Rows_Passed",
       round(s.passed_rows::numeric / NULLIF(s.checked_rows, 0), 4) AS "Pass_Rate", r.pass_target AS "Pass_Target",
       CASE WHEN s.checked_rows = 0 THEN 'REVIEW' WHEN s.passed_rows::numeric / s.checked_rows >= r.pass_target THEN 'PASS' ELSE 'REVIEW' END AS "Rule_Result",
       s.computed_at AS "Measured_At"
FROM dq.scorecard s JOIN dq.rule_catalog r USING (rule_id)
ORDER BY s.computed_at, s.rule_id;

CREATE OR REPLACE VIEW ops.v_wb_reconciliation AS
SELECT run_id AS "Run_ID", check_id AS "Dataset",
       COALESCE(sum(expected) FILTER (WHERE status <> 'EXCEPTION' AND check_id <> 'REC-REL-01'), 0) AS "Source_Rows",
       COALESCE(sum(actual)   FILTER (WHERE status <> 'EXCEPTION' AND check_id <> 'REC-REL-01'), 0) AS "Target_Rows",
       NULL::numeric AS "Source_Metric", NULL::numeric AS "Target_Metric",
       count(*) FILTER (WHERE status = 'PASS') || ' PASS, ' || count(*) FILTER (WHERE status = 'FAIL') || ' FAIL, '
         || count(*) FILTER (WHERE status = 'EXCEPTION') || ' EXCEPTION of ' || count(*) || ' scopes' AS "Interpretation"
FROM ops.reconciliation GROUP BY run_id, check_id ORDER BY min(checked_at), check_id;

CREATE OR REPLACE VIEW ops.v_wb_operations AS
SELECT COALESCE(run_ref, run_id::text) AS "Run_ID", pipeline_name AS "Hop_Workflow", started_at AS "Started_At",
       completed_at AS "Ended_At", status AS "Run_Status", rows_processed AS "Rows_In", NULL::bigint AS "Rows_Out",
       rows_rejected AS "Rows_Rejected"
FROM ops.pipeline_runs WHERE pipeline_name <> 'seed-demo' ORDER BY started_at;
