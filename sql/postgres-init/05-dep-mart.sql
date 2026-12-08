-- =====================================================================
-- Dependency Risk Mart - 05: star schema DDL + access roles (designed at G2, loaded at G5 by wf_05)
-- Grain is declared on every fact before its dimensions and measures.
-- Additivity: unique_vulns and libyears are SEMI-ADDITIVE (sum over dependencies within one
-- snapshot date, never across dates); days, scores and patch_lag_days are NON-ADDITIVE
-- (avg / median / max). Unique vulnerabilities per application are counted DISTINCT.
-- Prepared with AI assistance (Claude); reviewed and owned by the group.
-- =====================================================================

-- ------------------------------------------------------------ DIMENSIONS
CREATE TABLE IF NOT EXISTS mart.dim_date (
  date_sk int PRIMARY KEY, full_date date NOT NULL UNIQUE, year int, month int, iso_week int, day_of_week int);

CREATE TABLE IF NOT EXISTS mart.dim_project (                 -- the consumer's applications
  project_sk serial PRIMARY KEY, project_bk text NOT NULL UNIQUE, ecosystem text, owner_role text);

CREATE TABLE IF NOT EXISTS mart.dim_ecosystem (
  ecosystem_sk serial PRIMARY KEY, ecosystem text NOT NULL UNIQUE, registry text, depsdev_covered boolean);

-- SCD Type 2: licence and canonical repository change over time
CREATE TABLE IF NOT EXISTS mart.dim_package (
  package_sk serial PRIMARY KEY,
  package_bk text NOT NULL,                                  -- 'PYPI:flask-login'
  ecosystem_sk int REFERENCES mart.dim_ecosystem, purl text,
  license text, repo_key text,
  version int NOT NULL, valid_from date NOT NULL, valid_to date, is_current boolean NOT NULL,
  UNIQUE (package_bk, version));

CREATE TABLE IF NOT EXISTS mart.dim_package_version (
  package_version_sk serial PRIMARY KEY, package_bk text NOT NULL, version text NOT NULL,
  released_at date, is_latest boolean, is_deprecated boolean, UNIQUE (package_bk, version));

CREATE TABLE IF NOT EXISTS mart.dim_vulnerability (           -- one row per vuln_key (alias-merged)
  vulnerability_sk serial PRIMARY KEY, vuln_key text NOT NULL UNIQUE,   -- CVE-... or OSV id
  osv_ids text[], summary text, published_at date, cwe_ids text[]);

CREATE TABLE IF NOT EXISTS mart.dim_severity (
  severity_sk serial PRIMARY KEY, severity text NOT NULL UNIQUE, severity_rank int NOT NULL);
INSERT INTO mart.dim_severity (severity, severity_rank) VALUES
 ('CRITICAL',4),('HIGH',3),('MODERATE',2),('LOW',1),('UNKNOWN',0) ON CONFLICT (severity) DO NOTHING;

CREATE TABLE IF NOT EXISTS mart.dim_repo (
  repo_sk serial PRIMARY KEY, repo_key text NOT NULL UNIQUE, default_branch text, created_at date);

-- ------------------------------------------------------------ FACTS
-- Grain: one row per application per pinned package version per unique vulnerability per snapshot date
CREATE TABLE IF NOT EXISTS mart.fact_vulnerability_exposure (
  date_sk int NOT NULL REFERENCES mart.dim_date,
  project_sk int NOT NULL REFERENCES mart.dim_project,
  package_version_sk int NOT NULL REFERENCES mart.dim_package_version,
  vulnerability_sk int NOT NULL REFERENCES mart.dim_vulnerability,
  severity_sk int REFERENCES mart.dim_severity,
  package_sk int REFERENCES mart.dim_package,
  is_dev boolean NOT NULL DEFAULT false, is_direct boolean NOT NULL DEFAULT true,
  fix_available boolean, first_fixed_version text, fix_released_at date,
  patch_lag_days int,                       -- snapshot date - fix_released_at, when a fix exists
  in_kev boolean, epss_score numeric,       -- NULL = source not loaded yet (CISA KEV / FIRST EPSS)
  priority text CHECK (priority IN ('P1','P2','P3','P4')),
  PRIMARY KEY (date_sk, project_sk, package_version_sk, vulnerability_sk));

-- Grain: one row per application per dependency per snapshot date (periodic snapshot)
CREATE TABLE IF NOT EXISTS mart.fact_dependency_snapshot (
  date_sk int NOT NULL REFERENCES mart.dim_date,
  project_sk int NOT NULL REFERENCES mart.dim_project,
  package_sk int NOT NULL REFERENCES mart.dim_package,
  package_version_sk int NOT NULL REFERENCES mart.dim_package_version,
  is_direct boolean NOT NULL DEFAULT true, is_dev boolean NOT NULL DEFAULT false,
  libyears numeric,                         -- latest release date - pinned release date, in years [Cox et al. 2015]
  unique_vulns int, high_critical_vulns int, days_since_latest_release int,
  PRIMARY KEY (date_sk, project_sk, package_version_sk));   -- one package may be installed in several versions

-- Grain: one row per package release
CREATE TABLE IF NOT EXISTS mart.fact_release (
  package_version_sk int PRIMARY KEY REFERENCES mart.dim_package_version,
  package_sk int REFERENCES mart.dim_package, date_sk int REFERENCES mart.dim_date, yanked_or_deprecated boolean);

-- Grain: one row per repository per snapshot date (periodic snapshot)
CREATE TABLE IF NOT EXISTS mart.fact_repo_health_snapshot (
  date_sk int NOT NULL REFERENCES mart.dim_date,
  repo_sk int NOT NULL REFERENCES mart.dim_repo,
  scorecard_overall numeric, stars int, open_issues int, archived boolean, days_since_push int,
  PRIMARY KEY (date_sk, repo_sk));

-- ------------------------------------------------------------ MIGRATION (databases created before 25 Nov 2026)
ALTER TABLE mart.fact_vulnerability_exposure
  ADD COLUMN IF NOT EXISTS is_dev boolean NOT NULL DEFAULT false, ADD COLUMN IF NOT EXISTS is_direct boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS in_kev boolean, ADD COLUMN IF NOT EXISTS epss_score numeric,
  ADD COLUMN IF NOT EXISTS priority text CHECK (priority IN ('P1','P2','P3','P4'));
