-- =====================================================================
-- Dependency Risk Mart - 06: support objects for the Hop ingestion workflow (G3)
-- Used by workspace/hop-project/workflows/wf_01_api_to_raw.hwf
--        + workspace/hop-project/pipelines/pl_01_api_to_raw_rest.hpl
--
-- Flow for one run (RUN_ID from Airflow, SOURCE_SYSTEM e.g. 'PYPI' or 'PYPI;NPM'):
--   1. ops.v_ingest_request      what to fetch (from the manifests in raw + ops.endpoint_registry)
--   2. Hop REST client           calls the API, throttled per endpoint_registry.min_interval_s
--   3. ops.ingest_landing        Hop writes every response here as text (also 404/500)
--   4. ops.publish_landing()     valid 200 JSON -> raw.api_response (dedup by SHA-256),
--                                every request -> ops.load_log, one row -> ops.pipeline_runs
--   5. ops.assert_ingest_ok()    raises if a request FAILED, so Airflow retries the task;
--                                the retry fetches only what did not succeed in this RUN_ID.
--
-- Runs automatically only on an empty PostgreSQL volume. With an existing volume run it once:
--   docker compose exec -T postgres psql -U labuser -d labdata -f /docker-entrypoint-initdb.d/06-dep-ingest.sql
-- Idempotent: safe to run again.
-- Prepared with AI assistance (Claude); reviewed and owned by the group.
-- =====================================================================

