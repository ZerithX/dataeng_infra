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
echo "RESULT: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