ALTER TABLE mart.fact_dependency_snapshot ADD COLUMN IF NOT EXISTS is_dev boolean NOT NULL DEFAULT false;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.key_column_usage
                 WHERE table_schema = 'mart' AND table_name = 'fact_dependency_snapshot'
                   AND constraint_name = 'fact_dependency_snapshot_pkey' AND column_name = 'package_version_sk') THEN
    ALTER TABLE mart.fact_dependency_snapshot DROP CONSTRAINT fact_dependency_snapshot_pkey;
    ALTER TABLE mart.fact_dependency_snapshot ADD PRIMARY KEY (date_sk, project_sk, package_version_sk);
  END IF;
END $$;

-- Unknown member (package_sk 0): late-arriving packages point here; it is also the row Hop's
-- "Dimension lookup/update" transform expects in every dimension.
INSERT INTO mart.dim_package (package_sk, package_bk, version, valid_from, valid_to, is_current)
VALUES (0, 'UNKNOWN', 1, '1900-01-01', '2199-12-31', true) ON CONFLICT DO NOTHING;

ALTER TABLE mart.dim_project ADD COLUMN IF NOT EXISTS is_active boolean NOT NULL DEFAULT true;
CREATE OR REPLACE VIEW mart.v_dim_project_active AS SELECT * FROM mart.dim_project WHERE is_active;

