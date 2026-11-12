-- =====================================================================
-- Dependency Risk Mart - 05: star schema DDL + access roles (designed at G2, loaded at G5)
-- Grain is declared on every fact before its dimensions and measures.
-- All measures are NON-ADDITIVE across time (libyears, days, scores): aggregate
-- with avg / median / max per snapshot, never sum across snapshot dates.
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
  fix_available boolean, first_fixed_version text, fix_released_at date,
  patch_lag_days int,                       -- snapshot date - fix_released_at, when a fix exists
  PRIMARY KEY (date_sk, project_sk, package_version_sk, vulnerability_sk));

-- Grain: one row per application per dependency per snapshot date (periodic snapshot)
CREATE TABLE IF NOT EXISTS mart.fact_dependency_snapshot (
  date_sk int NOT NULL REFERENCES mart.dim_date,
  project_sk int NOT NULL REFERENCES mart.dim_project,
  package_sk int NOT NULL REFERENCES mart.dim_package,
  package_version_sk int NOT NULL REFERENCES mart.dim_package_version,
  is_direct boolean NOT NULL DEFAULT true,
  libyears numeric,                         -- latest release date - pinned release date, in years [Cox et al. 2015]
  unique_vulns int, high_critical_vulns int, days_since_latest_release int,
  PRIMARY KEY (date_sk, project_sk, package_sk));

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
