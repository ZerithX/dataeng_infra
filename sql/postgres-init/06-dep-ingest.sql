-- =====================================================================
-- Dependency Risk Mart - 06: support objects for the Hop ingestion workflow (G3)
-- Used by workspace/hop-project/workflows/wf_dep_ingest.hwf
--        + workspace/hop-project/pipelines/pl_dep_ingest_rest.hpl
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

-- Requests the ingestion should make. URL path comes from ops.endpoint_registry.url_template
-- with the ${..._BASE_URL} prefix removed; Hop adds the base URL from the environment.
-- Add NPM / PACKAGIST / DEPSDEV / GITHUB as extra UNION ALL branches in "req".
CREATE OR REPLACE VIEW ops.v_ingest_request AS
WITH dep AS (
  SELECT DISTINCT m.payload->>'ecosystem' AS ecosystem, d.key AS name
  FROM raw.v_api_response_latest m
  CROSS JOIN LATERAL jsonb_each_text(m.payload->'dependencies') d
  WHERE m.source_system = 'MANIFEST'
), req AS (
  SELECT DISTINCT 'PYPI'::text AS source_system, 'package'::text AS endpoint,
         stg.norm_pypi(name) AS request_key,            -- PEP 503: Flask_Login -> flask-login
         stg.norm_pypi(name) AS name_in_url
  FROM dep WHERE ecosystem = 'PyPI'
)
SELECT r.source_system, r.endpoint, r.request_key,
       replace(regexp_replace(e.url_template, '^\$\{[A-Z_]+\}', ''), '{name}', r.name_in_url) AS url_path,
       ceil(e.min_interval_s * 1000)::int AS delay_ms
FROM req r
JOIN ops.endpoint_registry e USING (source_system, endpoint)
WHERE e.active;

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
  CROSS JOIN LATERAL (SELECT CASE WHEN l.http_status = 200 THEN ops.try_jsonb(l.response_text) END AS payload) j
  WHERE l.run_id = p_run_id AND l.source_system = ANY (v_src);

  -- raw is append-only; an identical payload (same SHA-256) is not stored twice
  CREATE TEMP TABLE _ins ON COMMIT DROP AS
  WITH ins AS (
    INSERT INTO raw.api_response (run_id, source_system, endpoint, request_key, request_url,
                                  http_status, fetched_at, payload, payload_sha256)
    SELECT run_id, source_system, endpoint, request_key, request_url, http_status, fetched_at, payload, sha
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
              ELSE 'HTTP ' || COALESCE(l.http_status::text, 'no response') END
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
  VALUES ('wf_dep_ingest', CASE WHEN failed > 0 THEN 'PARTIAL' ELSE 'SUCCESS' END, now(), new_raw_rows,
          format('%s requests: %s new, %s unchanged, %s not found, %s failed',
                 requests, new_raw_rows, unchanged, not_found, failed),
          p_run_id, p_sources);

  DELETE FROM ops.ingest_landing WHERE run_id = p_run_id AND source_system = ANY (v_src);
  RETURN NEXT;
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

GRANT SELECT, INSERT, DELETE ON ops.ingest_landing TO dep_loader;
GRANT USAGE ON SEQUENCE ops.ingest_landing_landing_id_seq TO dep_loader;
GRANT SELECT ON ops.v_ingest_request TO dep_loader;
GRANT SELECT ON raw.v_api_response_latest TO dep_loader;