-- ------------------------------------------------------------ LOAD HELPERS
-- Ordering only: OSV still decides which versions are affected (ADR-02).
-- Keep prerelease identifiers/serials, epochs and release components. A -1 separator
-- makes a longer release sort after the shorter equivalent, without truncating it.
-- Unsupported spellings return NULL instead of inventing a fixed-version order.
CREATE OR REPLACE FUNCTION mart.version_key(v text, p_ecosystem text) RETURNS numeric[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE m text[]; r numeric[]; k numeric[]; rest text; local_part text; part text; ch text;
        eco text := upper(p_ecosystem); pre int := 3; pre_n numeric := 0;
        post_n numeric := -1; dev_flag int := 1; dev_n numeric := 0;
BEGIN
  m := regexp_match(regexp_replace(btrim(v), '^[vV]', ''), '^(?:(\d+)!)?(\d+(?:\.\d+)*)(.*)$');
  IF m IS NULL THEN RETURN NULL; END IF;
  r := string_to_array(m[2], '.')::numeric[];
  WHILE cardinality(r) > 1 AND r[cardinality(r)] = 0 LOOP r := r[1:cardinality(r)-1]; END LOOP;
  k := ARRAY[COALESCE(m[1]::numeric,0)] || r || ARRAY[-1::numeric];
  rest := split_part(m[3], '+', 1);
  local_part := substring(m[3] FROM '\+(.*)$');

  IF eco IN ('NPM','SEMVER') THEN
    IF m[1] IS NOT NULL THEN RETURN NULL; END IF;
    IF rest = '' THEN RETURN k || ARRAY[1::numeric]; END IF;
    IF left(rest,1) <> '-' THEN RETURN NULL; END IF;
    k := k || ARRAY[0::numeric];
    FOREACH part IN ARRAY string_to_array(substring(rest FROM 2), '.') LOOP
      IF part = '' OR part !~ '^[0-9A-Za-z-]+$' THEN RETURN NULL; END IF;
      IF part ~ '^\d+$' THEN k := k || ARRAY[0::numeric,part::numeric];
      ELSE
        k := k || ARRAY[1::numeric];
        FOREACH ch IN ARRAY regexp_split_to_array(part, '') LOOP k := k || ascii(ch)::numeric; END LOOP;
        k := k || ARRAY[0::numeric];
      END IF;
    END LOOP;
    RETURN k;
  END IF;
  IF eco NOT IN ('PYPI','PACKAGIST') THEN RETURN NULL; END IF;

  rest := lower(rest);
  m := regexp_match(rest, '^([-_.]?(alpha|a|beta|b|preview|pre|rc|c)[-_.]?(\d*))');
  IF m IS NOT NULL THEN
    pre := CASE WHEN m[2] IN ('a','alpha') THEN 0 WHEN m[2] IN ('b','beta') THEN 1 ELSE 2 END;
    pre_n := COALESCE(NULLIF(m[3],''),'0')::numeric;
    rest := substring(rest FROM length(m[1])+1);
  END IF;
  m := regexp_match(rest, '^([-_.]?(post|rev|r|patch|pl|p)[-_.]?(\d*))');
  IF m IS NOT NULL THEN
    post_n := COALESCE(NULLIF(m[3],''),'0')::numeric;
    rest := substring(rest FROM length(m[1])+1);
  ELSIF rest ~ '^-\d+$' AND eco = 'PYPI' THEN
    post_n := substring(rest FROM 2)::numeric; rest := '';
  END IF;
  m := regexp_match(rest, '^([-_.]?dev[-_.]?(\d*))$');
  IF m IS NOT NULL THEN
    dev_flag := 0; dev_n := COALESCE(NULLIF(m[2],''),'0')::numeric; rest := '';
    IF pre = 3 AND post_n = -1 THEN pre := -1; END IF;
  END IF;
  IF rest <> '' THEN RETURN NULL; END IF;
  k := k || ARRAY[pre::numeric,pre_n,post_n,dev_flag::numeric,dev_n];
  IF eco <> 'PYPI' OR local_part IS NULL THEN RETURN k || ARRAY[0::numeric]; END IF;
  k := k || ARRAY[1::numeric];
  FOREACH part IN ARRAY regexp_split_to_array(lower(local_part), '[-_.]') LOOP
    IF part = '' OR part !~ '^[0-9a-z]+$' THEN RETURN NULL; END IF;
    IF part ~ '^\d+$' THEN k := k || ARRAY[1::numeric,part::numeric];
    ELSE
      k := k || ARRAY[0::numeric];
      FOREACH ch IN ARRAY regexp_split_to_array(part, '') LOOP k := k || ascii(ch)::numeric; END LOOP;
      k := k || ARRAY[-1::numeric];
    END IF;
  END LOOP;
  RETURN k;
END $$;

-- Retain the original one-argument interface for numeric/PEP 440 callers.
CREATE OR REPLACE FUNCTION mart.version_key(v text) RETURNS numeric[] LANGUAGE sql IMMUTABLE AS
$$ SELECT mart.version_key(v, 'PYPI') $$;

-- Priority matrix (docs/RISK_MODEL_DEPRISK.md section 7). Known exploitation (KEV) or EPSS >= 0.1
-- is treated like HIGH. The 0.1 threshold is a group decision.
CREATE OR REPLACE FUNCTION mart.priority(p_sev_rank int, p_is_dev boolean, p_in_kev boolean, p_epss numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN COALESCE(p_sev_rank, 0) >= 3 OR COALESCE(p_in_kev, false) OR COALESCE(p_epss, 0) >= 0.1
              THEN CASE WHEN p_is_dev THEN 'P2' ELSE 'P1' END
              ELSE CASE WHEN p_is_dev THEN 'P4' ELSE 'P3' END END $$;

-- Empty SNAPSHOT_DATE = today (database time zone Asia/Jakarta)
CREATE OR REPLACE FUNCTION mart.snapshot_date(p text) RETURNS date LANGUAGE sql STABLE AS
$$ SELECT CASE WHEN p IS NULL OR btrim(p) = '' OR p LIKE '${%' THEN current_date ELSE p::date END $$;   -- '${...}' = unresolved Hop parameter

-- One immutable date context per RUN_ID, shared by wf_05, its pipeline and wf_06.
-- Snapshot dates can be historical; SCD2 attributes were observed when the run started.
CREATE TABLE IF NOT EXISTS ops.snapshot_context (
  run_id text PRIMARY KEY CHECK (btrim(run_id) <> ''),
  snapshot_date date NOT NULL,
  observed_on date NOT NULL DEFAULT current_date,
  created_at timestamptz NOT NULL DEFAULT now());

CREATE OR REPLACE FUNCTION mart.resolve_snapshot(p_run text, p_requested text) RETURNS date LANGUAGE plpgsql AS $$
DECLARE saved date; explicit_date boolean := p_requested IS NOT NULL AND btrim(p_requested) <> '' AND p_requested NOT LIKE '${%';
BEGIN
  INSERT INTO ops.snapshot_context(run_id,snapshot_date) VALUES (p_run,mart.snapshot_date(p_requested))
  ON CONFLICT (run_id) DO NOTHING;
  SELECT snapshot_date INTO STRICT saved FROM ops.snapshot_context WHERE run_id=p_run;
  IF explicit_date AND p_requested::date <> saved THEN
    RAISE EXCEPTION 'RUN_ID % already uses snapshot %, requested %; use a new RUN_ID for another snapshot',p_run,saved,p_requested
      USING ERRCODE='22023';
  END IF;
  RETURN saved;
END $$;

CREATE OR REPLACE FUNCTION mart.observation_date(p_run text) RETURNS date LANGUAGE plpgsql STABLE AS $$
DECLARE observed date;
BEGIN
  SELECT observed_on INTO STRICT observed FROM ops.snapshot_context WHERE run_id=p_run;
  RETURN observed;
END $$;

CREATE OR REPLACE FUNCTION mart.date_sk(d date) RETURNS int LANGUAGE sql IMMUTABLE AS
$$ SELECT (extract(year FROM d) * 10000 + extract(month FROM d) * 100 + extract(day FROM d))::int $$;

-- Dependencies allowed into the mart: rows with an open DQ-VER-01 quarantine stay out
CREATE OR REPLACE VIEW mart.v_dependency_in AS
SELECT m.project_id, m.ecosystem, m.package_key, m.version_used, bool_and(m.is_dev) AS is_dev, bool_or(m.is_direct) AS is_direct
FROM stg.manifest_dependency m
WHERE NOT EXISTS (SELECT 1 FROM dq.quarantine q
                  WHERE q.rule_id = 'DQ-VER-01' AND q.resolution_status IN ('OPEN','TRIAGED')
                    AND q.business_key = m.project_id || '|' || m.package_key || '@' || m.version_used)
GROUP BY m.project_id, m.ecosystem, m.package_key, m.version_used;

-- Latest stable version per package, as the registry declares it (Packagist: highest stable version)
CREATE OR REPLACE VIEW mart.v_latest_version AS
SELECT l.package_key, l.latest_version, r.released_at_utc
FROM (SELECT package_key, latest_version FROM stg.pypi_package
      UNION ALL SELECT package_key, latest_version FROM stg.npm_package
      UNION ALL (SELECT DISTINCT ON (package_key) package_key, version FROM stg.packagist_version
                 WHERE is_stable AND version_normalized ~ '^\d+(\.\d+)*$'
                 ORDER BY package_key, mart.version_key(version, 'PACKAGIST') DESC NULLS LAST)) l
LEFT JOIN stg.v_registry_release r ON r.package_key = l.package_key AND r.version = l.latest_version;

-- Input of pl_05_dim_package_scd2.hpl
CREATE OR REPLACE VIEW mart.v_package_in AS
SELECT p.package_key AS package_bk, e.ecosystem_sk, p.purl, left(l.license, 200) AS license, p.repo_key_canonical AS repo_key
FROM mdm.package_identity p
JOIN mart.dim_ecosystem e USING (ecosystem)
LEFT JOIN (SELECT package_key, COALESCE(license_expression, license, license_classifier) AS license FROM stg.pypi_package
           UNION ALL SELECT package_key, license FROM stg.npm_package
           UNION ALL SELECT v.package_key, v.license FROM stg.packagist_version v
                     JOIN mart.v_latest_version lv ON lv.package_key = v.package_key AND lv.latest_version = v.version) l
       ON l.package_key = p.package_key;

-- First version that fixes a vulnerability for a pinned package version: the smallest "fixed" event
-- above the pinned version, over every OSV record merged into the same vuln_key.
-- The release date comes from dim_package_version (exact version, else the same version key, e.g. 2.0 = 2.0.0).
DROP VIEW IF EXISTS mart.v_first_fix;
CREATE VIEW mart.v_first_fix AS
SELECT f.package_key, f.version_used, f.vuln_key, f.fixed AS first_fixed_version, r.released_at AS fix_released_at
FROM (SELECT DISTINCT ON (e.package_key, e.version_used, vi.vuln_key) e.package_key, e.version_used, vi.vuln_key, f.fixed
      FROM stg.osv_exposure e
      JOIN mdm.vuln_identity vi USING (vuln_id)
      JOIN stg.osv_range_event f ON f.vuln_id = e.vuln_id AND f.package_key = e.package_key
                                AND f.range_type IN ('ECOSYSTEM','SEMVER') AND f.fixed IS NOT NULL
      WHERE mart.version_key(f.fixed, split_part(e.package_key,':',1)) > mart.version_key(e.version_used, split_part(e.package_key,':',1))
      ORDER BY e.package_key, e.version_used, vi.vuln_key, mart.version_key(f.fixed, split_part(e.package_key,':',1)), f.fixed) f
LEFT JOIN LATERAL (SELECT x.released_at FROM mart.dim_package_version x
                   WHERE x.package_bk = f.package_key
                     AND (x.version = f.fixed OR mart.version_key(x.version, split_part(f.package_key,':',1)) = mart.version_key(f.fixed, split_part(f.package_key,':',1)))
                   ORDER BY (x.version = f.fixed) DESC, x.released_at LIMIT 1) r ON true;

-- Exploitation context per vulnerability key: every CVE of the merged vulnerability (its key, its OSV ids
-- and their aliases) is looked up in KEV and EPSS. in_kev is NULL only while no KEV catalog is staged.
CREATE OR REPLACE VIEW mart.v_vuln_threat AS
SELECT vi.vuln_key,
       CASE WHEN EXISTS (SELECT 1 FROM stg.kev_vulnerability) THEN bool_or(k.cve_id IS NOT NULL) END AS in_kev,
       max(s.epss) FILTER (WHERE s.epss BETWEEN 0 AND 1) AS epss_score,
       max(s.percentile) FILTER (WHERE s.percentile BETWEEN 0 AND 1) AS epss_percentile,
       max(s.score_date) AS epss_date
FROM mdm.vuln_identity vi
CROSS JOIN LATERAL (SELECT vi.vuln_key UNION SELECT vi.vuln_id UNION SELECT a.alias FROM stg.osv_alias a WHERE a.vuln_id = vi.vuln_id) c(cve)
LEFT JOIN stg.kev_vulnerability k ON k.cve_id = c.cve
LEFT JOIN stg.epss_score s ON s.cve_id = c.cve
GROUP BY vi.vuln_key;

-- ------------------------------------------------------------ LOAD: DIMENSIONS (Type 1; dim_package is SCD2, loaded by Hop)
CREATE OR REPLACE FUNCTION mart.refresh_dims(p_run text) RETURNS TABLE (dim text, rows_changed bigint) LANGUAGE plpgsql AS $$
DECLARE t0 timestamptz; n bigint; s bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM mart.dim_date) THEN
    INSERT INTO mart.dim_date SELECT mart.date_sk(d::date), d::date, extract(year FROM d), extract(month FROM d), extract(week FROM d), extract(isodow FROM d)
    FROM generate_series('1995-01-01'::date, '2035-12-31'::date, '1 day') d;
  END IF;

  t0 := clock_timestamp();
  INSERT INTO mart.dim_ecosystem AS t (ecosystem, registry, depsdev_covered)
  VALUES ('PyPI','pypi.org',true), ('npm','registry.npmjs.org',true), ('Packagist','packagist.org',false)
  ON CONFLICT (ecosystem) DO UPDATE SET registry = EXCLUDED.registry, depsdev_covered = EXCLUDED.depsdev_covered
  WHERE (t.registry, t.depsdev_covered) IS DISTINCT FROM (EXCLUDED.registry, EXCLUDED.depsdev_covered);
  GET DIAGNOSTICS n = ROW_COUNT; dim := 'dim_ecosystem'; rows_changed := n; RETURN NEXT;

  t0 := clock_timestamp();
  SELECT count(DISTINCT project_id) INTO s FROM stg.manifest_dependency;
  INSERT INTO mart.dim_project AS t (project_bk, ecosystem, owner_role)
  SELECT project_id, min(ecosystem), 'Application owner (simulated consumer)' FROM stg.manifest_dependency GROUP BY 1
  ON CONFLICT (project_bk) DO UPDATE SET ecosystem = EXCLUDED.ecosystem WHERE t.ecosystem IS DISTINCT FROM EXCLUDED.ecosystem;
  GET DIAGNOSTICS n = ROW_COUNT;
  -- An application is active while it has staged dependencies; inactive ones keep their history
  UPDATE mart.dim_project p SET is_active = x.active
  FROM (SELECT project_bk, EXISTS (SELECT 1 FROM stg.manifest_dependency m WHERE m.project_id = d.project_bk) AS active
        FROM mart.dim_project d) x
  WHERE x.project_bk = p.project_bk AND p.is_active IS DISTINCT FROM x.active;
  GET DIAGNOSTICS s = ROW_COUNT; n := n + s;
  dim := 'dim_project'; rows_changed := n; RETURN NEXT;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'dim_project', 'stg.manifest_dependency', 'mart.dim_project',
    (SELECT count(DISTINCT project_id) FROM stg.manifest_dependency), n, 0, t0);

  t0 := clock_timestamp();
  SELECT count(*) INTO s FROM stg.v_registry_release;
  INSERT INTO mart.dim_package_version AS t (package_bk, version, released_at, is_latest, is_deprecated)
  SELECT r.package_key, r.version, min(r.released_at_utc)::date, COALESCE(bool_or(l.latest_version = r.version), false),
         COALESCE(bool_or(d.is_deprecated), false) OR COALESCE(bool_or(y.yanked), false)
  FROM stg.v_registry_release r
  LEFT JOIN mart.v_latest_version l USING (package_key)
  LEFT JOIN stg.depsdev_version d ON d.package_key = r.package_key AND d.version = r.version
  LEFT JOIN (SELECT package_key, version, bool_and(yanked) AS yanked FROM stg.pypi_release_file GROUP BY 1, 2) y
         ON y.package_key = r.package_key AND y.version = r.version
  GROUP BY r.package_key, r.version
  ON CONFLICT (package_bk, version) DO UPDATE SET released_at = EXCLUDED.released_at, is_latest = EXCLUDED.is_latest, is_deprecated = EXCLUDED.is_deprecated
  WHERE (t.released_at, t.is_latest, t.is_deprecated) IS DISTINCT FROM (EXCLUDED.released_at, EXCLUDED.is_latest, EXCLUDED.is_deprecated);
  GET DIAGNOSTICS n = ROW_COUNT; dim := 'dim_package_version'; rows_changed := n; RETURN NEXT;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'dim_package_version', 'stg.v_registry_release', 'mart.dim_package_version', s, n, 0, t0);

  t0 := clock_timestamp();
  SELECT count(*) INTO s FROM mdm.vuln_identity;
  INSERT INTO mart.dim_vulnerability AS t (vuln_key, osv_ids, summary, published_at, cwe_ids)
  SELECT vi.vuln_key, array_agg(DISTINCT vi.vuln_id ORDER BY vi.vuln_id), min(v.summary), min(v.published_utc)::date,
         array_agg(DISTINCT c.cwe_id ORDER BY c.cwe_id) FILTER (WHERE c.cwe_id IS NOT NULL)
  FROM mdm.vuln_identity vi JOIN stg.osv_vulnerability v USING (vuln_id) LEFT JOIN stg.osv_cwe c USING (vuln_id)
  GROUP BY vi.vuln_key
  ON CONFLICT (vuln_key) DO UPDATE SET osv_ids = EXCLUDED.osv_ids, summary = EXCLUDED.summary, published_at = EXCLUDED.published_at, cwe_ids = EXCLUDED.cwe_ids
  WHERE (t.osv_ids, t.summary, t.published_at, t.cwe_ids) IS DISTINCT FROM (EXCLUDED.osv_ids, EXCLUDED.summary, EXCLUDED.published_at, EXCLUDED.cwe_ids);
  GET DIAGNOSTICS n = ROW_COUNT; dim := 'dim_vulnerability'; rows_changed := n; RETURN NEXT;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'dim_vulnerability', 'mdm.vuln_identity', 'mart.dim_vulnerability', s, n, 0, t0);

  t0 := clock_timestamp();
  SELECT count(DISTINCT repo_key_canonical) INTO s FROM mdm.package_identity;
  INSERT INTO mart.dim_repo AS t (repo_key, default_branch, created_at)
  SELECT p.repo_key_canonical, min(g.default_branch), min(g.created_at_utc)::date
  FROM mdm.package_identity p LEFT JOIN stg.github_repo g ON g.full_name = p.repo_key_canonical AND g.http_status = 200
  WHERE p.repo_key_canonical IS NOT NULL GROUP BY 1
  ON CONFLICT (repo_key) DO UPDATE SET default_branch = EXCLUDED.default_branch, created_at = EXCLUDED.created_at
  WHERE (t.default_branch, t.created_at) IS DISTINCT FROM (EXCLUDED.default_branch, EXCLUDED.created_at);
  GET DIAGNOSTICS n = ROW_COUNT; dim := 'dim_repo'; rows_changed := n; RETURN NEXT;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'dim_repo', 'mdm.package_identity', 'mart.dim_repo', s, n, 0, t0);
