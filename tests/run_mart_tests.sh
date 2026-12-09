#!/usr/bin/env bash
# Runtime tests on a throw-away sample database. Needs: lab up core.
# From the repo root (Git Bash / Linux): bash tests/run_mart_tests.sh
# Prepared with AI assistance (Claude); reviewed and owned by the group.
set -euo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
source tests/mart_test_helpers.sh
DB="labtest_mart_$(date -u +%Y%m%d%H%M%S)_$$"
PASS=0; FAIL=0; CREATED=0
LOG=$(mktemp)
cleanup() {
  local status=$?
  if [[ $CREATED -eq 1 ]]; then
    docker compose exec -T postgres psql -q -U labuser -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE $DB" || status=1
  fi
  rm -f "$LOG"
  return "$status"
}
trap cleanup EXIT

psql_() { docker compose exec -T postgres psql -X -U labuser -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
val() { psql_ -Atq -c "$1" | tr -d '\r'; }
wf() {
  docker compose exec -T -u abc workbench hop-run -j capstone-local -e docker-local -r local \
    -f "/config/workspace/hop-project/workflows/$2.hwf" -p "RUN_ID=$1,LAB_DB_NAME=$DB${3:-}" > "$LOG" 2>&1
}
runs() {
  local id=$1 extra=$2 w; shift 2
  for w in "$@"; do
    wf "$id" "$w" "$extra" || { echo "    $w failed:"; cat "$LOG"; return 1; }
  done
}
load() {
  docker compose exec -T -u abc -e LAB_DB_NAME="$DB" workbench python /config/workspace/python/load_sample_to_raw.py /config/workspace/data/dep_sample \
    | tr -d '\r' | sed 's/^SAMPLE-[^:]*: //' | tail -1
}
verify() {
  docker compose exec -T -u abc -e LAB_DB_NAME="$DB" workbench python /config/workspace/python/verify_kpis.py
}
COUNTS="SELECT concat_ws('/', (SELECT count(*) FROM mart.fact_dependency_snapshot), (SELECT count(*) FROM mart.fact_vulnerability_exposure), (SELECT count(*) FROM mart.dim_package), (SELECT count(*) FROM mart.fact_release))"
REC="SELECT string_agg(check_id || ' ' || scope_key || ' ' || status, '; ' ORDER BY check_id, scope_key) FROM ops.reconciliation WHERE status <> 'PASS' AND check_id IN ('REC-ROW-01','REC-SUM-01') AND run_id = "

echo "Mart tests $(date -u +%Y-%m-%dT%H:%M:%SZ), commit $(git rev-parse --short HEAD)$(git diff --quiet HEAD || echo '+uncommitted'), database $DB"
must docker compose exec -T postgres psql -q -U labuser -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE $DB"
CREATED=1
must apply_sql

check_value TEST-04 'Sample loaded for the first time' '344 payloads read, 344 new rows in raw.api_response' load
check_value TEST-04 'Second load inserts nothing' '344 payloads read, 0 new rows in raw.api_response' load
# Use yesterday for the first facts; the later licence change is observed today.
DAY=$(val 'SELECT current_date - 1')
TODAY=$(val 'SELECT current_date')
EXTRA=",SNAPSHOT_DATE=$DAY"
must runs T1 "$EXTRA" wf_02_raw_to_stg wf_03_stg_to_mdm wf_04_dq_quality_gate wf_05_stg_to_mart wf_06_reconcile
check TEST-12 'wf_02..wf_06 from an empty database' 0 0
check_value TEST-04 'Second staging refresh changes 0 rows' 0 val 'SELECT sum(rows_changed) FROM stg.refresh_all()'
check_value TEST-05 'Advisory cross-check' 'REC-ADV-01 EXCEPTION 4; REC-ADV-01 FAIL 1; REC-ADV-01 PASS 15' \
  val "SELECT string_agg(check_id || ' ' || status || ' ' || n, '; ' ORDER BY check_id, status) FROM (SELECT check_id,status,count(*) n FROM ops.reconciliation WHERE run_id='T1' AND check_id='REC-ADV-01' GROUP BY 1,2) x"
check_value TEST-05 'Alias merge' '265 -> 178' val "SELECT expected || ' -> ' || actual FROM ops.reconciliation WHERE run_id='T1' AND check_id='REC-VUL-01'"
check_value REC-01 'Staging = mart, nothing unexplained' '' val "$REC 'T1'"
check_exit KPI 'Complete KPI-01/03/06 matrix equals the recomputation from raw JSON' 0 verify
check_value TEST-18 'KEV catalog and EPSS scores staged, DQ-KEV-01/DQ-EPSS-01 pass' '1805 1805 179 179' \
  val "SELECT string_agg(checked_rows || ' ' || passed_rows, ' ' ORDER BY rule_id DESC) FROM dq.scorecard WHERE run_id='T1' AND rule_id IN ('DQ-KEV-01','DQ-EPSS-01')"
check_value TEST-18 'Known exploited CVE-2023-4863 (pillow) is flagged in the mart' 't' \
  val "SELECT bool_and(in_kev) FROM semantic.v_fix_queue WHERE vuln_key='CVE-2023-4863'"
check_value TEST-18 'EPSS coverage: the unscored CVE is the rejected CVE-2023-5129' 'EXCEPTION not scored: CVE-2023-5129' \
  val "SELECT status || ' ' || note FROM ops.reconciliation WHERE run_id='T1' AND check_id='REC-EPSS-01'"

check_queries TEST-09 'pillow: semantic queue = distinct CVE/ids in staging' \
  "SELECT count(DISTINCT COALESCE((SELECT min(a.alias) FROM stg.osv_alias a WHERE a.vuln_id=e.vuln_id AND a.alias LIKE 'CVE-%'), e.vuln_id)) FROM stg.osv_exposure e WHERE package_key='PYPI:pillow'" \
  "SELECT count(*) FROM semantic.v_fix_queue WHERE package='PYPI:pillow'"
check_queries TEST-10 'minimist libyears uses registry release dates' \
  "SELECT round((extract(epoch FROM (SELECT released_at_utc FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.8') - (SELECT released_at_utc FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.5'))/86400/365.25)::numeric,4)" \
  "SELECT libyears FROM mart.fact_dependency_snapshot f JOIN mart.dim_package_version v USING (package_version_sk) WHERE v.package_bk='NPM:minimist'"
check_queries TEST-11 'minimist patch lag uses the snapshot date' \
  "SELECT '$DAY'::date - released_at_utc::date FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.6'" \
  "SELECT patch_lag_days FROM semantic.v_fix_queue WHERE package='NPM:minimist' AND vuln_key='CVE-2021-44906'"

before=$(val "$COUNTS")
must runs T2 "$EXTRA" wf_05_stg_to_mart
check_value TEST-13 'Successful same-date rerun keeps fact/dimension counts' "$before" val "$COUNTS"

must psql_ -q -c "UPDATE stg.manifest_dependency SET version_used='99.0.0' WHERE package_key='PYPI:flask'"
check_exit TEST-06 'NEGATIVE invalid version fails the quality gate' 1 wf T3 wf_04_dq_quality_gate
check_value TEST-06 'Quarantine survives the failed workflow' 'py-campus-app|PYPI:flask@99.0.0 CRITICAL OPEN' \
  val "SELECT business_key || ' ' || severity || ' ' || resolution_status FROM dq.quarantine WHERE rule_id='DQ-VER-01'"
check_value TEST-06 'Failed run is recorded' FAILED val "SELECT status FROM ops.pipeline_runs WHERE run_ref='T3'"
must runs T3 "$EXTRA" wf_05_stg_to_mart wf_06_reconcile
check_value TEST-06 'Quarantined row stays out and the delta is explained' 'REC-ROW-01 py-campus-app EXCEPTION' val "$REC 'T3'"

must psql_ -q -c "UPDATE stg.manifest_dependency SET version_used='1.1.2' WHERE package_key='PYPI:flask'" \
  -c "UPDATE dq.quarantine SET resolution_status='REPROCESSED',resolved_at=now(),resolution_note='version corrected' WHERE rule_id='DQ-VER-01'"
must runs T4 "$EXTRA" wf_04_dq_quality_gate wf_05_stg_to_mart wf_06_reconcile
check_value TEST-14 'Recovery restores the facts' "$before" val "$COUNTS"

# SQL regression fixtures are rolled back inside their own transaction.
check_exit REG-SQL 'NULL dates, duplicate releases, prerelease fixes, run dates, KEV/EPSS priority' 0 \
  psql_ -q < tests/mart_regressions.sql

must psql_ -q -c "UPDATE stg.npm_package SET license='Apache-2.0' WHERE package_key='NPM:axios'"
must runs T5 ",SNAPSHOT_DATE=$TODAY" wf_05_stg_to_mart
check_value TEST-15 'Observed licence change opens SCD2 version 2' 'v1 MIT false; v2 Apache-2.0 true' \
  val "SELECT string_agg('v' || version || ' ' || license || ' ' || is_current,'; ' ORDER BY version) FROM mart.dim_package WHERE package_bk='NPM:axios'"
check_value TEST-15 'Old facts retain their licence, new facts use the new one' 'MIT; Apache-2.0' \
  val "SELECT string_agg(k.license,'; ' ORDER BY f.date_sk) FROM mart.fact_dependency_snapshot f JOIN mart.dim_package k USING(package_sk) WHERE k.package_bk='NPM:axios'"
must runs T5_BACKFILL "$EXTRA" wf_05_stg_to_mart wf_06_reconcile
check_value REG-SCD 'Backfill after a licence change preserves the two SCD versions' 2 \
  val "SELECT count(*) FROM mart.dim_package WHERE package_bk='NPM:axios'"
check_value REG-SCD 'Backfilled facts still use the historically valid licence' 'MIT; Apache-2.0' \
  val "SELECT string_agg(k.license,'; ' ORDER BY f.date_sk) FROM mart.fact_dependency_snapshot f JOIN mart.dim_package k USING(package_sk) WHERE k.package_bk='NPM:axios'"

must psql_ -q -c "DELETE FROM mart.fact_dependency_snapshot f USING mart.dim_package k WHERE k.package_sk=f.package_sk AND k.package_bk='NPM:lodash' AND f.date_sk=mart.date_sk('$DAY')"
check_exit TEST-16 'NEGATIVE missing fact fails reconciliation' 1 wf T6 wf_06_reconcile "$EXTRA"
check_value TEST-16 'Both reconciliation rules detect the missing fact' 'REC-ROW-01 js-shop-web FAIL; REC-SUM-01 js-shop-web FAIL' val "$REC 'T6'"

check_value TEST-01 'analyst_ro on raw' 'permission denied for schema raw' access_result analyst_ro raw.api_response
check_value TEST-01 'analyst_ro on mart' 'permission denied for schema mart' access_result analyst_ro mart.fact_dependency_snapshot
check_value TEST-02 'analyst_ro can SELECT semantic' allowed access_result analyst_ro semantic.v_kpi
check_value TEST-03 'dep_loader on stg' 'permission denied for schema stg' access_result dep_loader stg.osv_exposure

before=$(val "$COUNTS")
must apply_sql
check_value TEST-17 'Successful SQL reapplication keeps the data' "$before" val "$COUNTS"
# Lockfile ingestion through Hop (file path) and the four parsers, on synthetic fixtures. Runs last:
# it adds four applications. GitHub applications are switched off so the test stays offline.
must psql_ -q -c "UPDATE ops.app_inventory SET active = false WHERE source_kind = 'GITHUB'"
MAN=",MANIFEST_DIR=/config/workspace/data/manifests/fixtures"
check_exit TEST-19 'wf_01_repo_to_raw_manifest reads the fixture lockfiles' 0 wf MAN1 wf_01_repo_to_raw_manifest "$MAN"
check_value TEST-19 'Six fixture files land in raw (text formats kept as text)' '6 files, 2 as text' \
  val "SELECT count(*) || ' files, ' || count(*) FILTER (WHERE payload ? 'raw_text') || ' as text' FROM raw.api_response WHERE source_system='MANIFEST' AND run_id='MAN1'"
check_exit TEST-19 'Second run of the same files' 0 wf MAN2 wf_01_repo_to_raw_manifest "$MAN"
check_value TEST-19 'Second run adds no raw row' '0' \
  val "SELECT count(*) FROM raw.api_response WHERE source_system='MANIFEST' AND run_id='MAN2'"
must psql_ -q -c "SELECT * FROM stg.refresh_all()"
LOCK="SELECT string_agg(package_key || ' ' || version_used || ' ' || CASE WHEN is_dev THEN 'dev' ELSE 'run' END || ' ' || CASE WHEN is_direct THEN 'direct' ELSE 'trans' END, '; ' ORDER BY package_key COLLATE \"C\", version_used COLLATE \"C\") FROM stg.manifest_dependency WHERE project_id = "
check_value TEST-20 'package-lock.json: dev flag, nested version, alias, git and workspace entries' \
  'NPM:express 4.17.1 run direct; NPM:jest 29.0.0 dev direct; NPM:qs 6.11.0 dev trans; NPM:qs 6.7.0 run trans; NPM:string-width 4.2.3 run trans' \
  val "$LOCK 'fixture-npm-01'"
check_value TEST-20 'Pipfile.lock + Pipfile: develop-only is dev, Pipfile decides direct' \
  'PYPI:click 7.1.2 run trans; PYPI:flask 1.1.2 run direct; PYPI:pytest 6.0.0 dev direct' val "$LOCK 'fixture-pip-01'"
check_value TEST-20 'composer.lock + composer.json: packages-dev is dev, require decides direct' \
  'PACKAGIST:laravel/framework 5.5.0 run direct; PACKAGIST:phpunit/phpunit 6.5.0 dev direct; PACKAGIST:symfony/console 3.4.0 run trans' val "$LOCK 'fixture-php-01'"
check_value TEST-20 'bun.lock: trailing commas, npm alias, nested key, dev reachability' \
  'NPM:@types/node 20.1.0 dev direct; NPM:axios 0.21.1 run direct; NPM:esbuild 0.19.12 dev trans; NPM:follow-redirects 1.14.0 run trans; NPM:lodash 4.17.15 run direct; NPM:lodash 4.17.21 dev trans; NPM:minimist 1.2.5 run direct; NPM:tricky 1.0.0 dev trans; NPM:undici-types 5.26.5 dev trans; NPM:vite 5.0.0 dev direct' \
  val "$LOCK 'fixture-bun-01'"
check_value TEST-20 'Entries not on a registry are reported, one per fixture (DQ-MAN-01)' \
  'fixture-bun-01 1; fixture-npm-01 1; fixture-php-01 1; fixture-pip-01 1' \
  val "SELECT string_agg(project_id || ' ' || n, '; ' ORDER BY project_id) FROM (SELECT project_id, count(*) n FROM stg.v_manifest_unresolved WHERE project_id LIKE 'fixture-%' GROUP BY 1) x"
must psql_ -q -c "INSERT INTO ops.file_landing VALUES ('MAN3', '/x/manifests/private/Bad Name/bun.lock', '{}')" \
  -c "SELECT ops.stage_manifest_files('MAN3')"
check_value TEST-20 'NEGATIVE an unsupported folder name is rejected (HTTP 422)' '422' \
  val "SELECT http_status FROM ops.ingest_landing WHERE run_id='MAN3'"

echo "RESULT: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
