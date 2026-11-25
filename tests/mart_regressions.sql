-- Run after the sample has reached the mart, in the disposable runtime-test DB only.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('PYPI','2rc1','2rc2'), ('PYPI','2.0a2','2.0b1'), ('PYPI','2.0b9','2.0rc1'),
    ('PYPI','2.0rc2','2.0'), ('PYPI','2.0.dev2','2.0.dev11'), ('PYPI','2.0.dev11','2.0a1'),
    ('PYPI','2.0','2.0.post1'), ('PYPI','2.0.post1.dev1','2.0.post1'), ('PYPI','9.0','1!1.0'),
    ('PYPI','1.0','1.0+local.1'), ('PYPI','1.0+local.2','1.0+local.11'),
    ('NPM','2.0.0-beta.1','2.0.0-beta.2'), ('NPM','2.0.0-beta.2','2.0.0-beta.11'),
    ('NPM','2.0.0-1','2.0.0-alpha'), ('NPM','2.0.0-alpha','2.0.0-alpha.1'),
    ('NPM','2.0.0-rc.1','2.0.0'), ('PACKAGIST','2.0.0-RC1','2.0.0-RC2'),
    ('PACKAGIST','2.0.0-RC2','2.0.0'), ('PYPI','1.0.0.0','1.0.0.0.1')
  ) x(eco,older,newer) LOOP
    IF (mart.version_key(r.older,r.eco) < mart.version_key(r.newer,r.eco)) IS NOT TRUE THEN
      RAISE EXCEPTION 'Version ordering failed: % % < %', r.eco,r.older,r.newer;
    END IF;
  END LOOP;
  IF mart.version_key('2.0','PYPI') <> mart.version_key('2.0.0','PYPI') OR
     mart.version_key('2.0.0+build.1','NPM') <> mart.version_key('2.0.0+build.2','NPM') THEN
    RAISE EXCEPTION 'Equivalent release/build versions are not equal';
  END IF;
  RAISE NOTICE 'PASS: ecosystem release and prerelease ordering (21 cases)';
END $$;

SAVEPOINT null_dates;
UPDATE stg.npm_version_time SET released_at_utc=NULL
WHERE package_key='NPM:minimist' AND version IN ('1.2.5','1.2.6');
SELECT * FROM mart.refresh_dims('REG-NULL');
SELECT * FROM mart.refresh_facts('REG-NULL', current_date-1);
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM mart.fact_dependency_snapshot f JOIN mart.dim_package_version v USING(package_version_sk)
                 WHERE f.date_sk=mart.date_sk(current_date-1) AND v.package_bk='NPM:minimist' AND f.libyears IS NULL) THEN
    RAISE EXCEPTION 'Unknown release date was not kept as NULL libyears';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM semantic.v_fix_queue WHERE package='NPM:minimist' AND vuln_key='CVE-2021-44906'
                 AND first_fixed_version='1.2.6' AND patch_lag_days IS NULL) THEN
    RAISE EXCEPTION 'Known fix without release date was not kept as NULL patch lag';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM semantic.v_app_libyears WHERE application='js-shop-web' AND without_release_date=1) THEN
    RAISE EXCEPTION 'Missing release-date coverage was hidden';
  END IF;
  RAISE NOTICE 'PASS: unknown dates remain NULL and coverage is reported';
END $$;
ROLLBACK TO null_dates;

SAVEPOINT duplicate_release;
-- One dated staging row plus the empty-file raw PyPI release describes the same version.
INSERT INTO raw.api_response(run_id,source_system,endpoint,request_key,payload,payload_sha256)
VALUES ('REG-DUP','PYPI','package','regression-django-empty',
        '{"info":{"name":"Django"},"releases":{"1.1":[]}}'::jsonb,'regression-duplicate-release');
INSERT INTO stg.pypi_release_file(package_key,version,filename,upload_time_utc)
VALUES ('PYPI:django','1.1','regression.whl','2009-07-29 00:00:00+00');
UPDATE stg.manifest_dependency SET version_used='1.1' WHERE package_key='PYPI:django';
UPDATE stg.pypi_package SET latest_version='1.1' WHERE package_key='PYPI:django';
SELECT * FROM mart.refresh_dims('REG-DUP');
SELECT * FROM mart.refresh_facts('REG-DUP',current_date-1);
DO $$ BEGIN
  IF (SELECT count(*) FROM stg.v_registry_release WHERE package_key='PYPI:django' AND version='1.1') <> 1 OR
     (SELECT count(*) FROM mart.v_latest_version WHERE package_key='PYPI:django') <> 1 OR
     (SELECT count(*) FROM mart.fact_dependency_snapshot f JOIN mart.dim_package_version v USING(package_version_sk)
      WHERE f.date_sk=mart.date_sk(current_date-1) AND v.package_bk='PYPI:django') <> 1 THEN
    RAISE EXCEPTION 'Registry duplication changed the dependency grain';
  END IF;
  RAISE NOTICE 'PASS: duplicate registry inputs still produce one dependency fact';
END $$;
ROLLBACK TO duplicate_release;

SAVEPOINT prerelease_fix;
UPDATE stg.osv_exposure SET version_used='2.0.0-beta.1' WHERE package_key='NPM:minimist';
UPDATE stg.osv_range_event SET fixed='2.0.0-beta.2' WHERE package_key='NPM:minimist' AND fixed IS NOT NULL;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM mart.v_first_fix WHERE package_key='NPM:minimist' AND version_used='2.0.0-beta.1'
                 AND first_fixed_version='2.0.0-beta.2') THEN
    RAISE EXCEPTION 'The later prerelease fix was discarded';
  END IF;
  RAISE NOTICE 'PASS: a later prerelease remains an available fix';
END $$;
ROLLBACK TO prerelease_fix;

-- Simulate a run pinned yesterday and retried after the day changed.
INSERT INTO ops.snapshot_context(run_id,snapshot_date,observed_on)
VALUES ('REG-MIDNIGHT',current_date-1,current_date-1);
DO $$ BEGIN
  IF mart.resolve_snapshot('REG-MIDNIGHT','') <> current_date-1 OR
     mart.observation_date('REG-MIDNIGHT') <> current_date-1 THEN
    RAISE EXCEPTION 'A retry changed its snapshot/observation date';
  END IF;
  BEGIN
    PERFORM mart.resolve_snapshot('REG-MIDNIGHT',current_date::text);
    RAISE EXCEPTION 'A conflicting explicit date was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  RAISE NOTICE 'PASS: run dates survive midnight and reject conflicting parameters';
END $$;
ROLLBACK;