END $$;

-- Step log of pl_05_dim_package_scd2.hpl: rows_out = versions opened on the snapshot date
CREATE OR REPLACE FUNCTION mart.log_scd2(p_run text, p_date date) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM mart.v_package_in i
             WHERE (SELECT count(*) FROM mart.dim_package d WHERE d.package_bk = i.package_bk AND d.is_current) <> 1) THEN
    RAISE EXCEPTION 'dim_package: a package does not have exactly one current version';
  END IF;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'dim_package (SCD2)', 'mart.v_package_in', 'mart.dim_package',
    (SELECT count(*) FROM mart.v_package_in),
    (SELECT count(*) FROM mart.dim_package WHERE valid_from = p_date), 0, clock_timestamp());
END $$;

-- ------------------------------------------------------------ LOAD: FACTS
-- Idempotent per snapshot date: the date's rows are replaced, other dates are never touched.
-- A past date is rebuilt from TODAY's staging (no history is invented; documented limitation).
CREATE OR REPLACE FUNCTION mart.refresh_facts(p_run text, p_date date) RETURNS TABLE (fact text, rows_loaded bigint) LANGUAGE plpgsql AS $$
DECLARE dsk int := mart.date_sk(p_date); t0 timestamptz; n bigint; s bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM mart.v_dependency_in) THEN
    RAISE EXCEPTION 'mart.v_dependency_in is empty: refusing to replace snapshot %', p_date;
  END IF;

  -- exposure: application x package version x unique vulnerability
  t0 := clock_timestamp();
  DELETE FROM mart.fact_vulnerability_exposure WHERE date_sk = dsk;
  INSERT INTO mart.fact_vulnerability_exposure (date_sk, project_sk, package_version_sk, vulnerability_sk, severity_sk, package_sk,
         is_dev, is_direct, fix_available, first_fixed_version, fix_released_at, patch_lag_days, in_kev, epss_score, priority)
  SELECT dsk, pr.project_sk, pv.package_version_sk, v.vulnerability_sk, sv.severity_sk, COALESCE(p.package_sk, 0),
         d.is_dev, d.is_direct, f.first_fixed_version IS NOT NULL, f.first_fixed_version, f.fix_released_at,
         CASE WHEN f.fix_released_at IS NOT NULL THEN GREATEST(0, p_date - f.fix_released_at) END, t.in_kev, t.epss_score,
         mart.priority(sv.severity_rank, d.is_dev, t.in_kev, t.epss_score)
  FROM mart.v_dependency_in d
  JOIN stg.v_exposure_unique e ON e.package_key = d.package_key AND e.version_used = d.version_used AND NOT e.all_withdrawn
  JOIN mart.dim_project pr ON pr.project_bk = d.project_id
  JOIN mart.dim_package_version pv ON pv.package_bk = d.package_key AND pv.version = d.version_used
  JOIN mart.dim_vulnerability v ON v.vuln_key = e.vuln_key
  JOIN mart.dim_severity sv ON sv.severity_rank = stg.sev_rank(e.severity)
  LEFT JOIN mart.dim_package p ON p.package_bk = d.package_key AND p_date >= p.valid_from AND p_date < p.valid_to
  LEFT JOIN mart.v_first_fix f ON f.package_key = e.package_key AND f.version_used = e.version_used AND f.vuln_key = e.vuln_key
  LEFT JOIN mart.v_vuln_threat t ON t.vuln_key = e.vuln_key;
  GET DIAGNOSTICS n = ROW_COUNT; fact := 'fact_vulnerability_exposure'; rows_loaded := n; RETURN NEXT;
  SELECT count(*) INTO s FROM mart.v_dependency_in d JOIN stg.v_exposure_unique e
    ON e.package_key = d.package_key AND e.version_used = d.version_used;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'fact_vulnerability_exposure', 'stg.v_exposure_unique', 'mart.fact_vulnerability_exposure', s, n, s - n, t0);

  -- dependency snapshot
  t0 := clock_timestamp();
  DELETE FROM mart.fact_dependency_snapshot WHERE date_sk = dsk;
  INSERT INTO mart.fact_dependency_snapshot (date_sk, project_sk, package_sk, package_version_sk, is_direct, is_dev, libyears,
         unique_vulns, high_critical_vulns, days_since_latest_release)
  SELECT dsk, pr.project_sk, COALESCE(p.package_sk, 0), pv.package_version_sk, d.is_direct, d.is_dev,
         CASE WHEN l.released_at_utc IS NOT NULL AND r.released_at_utc IS NOT NULL THEN
           round((GREATEST(0, extract(epoch FROM l.released_at_utc - r.released_at_utc)) / 86400 / 365.25)::numeric, 4) END,
         COALESCE(x.n, 0), COALESCE(x.hc, 0), p_date - l.released_at_utc::date
  FROM mart.v_dependency_in d
  JOIN mart.dim_project pr ON pr.project_bk = d.project_id
  JOIN mart.dim_package_version pv ON pv.package_bk = d.package_key AND pv.version = d.version_used
  LEFT JOIN mart.dim_package p ON p.package_bk = d.package_key AND p_date >= p.valid_from AND p_date < p.valid_to
  LEFT JOIN stg.v_registry_release r ON r.package_key = d.package_key AND r.version = d.version_used
  LEFT JOIN mart.v_latest_version l ON l.package_key = d.package_key
  LEFT JOIN (SELECT e.project_sk, e.package_version_sk, count(*) AS n, count(*) FILTER (WHERE sv.severity_rank >= 3) AS hc
             FROM mart.fact_vulnerability_exposure e JOIN mart.dim_severity sv USING (severity_sk)
             WHERE e.date_sk = dsk GROUP BY 1, 2) x ON x.project_sk = pr.project_sk AND x.package_version_sk = pv.package_version_sk;
  GET DIAGNOSTICS n = ROW_COUNT; fact := 'fact_dependency_snapshot'; rows_loaded := n; RETURN NEXT;
  SELECT count(*) INTO s FROM stg.manifest_dependency;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'fact_dependency_snapshot', 'stg.manifest_dependency', 'mart.fact_dependency_snapshot', s, n, s - n, t0);

  -- repository health snapshot: GitHub values; Scorecard from deps.dev, renamed repositories resolved through GitHub
  t0 := clock_timestamp();
  DELETE FROM mart.fact_repo_health_snapshot WHERE date_sk = dsk;
  INSERT INTO mart.fact_repo_health_snapshot (date_sk, repo_sk, scorecard_overall, stars, open_issues, archived, days_since_push)
  SELECT dsk, r.repo_sk, sc.overall, g.stars, g.open_issues, g.archived, p_date - g.pushed_at_utc::date
  FROM mart.dim_repo r
  LEFT JOIN (SELECT DISTINCT ON (full_name) * FROM stg.github_repo WHERE http_status = 200 ORDER BY full_name, loaded_at DESC) g ON g.full_name = r.repo_key
  LEFT JOIN (SELECT COALESCE(gg.full_name, dp.repo_key) AS repo_key, max(dp.scorecard_overall) AS overall
             FROM stg.depsdev_project dp LEFT JOIN stg.github_repo gg ON gg.repo_key_requested = dp.repo_key AND gg.http_status = 200
             GROUP BY 1) sc ON sc.repo_key = r.repo_key;
  GET DIAGNOSTICS n = ROW_COUNT; fact := 'fact_repo_health_snapshot'; rows_loaded := n; RETURN NEXT;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'fact_repo_health_snapshot', 'stg.github_repo, stg.depsdev_project', 'mart.fact_repo_health_snapshot', n, n, 0, t0);

  -- releases (not a snapshot: one row per package release)
  t0 := clock_timestamp();
  INSERT INTO mart.fact_release AS t (package_version_sk, package_sk, date_sk, yanked_or_deprecated)
  SELECT pv.package_version_sk, COALESCE(p.package_sk, 0), dd.date_sk, pv.is_deprecated
  FROM mart.dim_package_version pv
  LEFT JOIN mart.dim_package p ON p.package_bk = pv.package_bk AND p.is_current
  LEFT JOIN mart.dim_date dd ON dd.full_date = pv.released_at
  ON CONFLICT (package_version_sk) DO UPDATE SET date_sk = EXCLUDED.date_sk, yanked_or_deprecated = EXCLUDED.yanked_or_deprecated
  WHERE (t.date_sk, t.yanked_or_deprecated) IS DISTINCT FROM (EXCLUDED.date_sk, EXCLUDED.yanked_or_deprecated);
  GET DIAGNOSTICS n = ROW_COUNT; fact := 'fact_release (changed)'; rows_loaded := n; RETURN NEXT;
  SELECT count(*) INTO s FROM mart.dim_package_version;
  PERFORM ops.log_step(p_run, 'wf_05_stg_to_mart', 'fact_release', 'mart.dim_package_version', 'mart.fact_release', s, n, 0, t0);