-- Transient landing area: Hop cannot hash/parse JSONB itself, PostgreSQL can.
CREATE TABLE IF NOT EXISTS ops.ingest_landing (
  landing_id     bigserial   PRIMARY KEY,
  run_id         text        NOT NULL,
  source_system  text        NOT NULL,
  endpoint       text        NOT NULL,
  request_key    text        NOT NULL,
  request_url    text        NOT NULL,
  http_status    integer,
  response_ms    bigint,
  response_text  text,
  fetched_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ix_ingest_landing_run ON ops.ingest_landing (run_id, source_system);
-- POST requests (OSV querybatch): the body is kept so raw.request_body shows exactly what was asked
ALTER TABLE ops.ingest_landing ADD COLUMN IF NOT EXISTS request_body text;
-- Response headers (GitHub: x-ratelimit-remaining, retry-after); never request headers (token)
ALTER TABLE ops.ingest_landing ADD COLUMN IF NOT EXISTS response_headers text;

-- Fill {placeholders} of an endpoint_registry.url_template from a JSON object
CREATE OR REPLACE FUNCTION ops.fill_template(tmpl text, p jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE k text; v text;
BEGIN
  FOR k, v IN SELECT * FROM jsonb_each_text(p) LOOP
    tmpl := replace(tmpl, '{' || k || '}', v);
  END LOOP;
  RETURN tmpl;
END $$;

-- Percent-encode one path segment (npm scopes '@a/b', deps.dev project ids 'github.com/a/b')
CREATE OR REPLACE FUNCTION ops.url_segment(t text) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT replace(replace(replace(t, '%', '%25'), '/', '%2F'), '@', '%40') $$;

-- Requests the GET ingestion should make, one row per API call.
-- URL path = ops.endpoint_registry.url_template without its ${..._BASE_URL} prefix (Hop adds it).
-- pl_01_api_to_raw_rest.hpl reads every source except GITHUB; GITHUB rows are read only by
-- pl_01_api_to_raw_github.hpl, the one pipeline allowed to send the token header.
-- OSV querybatch is a POST: pl_01_api_to_raw_osv_querybatch.hpl.
DROP VIEW IF EXISTS ops.v_ingest_request;
CREATE VIEW ops.v_ingest_request AS
WITH dep AS (            -- every registry dependency of the active applications (stg.manifest_entries parses the lockfiles in raw)
  SELECT DISTINCT ecosystem, package_name AS name, version_used AS version
  FROM stg.manifest_entries() WHERE resolvable
), req AS (
  -- SRC-01 lockfiles of the public applications, at the commit pinned in ops.app_inventory
  SELECT 'MANIFEST' AS source_system, 'lockfile' AS endpoint, a.app_id || '/' || x.path AS request_key,
         jsonb_build_object('owner', split_part(a.repo, '/', 1), 'repo', split_part(a.repo, '/', 2), 'ref', a.ref, 'path', x.path) AS p
  FROM ops.app_inventory a CROSS JOIN LATERAL (VALUES (a.lockfile_path), (a.manifest_path)) x(path)
  WHERE a.active AND a.source_kind = 'GITHUB' AND x.path IS NOT NULL
  UNION
  -- SRC-02 PyPI: PEP 503 name (Flask_Login -> flask-login)
  SELECT 'PYPI', 'package', stg.norm_pypi(name),
         jsonb_build_object('name', stg.norm_pypi(name)) AS p
  FROM dep WHERE ecosystem = 'PyPI'
  UNION
  -- SRC-02 npm: scoped names are encoded (@types/node -> @types%2Fnode)
  SELECT 'NPM', 'package', lower(name), jsonb_build_object('name_urlencoded', ops.url_segment(lower(name)))
  FROM dep WHERE ecosystem = 'npm'
  UNION
  -- SRC-02 Packagist: vendor/package
  SELECT 'PACKAGIST', 'package', lower(name),
         jsonb_build_object('vendor', split_part(lower(name), '/', 1), 'package', split_part(lower(name), '/', 2))
  FROM dep WHERE ecosystem = 'Packagist'
  UNION
  -- SRC-04 deps.dev version (no Packagist coverage): key system/name/version, as in the sample
  SELECT 'DEPSDEV', 'version', lower(s.sys) || '/' || s.nm || '/' || d.version,
         jsonb_build_object('system', lower(s.sys), 'name', ops.url_segment(s.nm), 'version', d.version)
  FROM dep d
  CROSS JOIN LATERAL (SELECT CASE d.ecosystem WHEN 'PyPI' THEN 'PYPI' WHEN 'npm' THEN 'NPM' END AS sys,
                             CASE d.ecosystem WHEN 'PyPI' THEN stg.norm_pypi(d.name) ELSE lower(d.name) END AS nm) s
  WHERE s.sys IS NOT NULL
  UNION
  -- SRC-04 deps.dev project: source repositories named in the deps.dev versions already in raw
  SELECT 'DEPSDEV', 'project', rp#>>'{projectKey,id}',
         jsonb_build_object('project_id_urlencoded', ops.url_segment(rp#>>'{projectKey,id}'))
  FROM raw.v_api_response_latest r
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'relatedProjects', '[]')) rp
  WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'version' AND rp->>'relationType' = 'SOURCE_REPO'
  UNION
  -- SRC-03 OSV details: ids returned by the latest querybatch responses whose "modified" is newer than
  -- the copy already in raw (watermark), so unchanged advisories are not fetched again
  SELECT 'OSV', 'vuln', v->>'id', jsonb_build_object('id', v->>'id')
  FROM raw.v_api_response_latest q
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(q.payload->'results', '[]')) res
  CROSS JOIN LATERAL jsonb_array_elements(COALESCE(res->'vulns', '[]')) v
  WHERE q.source_system = 'OSV' AND q.endpoint = 'querybatch'
    AND NOT EXISTS (SELECT 1 FROM raw.v_api_response_latest o
                    WHERE o.source_system = 'OSV' AND o.endpoint = 'vuln' AND o.request_key = v->>'id'
                      AND (o.payload->>'modified')::timestamptz >= (v->>'modified')::timestamptz)
  UNION
  -- SRC-05 GitHub: every candidate repository (ADR-04). Registry URL and deps.dev SOURCE_REPO are
  -- both requested when they differ, so the crosswalk can label RESOLVED_BY_GITHUB / CONFLICT.
  SELECT 'GITHUB', 'repo', g.repo, jsonb_build_object('owner', split_part(g.repo, '/', 1), 'repo', split_part(g.repo, '/', 2))
  FROM (
    SELECT (SELECT stg.norm_repo(u)                                    -- PyPI: same rule as stg.refresh_pypi
              FROM (SELECT value AS u FROM jsonb_each_text(CASE jsonb_typeof(r.payload#>'{info,project_urls}')    -- "project_urls": null exists (jsonify)
                                                     WHEN 'object' THEN r.payload#>'{info,project_urls}' ELSE '{}' END)
                    UNION ALL SELECT r.payload#>>'{info,home_page}') x
             WHERE stg.norm_repo(u) IS NOT NULL LIMIT 1) AS repo
    FROM raw.v_api_response_latest r WHERE r.source_system = 'PYPI'
    UNION
    SELECT stg.norm_repo(COALESCE(r.payload#>>'{repository,url}',      -- npm: same rule as stg.refresh_npm
                                  CASE jsonb_typeof(r.payload->'repository') WHEN 'string' THEN r.payload->>'repository' END))
    FROM raw.v_api_response_latest r WHERE r.source_system = 'NPM'
    UNION
    SELECT stg.norm_repo(v#>>'{source,url}')                           -- Packagist: source URL of the versions
    FROM raw.v_api_response_latest r
    CROSS JOIN LATERAL jsonb_each(r.payload->'packages') pk
    CROSS JOIN LATERAL jsonb_array_elements(pk.value) v
    WHERE r.source_system = 'PACKAGIST'
    UNION
    SELECT stg.norm_repo('https://' || (rp#>>'{projectKey,id}'))      -- deps.dev SOURCE_REPO
    FROM raw.v_api_response_latest r
    CROSS JOIN LATERAL jsonb_array_elements(COALESCE(r.payload->'relatedProjects', '[]')) rp
    WHERE r.source_system = 'DEPSDEV' AND r.endpoint = 'version' AND rp->>'relationType' = 'SOURCE_REPO'
  ) g
  WHERE g.repo ~ '^[a-z0-9_.-]+/[a-z0-9_.-]+$'
  UNION
  -- SRC-06 KEV: the whole catalog, one request per run
  SELECT 'KEV', 'catalog', 'catalog', '{}'::jsonb
  UNION
  -- SRC-07 EPSS: CVEs named by the OSV advisories in raw (own id or alias), 80 per call so the
  -- cve parameter stays below its 2000-character limit; key = first..last CVE of the batch
  SELECT 'EPSS', 'scores', min(cve) || '..' || max(cve), jsonb_build_object('cves', string_agg(cve, ',' ORDER BY cve))
  FROM (SELECT cve, (row_number() OVER (ORDER BY cve) - 1) / 80 AS batch
        FROM (SELECT DISTINCT c AS cve
              FROM raw.v_api_response_latest o
              CROSS JOIN LATERAL (SELECT o.payload->>'id' UNION ALL SELECT jsonb_array_elements_text(COALESCE(o.payload->'aliases', '[]'))) x(c)
              WHERE o.source_system = 'OSV' AND o.endpoint = 'vuln' AND c ~ '^CVE-\d{4}-\d{4,}$') cves) b
  GROUP BY batch
)
SELECT r.source_system, r.endpoint, r.request_key,
       ops.fill_template(regexp_replace(e.url_template, '^\$\{[A-Z_]+\}', ''), r.p) AS url_path,
       ceil(e.min_interval_s * 1000)::int AS delay_ms
FROM req r
JOIN ops.endpoint_registry e USING (source_system, endpoint)
WHERE e.active;

-- Bodies of the OSV querybatch POSTs: every dependency with its exact version, 1,000 queries per call
-- (OSV limit). Results come back in the order of "queries" (stg.refresh_osv relies on it), so the order is fixed.
DROP VIEW IF EXISTS ops.v_osv_querybatch_body;
CREATE VIEW ops.v_osv_querybatch_body AS
SELECT 'manifest-batch-' || lpad((batch + 1)::text, 2, '0') AS batch_key,
       jsonb_build_object('queries', jsonb_agg(
         jsonb_build_object('package', jsonb_build_object('name', name, 'ecosystem', ecosystem), 'version', version)
         ORDER BY ecosystem, name, version)) AS body,
       count(*) AS queries
FROM (SELECT ecosystem, name, version, (row_number() OVER (ORDER BY ecosystem, name, version) - 1) / 1000 AS batch
      FROM (SELECT DISTINCT ecosystem, package_name AS name, regexp_replace(version_used, '^v(?=\d)', '') AS version
            FROM stg.manifest_entries() WHERE resolvable) d) x
GROUP BY batch;

-- NULL instead of an error when an API returns something that is not JSON (HTML error page, etc.)
CREATE OR REPLACE FUNCTION ops.try_jsonb(t text) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN t::jsonb;
EXCEPTION WHEN others THEN
  RETURN NULL;
END $$;

-- Move one run's landing rows into raw + load log. p_sources is 'PYPI' or 'PYPI;NPM;PACKAGIST'.
CREATE OR REPLACE FUNCTION ops.publish_landing(p_run_id text, p_sources text)
RETURNS TABLE (requests bigint, new_raw_rows bigint, unchanged bigint, not_found bigint, failed bigint)
LANGUAGE plpgsql AS $$
DECLARE
  v_src text[] := string_to_array(p_sources, ';');
BEGIN
  CREATE TEMP TABLE _land ON COMMIT DROP AS
  SELECT l.*, j.payload,
         CASE WHEN j.payload IS NOT NULL THEN encode(sha256(convert_to(j.payload::text, 'UTF8')), 'hex') END AS sha,
         CASE WHEN l.http_status = 200 AND j.payload IS NOT NULL THEN 'SUCCESS'
              WHEN l.http_status = 404 THEN 'NOT_FOUND'
              ELSE 'FAILED' END AS status
  FROM ops.ingest_landing l
  CROSS JOIN LATERAL (SELECT CASE WHEN l.http_status <> 200 THEN NULL
                                   WHEN l.source_system = 'MANIFEST' AND ops.try_jsonb(l.response_text) IS NULL
                                     THEN jsonb_build_object('raw_text', l.response_text)   -- bun.lock, Pipfile: text kept as received
                                   ELSE ops.try_jsonb(l.response_text) END AS payload) j
  WHERE l.run_id = p_run_id AND l.source_system = ANY (v_src);

  -- raw is append-only; an identical payload (same SHA-256) is not stored twice
  CREATE TEMP TABLE _ins ON COMMIT DROP AS
  WITH ins AS (
    INSERT INTO raw.api_response (run_id, source_system, endpoint, request_key, request_url, request_body,
                                  http_status, fetched_at, payload, payload_sha256)
    SELECT run_id, source_system, endpoint, request_key, request_url, ops.try_jsonb(request_body),
           http_status, fetched_at, payload, sha
    FROM _land WHERE status = 'SUCCESS'
    ON CONFLICT (source_system, endpoint, request_key, payload_sha256) DO NOTHING
    RETURNING response_id, source_system, endpoint, request_key
  ) SELECT * FROM ins;

  INSERT INTO ops.load_log AS t (source_system, endpoint, request_key, status, last_response_id,
                                 last_run_id, last_success_at, message)
  SELECT l.source_system, l.endpoint, l.request_key, l.status, i.response_id, p_run_id,
         CASE WHEN l.status = 'SUCCESS' THEN l.fetched_at END,
         CASE WHEN l.status = 'SUCCESS' AND i.response_id IS NULL THEN 'unchanged payload'
              WHEN l.status = 'SUCCESS' THEN 'new payload'
              WHEN l.http_status = 200 THEN 'HTTP 200 but body is not JSON'
              ELSE 'HTTP ' || COALESCE(l.http_status::text, 'no response')
                   -- GitHub 403/429: keep the rate-limit facts so the retry can be judged
                   || COALESCE(' ratelimit-remaining=' || substring(l.response_headers FROM '(?i)x-ratelimit-remaining[^0-9]{1,8}([0-9]+)'), '')
                   || COALESCE(' retry-after=' || substring(l.response_headers FROM '(?i)retry-after[^0-9]{1,8}([0-9]+)'), '') END
  FROM _land l
  LEFT JOIN _ins i USING (source_system, endpoint, request_key)
  ON CONFLICT (source_system, endpoint, request_key) DO UPDATE SET
    status           = EXCLUDED.status,
    last_response_id = COALESCE(EXCLUDED.last_response_id, t.last_response_id),
    last_run_id      = EXCLUDED.last_run_id,
    last_success_at  = COALESCE(EXCLUDED.last_success_at, t.last_success_at),
    attempts         = t.attempts + 1,
    message          = EXCLUDED.message;

  SELECT count(*),
         (SELECT count(*) FROM _ins),
         count(*) FILTER (WHERE status = 'SUCCESS') - (SELECT count(*) FROM _ins),
         count(*) FILTER (WHERE status = 'NOT_FOUND'),
         count(*) FILTER (WHERE status = 'FAILED')
    INTO requests, new_raw_rows, unchanged, not_found, failed
  FROM _land;

  INSERT INTO ops.pipeline_runs (pipeline_name, status, completed_at, rows_processed, message, run_ref, source_system)
  VALUES ('wf_01_api_to_raw', CASE WHEN failed > 0 THEN 'PARTIAL' ELSE 'SUCCESS' END, now(), new_raw_rows,
          format('%s requests: %s new, %s unchanged, %s not found, %s failed',
                 requests, new_raw_rows, unchanged, not_found, failed),
          p_run_id, p_sources);

  DELETE FROM ops.ingest_landing WHERE run_id = p_run_id AND source_system = ANY (v_src);
  RETURN NEXT;
END $$;

-- Local lockfiles (private applications): Hop lands file name and content here, then
-- ops.stage_manifest_files() turns each file into a landing row like an API response.
CREATE TABLE IF NOT EXISTS ops.file_landing (
  run_id text NOT NULL, filename text NOT NULL, content text, landed_at timestamptz NOT NULL DEFAULT now());

CREATE OR REPLACE FUNCTION ops.stage_manifest_files(p_run_id text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  -- The request key is <app folder>/<file>; an unsupported file or folder name lands as HTTP 422 = FAILED
  INSERT INTO ops.ingest_landing (run_id, source_system, endpoint, request_key, request_url, http_status, response_text)
  SELECT p_run_id, 'MANIFEST', 'file', rel, 'file://manifests/' || rel,
         CASE WHEN rel ~ '^[a-z0-9][a-z0-9-]*/(bun\.lock|package-lock\.json|pipfile(\.lock)?|composer\.(lock|json))$'
                   AND content IS NOT NULL THEN 200 ELSE 422 END,
         content
  FROM (SELECT lower(substring(replace(filename, '\', '/') FROM '([^/]+/[^/]+)$')) AS rel, content
        FROM ops.file_landing WHERE run_id = p_run_id) f;
  GET DIAGNOSTICS n = ROW_COUNT;
  DELETE FROM ops.file_landing WHERE run_id = p_run_id;
  RETURN n;
END $$;

-- Fails the Hop workflow (and so the Airflow task) when a request of this run failed.
-- NOT_FOUND is not a failure: it is recorded and handled by DQ (e.g. DQ-REPO-01).
CREATE OR REPLACE FUNCTION ops.assert_ingest_ok(p_run_id text, p_sources text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  n bigint;
BEGIN
  SELECT count(*) INTO n FROM ops.load_log
  WHERE last_run_id = p_run_id AND source_system = ANY (string_to_array(p_sources, ';')) AND status = 'FAILED';
  IF n > 0 THEN
    RAISE EXCEPTION 'Ingestion % (%): % request(s) FAILED, see ops.load_log', p_run_id, p_sources, n;
  END IF;
  RETURN 'OK';
END $$;

GRANT SELECT, INSERT, DELETE ON ops.ingest_landing, ops.file_landing TO dep_loader;
GRANT USAGE ON SEQUENCE ops.ingest_landing_landing_id_seq TO dep_loader;
GRANT SELECT ON ops.v_ingest_request TO dep_loader;
GRANT SELECT ON raw.v_api_response_latest TO dep_loader;
