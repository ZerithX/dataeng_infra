#!/usr/bin/env bash
# Runtime tests for wf_02..wf_06 and the KPIs, on a throw-away database built from the sample (EV-G1-01).
# Never touches labdata. Needs: lab up core. From the repo root (Git Bash / Linux):
#   bash tests/run_mart_tests.sh | tee docs/evidence/EV-G5-01_mart_tests.txt
# Prepared with AI assistance (Claude); reviewed and owned by the group.
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
DB=labtest_mart
PASS=0; FAIL=0

psql_()  { docker compose exec -T postgres psql -U labuser -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
val()    { psql_ -Atq -c "$1" 2>&1 | tr -d '\r'; }
wf()     { # wf <run_id> <workflow> [extra params] -> exit code
  docker compose exec -T -u abc workbench hop-run -j capstone-local -e docker-local -r local \
    -f "/config/workspace/hop-project/workflows/$2.hwf" -p "RUN_ID=$1,LAB_DB_NAME=$DB${3:-}" > /tmp/hop_test.log 2>&1
}
runs()   { local id=$1 extra=$2; shift 2; for w in "$@"; do wf "$id" "$w" "$extra" || { echo "    $w failed: $(grep -m1 ERROR /tmp/hop_test.log)"; return 1; }; done; }
check()  { # check <test id> <description> <expected> <observed>
  if [[ "$3" == "$4" ]]; then PASS=$((PASS+1)); r=PASS; else FAIL=$((FAIL+1)); r=FAIL; fi
  printf '%-5s %-9s %s\n      expected: %s\n      observed: %s\n' "$r" "$1" "$2" "$3" "$4"
}
COUNTS="SELECT concat_ws('/', (SELECT count(*) FROM mart.fact_dependency_snapshot), (SELECT count(*) FROM mart.fact_vulnerability_exposure), (SELECT count(*) FROM mart.dim_package), (SELECT count(*) FROM mart.fact_release))"
REC="SELECT string_agg(check_id || ' ' || scope_key || ' ' || status, '; ' ORDER BY check_id, scope_key) FROM ops.reconciliation WHERE status <> 'PASS' AND check_id IN ('REC-ROW-01','REC-SUM-01') AND run_id = "

echo "Mart tests $(date -u +%Y-%m-%dT%H:%M:%SZ), commit $(git rev-parse --short HEAD)$(git diff --quiet HEAD || echo '+uncommitted'), database $DB"
docker compose exec -T postgres psql -q -U labuser -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB" 2>/dev/null
for f in sql/postgres-init/*.sql; do psql_ -q -f "/docker-entrypoint-initdb.d/$(basename "$f")" > /dev/null 2>&1 || { echo "init failed: $f"; exit 1; }; done
load() { docker compose exec -T -u abc -e LAB_DB_NAME=$DB workbench python /config/workspace/python/load_sample_to_raw.py /config/workspace/data/dep_sample | tr -d '\r' | sed 's/^SAMPLE-[^:]*: //'; }

check TEST-04 "Sample loaded for the first time" "340 payloads read, 340 new rows in raw.api_response" "$(load | tail -1)"
check TEST-04 "Second load inserts nothing" "340 payloads read, 0 new rows in raw.api_response" "$(load | tail -1)"
runs T1 "" wf_02_raw_to_stg wf_03_stg_to_mdm wf_04_dq_quality_gate wf_05_stg_to_mart wf_06_reconcile; check TEST-12 "wf_02..wf_06 from an empty database" 0 $?
check TEST-04 "Second staging refresh changes 0 rows" 0 "$(val 'SELECT sum(rows_changed) FROM stg.refresh_all()')"
check TEST-05 "Alias merge and advisory cross-check" "REC-ADV-01 EXCEPTION 4; REC-ADV-01 FAIL 1; REC-ADV-01 PASS 15; 265 -> 178" \
  "$(val "SELECT string_agg(check_id || ' ' || status || ' ' || n, '; ' ORDER BY check_id, status) FROM (SELECT check_id, status, count(*) n FROM ops.reconciliation WHERE run_id='T1' AND check_id='REC-ADV-01' GROUP BY 1,2) x"); $(val "SELECT expected || ' -> ' || actual FROM ops.reconciliation WHERE run_id='T1' AND check_id='REC-VUL-01'")"
check REC-01 "Staging = mart (rows and unique_vulns), nothing unexplained" "" "$(val "$REC 'T1'")"
check KPI "KPI-01/03/06 equal the recomputation from raw JSON (9 comparisons)" 9 \
  "$(docker compose exec -T -u abc -e LAB_DB_NAME=$DB workbench python /config/workspace/python/verify_kpis.py | grep -c PASS)"

check TEST-09 "pillow 8.1.0: semantic view = distinct CVE/ids counted in staging" \
  "$(val "SELECT count(DISTINCT COALESCE((SELECT min(a.alias) FROM stg.osv_alias a WHERE a.vuln_id=e.vuln_id AND a.alias LIKE 'CVE-%'), e.vuln_id)) FROM stg.osv_exposure e WHERE package_key='PYPI:pillow'")" \
  "$(val "SELECT count(*) FROM semantic.v_fix_queue WHERE package='PYPI:pillow'")"
check TEST-10 "libyears of minimist: (release 1.2.8 - release 1.2.5) / 365.25 days" \
  "$(val "SELECT round((extract(epoch FROM (SELECT released_at_utc FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.8') - (SELECT released_at_utc FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.5'))/86400/365.25)::numeric,4)")" \
  "$(val "SELECT libyears FROM mart.fact_dependency_snapshot f JOIN mart.dim_package_version v USING (package_version_sk) WHERE v.package_bk='NPM:minimist'")"
check TEST-11 "patch lag of CVE-2021-44906 (minimist): today - release date of 1.2.6" \
  "$(val "SELECT current_date - released_at_utc::date FROM stg.npm_version_time WHERE package_key='NPM:minimist' AND version='1.2.6'")" \
  "$(val "SELECT patch_lag_days FROM semantic.v_fix_queue WHERE package='NPM:minimist' AND vuln_key='CVE-2021-44906'")"

before=$(val "$COUNTS"); runs T2 "" wf_05_stg_to_mart
check TEST-13 "Rerun of the same date: same row counts (dependency/exposure/package/release)" "$before" "$(val "$COUNTS")"

psql_ -q -c "UPDATE stg.manifest_dependency SET version_used='99.0.0' WHERE package_key='PYPI:flask'"
wf T3 wf_04_dq_quality_gate; check TEST-06 "NEGATIVE flask 99.0.0: quality gate fails" 1 $?
check TEST-06 "Quarantine row survives the failed workflow" "py-campus-app|PYPI:flask@99.0.0 CRITICAL OPEN" "$(val "SELECT business_key || ' ' || severity || ' ' || resolution_status FROM dq.quarantine WHERE rule_id='DQ-VER-01'")"
check TEST-06 "Failed run is recorded" FAILED "$(val "SELECT status FROM ops.pipeline_runs WHERE run_ref='T3'")"
runs T3 "" wf_05_stg_to_mart wf_06_reconcile
check TEST-06 "Quarantined row stays out of the mart and the delta is explained" "REC-ROW-01 py-campus-app EXCEPTION" "$(val "$REC 'T3'")"

psql_ -q -c "UPDATE stg.manifest_dependency SET version_used='1.1.2' WHERE package_key='PYPI:flask'" \
         -c "UPDATE dq.quarantine SET resolution_status='REPROCESSED', resolved_at=now(), resolution_note='version corrected to 1.1.2' WHERE rule_id='DQ-VER-01'"
runs T4 "" wf_04_dq_quality_gate wf_05_stg_to_mart wf_06_reconcile; check TEST-14 "RECOVERY flask corrected: gate, mart and reconciliation pass" 0 $?
check TEST-14 "flask is back in the mart, no delta left" "$before" "$(val "$COUNTS")"

TOMORROW=$(val "SELECT current_date + 1")
psql_ -q -c "UPDATE stg.npm_package SET license='Apache-2.0' WHERE package_key='NPM:axios'"
runs T5 ",SNAPSHOT_DATE=$TOMORROW" wf_05_stg_to_mart
check TEST-15 "SCD2: a licence change opens version 2 (simulated change on axios)" "v1 MIT false; v2 Apache-2.0 true" \
  "$(val "SELECT string_agg('v' || version || ' ' || license || ' ' || is_current, '; ' ORDER BY version) FROM mart.dim_package WHERE package_bk='NPM:axios'")"
check TEST-15 "Old facts keep the old licence, new facts get the new one" "MIT; Apache-2.0" \
  "$(val "SELECT string_agg(k.license, '; ' ORDER BY f.date_sk) FROM mart.fact_dependency_snapshot f JOIN mart.dim_package k USING (package_sk) WHERE k.package_bk='NPM:axios'")"

psql_ -q -c "DELETE FROM mart.fact_dependency_snapshot f USING mart.dim_package k WHERE k.package_sk=f.package_sk AND k.package_bk='NPM:lodash' AND f.date_sk=mart.date_sk(current_date)"
wf T6 wf_06_reconcile; check TEST-16 "NEGATIVE silent loss of one fact row: wf_06 fails" 1 $?
check TEST-16 "Both reconciliation rules see it" "REC-ROW-01 js-shop-web FAIL; REC-SUM-01 js-shop-web FAIL" "$(val "$REC 'T6'")"

denied() { local o; o=$(val "SET ROLE $1; SELECT count(*) FROM $2" || true); grep -o "permission denied for schema [a-z]*" <<< "$o" || echo allowed; }
check TEST-01 "analyst_ro on raw"      "permission denied for schema raw"  "$(denied analyst_ro raw.api_response)"
check TEST-01 "analyst_ro on mart"     "permission denied for schema mart" "$(denied analyst_ro mart.fact_dependency_snapshot)"
check TEST-02 "analyst_ro on semantic" allowed                             "$(denied analyst_ro semantic.v_kpi)"
check TEST-03 "dep_loader on stg"      "permission denied for schema stg"  "$(denied dep_loader stg.osv_exposure)"

before=$(val "$COUNTS"); for f in sql/postgres-init/*.sql; do psql_ -q -f "/docker-entrypoint-initdb.d/$(basename "$f")" > /dev/null 2>&1; done
check TEST-17 "Bootstrap SQL applied again keeps the data" "$before" "$(val "$COUNTS")"

docker compose exec -T postgres psql -q -U labuser -d postgres -c "DROP DATABASE $DB"
echo "RESULT: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