END $$;

-- ------------------------------------------------------------ RECONCILIATION stg -> mart (called by wf_06 after ops.reconcile)
CREATE OR REPLACE FUNCTION ops.reconcile_mart(p_run text, p_date date) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n_bad int; dsk int := mart.date_sk(p_date);
BEGIN
  DELETE FROM ops.reconciliation WHERE run_id = p_run AND check_id IN ('REC-ROW-01','REC-SUM-01');

  -- REC-ROW-01: staged dependencies = fact rows + quarantined rows
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-ROW-01', project_id, staged, loaded,
         CASE WHEN staged = loaded THEN 'PASS' WHEN staged = loaded + quarantined THEN 'EXCEPTION' ELSE 'FAIL' END,
         quarantined || ' row(s) kept out by an open DQ-VER-01 quarantine'
  FROM (SELECT m.project_id, count(*) AS staged,
               count(*) - (SELECT count(*) FROM mart.v_dependency_in d WHERE d.project_id = m.project_id) AS quarantined,
               (SELECT count(*) FROM mart.fact_dependency_snapshot f JOIN mart.dim_project p USING (project_sk)
                WHERE p.project_bk = m.project_id AND f.date_sk = dsk) AS loaded
        FROM stg.manifest_dependency m GROUP BY m.project_id) x;

  -- REC-SUM-01: additive measure unique_vulns, staging vs snapshot fact vs exposure fact
  INSERT INTO ops.reconciliation (run_id, check_id, scope_key, expected, actual, status, note)
  SELECT p_run, 'REC-SUM-01', p.project_bk, s.n, a.n, CASE WHEN s.n = a.n AND a.n = b.n THEN 'PASS' ELSE 'FAIL' END,
         'expected = distinct (package version, vuln_key) in staging, withdrawn excluded; actual = sum(unique_vulns); exposure fact rows = ' || b.n
  FROM mart.dim_project p
  CROSS JOIN LATERAL (SELECT count(*) AS n FROM (SELECT DISTINCT d.package_key, d.version_used, vi.vuln_key
                        FROM mart.v_dependency_in d
                        JOIN stg.osv_exposure e ON e.package_key = d.package_key AND e.version_used = d.version_used
                        JOIN mdm.vuln_identity vi ON vi.vuln_id = e.vuln_id
                        JOIN stg.osv_vulnerability ov ON ov.vuln_id = e.vuln_id
                        WHERE d.project_id = p.project_bk AND ov.withdrawn_utc IS NULL) z) s
  CROSS JOIN LATERAL (SELECT COALESCE(sum(f.unique_vulns), 0) AS n FROM mart.fact_dependency_snapshot f WHERE f.project_sk = p.project_sk AND f.date_sk = dsk) a
  CROSS JOIN LATERAL (SELECT count(*) AS n FROM mart.fact_vulnerability_exposure f WHERE f.project_sk = p.project_sk AND f.date_sk = dsk) b
  WHERE EXISTS (SELECT 1 FROM stg.manifest_dependency m WHERE m.project_id = p.project_bk);

  SELECT count(*) INTO n_bad FROM ops.reconciliation
  WHERE run_id = p_run AND check_id IN ('REC-ROW-01','REC-SUM-01') AND status = 'FAIL';
  RETURN n_bad;
