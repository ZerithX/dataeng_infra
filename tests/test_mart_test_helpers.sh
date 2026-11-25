#!/usr/bin/env bash
# No Docker: reproduce the false positives with commands that actually fail.
set -euo pipefail
cd "$(dirname "$0")/.."
source tests/mart_test_helpers.sh
PASS=0; FAIL=0

check_value REG-ASSERT 'A failed rerun cannot pass an unchanged-count assertion' 20 bash -c 'echo 20; exit 1' >/dev/null
[[ $FAIL -eq 1 ]] || exit 1

psql_() { echo 'ERROR: permission denied for view v_kpi' >&2; return 1; }
[[ $(access_result analyst_ro semantic.v_kpi) == 'permission denied for view v_kpi' ]]
check_value REG-ACCESS 'Denied SELECT cannot pass the positive access test' allowed access_result analyst_ro semantic.v_kpi >/dev/null
[[ $FAIL -eq 2 ]] || exit 1

psql_() { echo 'connection refused' >&2; return 1; }
if access_result analyst_ro semantic.v_kpi >/dev/null; then exit 1; fi

psql_() { echo 'ERROR: permission denied for schema raw' >&2; return 1; }
[[ $(access_result analyst_ro raw.api_response) == 'permission denied for schema raw' ]]
psql_() { echo 9; }
[[ $(access_result analyst_ro semantic.v_kpi) == allowed ]]

psql_() { return 1; }
if apply_sql >/dev/null 2>&1; then exit 1; fi
if (must apply_sql; echo 'unexpected success') >/dev/null 2>&1; then exit 1; fi

echo 'Assertion regressions: PASS (failed command, view/schema denial, connection error, SQL reapply)'