END $$;

CREATE OR REPLACE FUNCTION ops.assert_mart_reconciled(p_run text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE msg text;
BEGIN
  SELECT string_agg(check_id || ' ' || scope_key || ': expected ' || expected || ', actual ' || actual, '; ') INTO msg
  FROM ops.reconciliation WHERE run_id = p_run AND check_id IN ('REC-ROW-01','REC-SUM-01') AND status = 'FAIL';
  IF msg IS NOT NULL THEN RAISE EXCEPTION 'Mart reconciliation failed (%): %', p_run, msg; END IF;
END $$;

CREATE OR REPLACE FUNCTION ops.record_freshness(p_run text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  INSERT INTO ops.freshness_log (run_id, source_system, last_success_at, age_hours, slo_status)
  SELECT p_run, source_system, last_success_at, age_hours,
         CASE WHEN age_hours IS NULL THEN 'NO_DATA' WHEN age_hours <= 24 THEN 'MET' ELSE 'BREACHED' END
  FROM ops.v_freshness
  ON CONFLICT (run_id, source_system) DO UPDATE SET last_success_at = EXCLUDED.last_success_at, age_hours = EXCLUDED.age_hours,
    slo_status = EXCLUDED.slo_status, measured_at = now();
  SELECT count(*) INTO n FROM ops.freshness_log WHERE run_id = p_run AND slo_status <> 'MET';
  RETURN n;
END $$;

-- ------------------------------------------------------------ SEMANTIC VIEWS (the only schema consumers read)
-- Only active applications (ops.app_inventory) are shown; switched-off ones keep their facts in mart.
DROP VIEW IF EXISTS semantic.v_kpi, semantic.v_fix_queue, semantic.v_p1_queue, semantic.v_app_vuln_exposure,
                    semantic.v_patch_lag, semantic.v_app_libyears, semantic.v_app_repo_health;

-- KPI-01 (and KPI-05): one row per application per snapshot date; 0 when an application has no exposure
CREATE VIEW semantic.v_app_vuln_exposure AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date,
       count(DISTINCT e.vulnerability_sk) FILTER (WHERE NOT e.is_dev) AS unique_vulns_production,
       count(DISTINCT e.vulnerability_sk) FILTER (WHERE NOT e.is_dev AND sv.severity_rank >= 3) AS unique_high_critical_production,
       count(DISTINCT e.vulnerability_sk) AS unique_vulns_all,
       round(100.0 * count(*) FILTER (WHERE e.fix_available) / NULLIF(count(e.vulnerability_sk), 0), 2) AS fix_available_pct,
       count(DISTINCT e.vulnerability_sk) FILTER (WHERE NOT e.is_dev AND e.in_kev) AS known_exploited_production,
       count(DISTINCT e.vulnerability_sk) FILTER (WHERE NOT e.is_dev AND e.epss_score >= 0.1) AS epss_ge_10pct_production
FROM (SELECT DISTINCT date_sk, project_sk FROM mart.fact_dependency_snapshot) s
JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
LEFT JOIN mart.fact_vulnerability_exposure e USING (date_sk, project_sk)
LEFT JOIN mart.dim_severity sv USING (severity_sk)
GROUP BY 1, 2;

-- KPI-02: median days a fix has been available but not applied (production dependencies)
CREATE VIEW semantic.v_patch_lag AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date, count(e.patch_lag_days) AS exposures_with_fix_date,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY e.patch_lag_days) AS median_patch_lag_days
FROM mart.fact_vulnerability_exposure e JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
WHERE e.fix_available AND NOT e.is_dev GROUP BY 1, 2;

-- KPI-03: libyears of direct production dependencies
CREATE VIEW semantic.v_app_libyears AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date,
       count(*) AS direct_production_dependencies, count(*) FILTER (WHERE f.libyears IS NULL) AS without_release_date,
       round(sum(f.libyears), 2) AS libyears
FROM mart.fact_dependency_snapshot f JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
WHERE NOT f.is_dev AND f.is_direct GROUP BY 1, 2;

-- KPI-04: share of covered dependencies whose repository is archived or has Scorecard < 5; uncovered ones are reported, not hidden
CREATE VIEW semantic.v_app_repo_health AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date, count(*) AS dependencies,
       count(*) FILTER (WHERE h.archived OR h.scorecard_overall IS NOT NULL) AS covered,
       count(*) FILTER (WHERE h.archived OR h.scorecard_overall < 5) AS poorly_maintained,
       round(100.0 * count(*) FILTER (WHERE h.archived OR h.scorecard_overall < 5)
             / NULLIF(count(*) FILTER (WHERE h.archived OR h.scorecard_overall IS NOT NULL), 0), 2) AS poorly_maintained_pct
FROM mart.fact_dependency_snapshot f JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
JOIN mart.dim_package k USING (package_sk)
LEFT JOIN mart.dim_repo r ON r.repo_key = k.repo_key
LEFT JOIN mart.fact_repo_health_snapshot h ON h.repo_sk = r.repo_sk AND h.date_sk = f.date_sk
GROUP BY 1, 2;

-- KPI-06: P1 queue, number of (package version, vulnerability) pairs to fix first
CREATE VIEW semantic.v_p1_queue AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date,
       count(*) FILTER (WHERE e.priority = 'P1') AS p1_pairs,
       count(*) FILTER (WHERE e.priority = 'P1' AND e.fix_available) AS p1_pairs_with_fix,
       count(DISTINCT e.package_version_sk) FILTER (WHERE e.priority = 'P1') AS p1_packages
FROM (SELECT DISTINCT date_sk, project_sk FROM mart.fact_dependency_snapshot) s
JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
LEFT JOIN mart.fact_vulnerability_exposure e USING (date_sk, project_sk)
GROUP BY 1, 2;

-- Work list behind KPI-06: what to upgrade first (latest snapshot of each application)
CREATE VIEW semantic.v_fix_queue AS
SELECT p.project_bk AS application, d.full_date AS snapshot_date, e.priority, pv.package_bk AS package, pv.version AS version_used,
       e.first_fixed_version, e.is_direct, e.is_dev, v.vuln_key, sv.severity, e.in_kev, e.epss_score, e.patch_lag_days, v.summary,
       CASE WHEN e.priority = 'P1' AND sv.severity_rank < 3 THEN CASE WHEN e.in_kev THEN 'KEV' ELSE 'EPSS' END END AS raised_by
FROM mart.fact_vulnerability_exposure e
JOIN mart.v_dim_project_active p USING (project_sk) JOIN mart.dim_date d USING (date_sk)
JOIN mart.dim_package_version pv USING (package_version_sk) JOIN mart.dim_vulnerability v USING (vulnerability_sk)
LEFT JOIN mart.dim_severity sv USING (severity_sk)
WHERE e.date_sk = (SELECT max(x.date_sk) FROM mart.fact_dependency_snapshot x WHERE x.project_sk = e.project_sk)
ORDER BY e.priority, e.in_kev DESC NULLS LAST, e.is_direct DESC, sv.severity_rank DESC, e.patch_lag_days DESC NULLS LAST;

-- One row per KPI per application per snapshot date (workbook sheet KPIs, dashboard)
CREATE VIEW semantic.v_kpi AS
SELECT 'KPI-01' AS kpi_id, 'Unique vulnerabilities in production' AS kpi_name, application, snapshot_date, unique_vulns_production::numeric AS value, 'vulnerabilities' AS unit FROM semantic.v_app_vuln_exposure
UNION ALL SELECT 'KPI-02', 'Median patch lag', application, snapshot_date, median_patch_lag_days::numeric, 'days' FROM semantic.v_patch_lag
UNION ALL SELECT 'KPI-03', 'Libyears, direct production dependencies', application, snapshot_date, libyears, 'years' FROM semantic.v_app_libyears
UNION ALL SELECT 'KPI-04', 'Poorly maintained repositories', application, snapshot_date, poorly_maintained_pct, '%' FROM semantic.v_app_repo_health
UNION ALL SELECT 'KPI-05', 'Exposures with a fix available', application, snapshot_date, fix_available_pct, '%' FROM semantic.v_app_vuln_exposure
UNION ALL SELECT 'KPI-06', 'P1 queue', application, snapshot_date, p1_pairs::numeric, 'package-vulnerability pairs' FROM semantic.v_p1_queue;

-- ------------------------------------------------------------ ACCESS ROLES
-- Created WITHOUT passwords; set them by hand and never commit them:
--   ALTER ROLE analyst_ro PASSWORD '...';
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dep_loader')      THEN CREATE ROLE dep_loader LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dep_transformer') THEN CREATE ROLE dep_transformer LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'analyst_ro')      THEN CREATE ROLE analyst_ro LOGIN; END IF;
END $$;

GRANT USAGE ON SCHEMA raw, ops TO dep_loader;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA raw TO dep_loader;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA ops TO dep_loader;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA raw, ops TO dep_loader;

GRANT USAGE ON SCHEMA raw, stg, mdm, dq, mart, semantic, ops TO dep_transformer;
GRANT SELECT ON ALL TABLES IN SCHEMA raw TO dep_transformer;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA stg, mdm, dq, mart, ops TO dep_transformer;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA stg, mdm, dq, mart, ops TO dep_transformer;
GRANT CREATE ON SCHEMA semantic TO dep_transformer;

GRANT USAGE ON SCHEMA semantic TO analyst_ro;
GRANT SELECT ON ALL TABLES IN SCHEMA semantic TO analyst_ro;
ALTER DEFAULT PRIVILEGES IN SCHEMA semantic GRANT SELECT ON TABLES TO analyst_ro;
ALTER DEFAULT PRIVILEGES FOR ROLE dep_transformer IN SCHEMA semantic GRANT SELECT ON TABLES TO analyst_ro;
REVOKE ALL ON SCHEMA raw, stg, mdm, dq, mart, ops FROM analyst_ro;
