param([string]$RunId = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    $id = Resolve-DemoRunId $RunId
    Write-Host "Quality, reconciliation and freshness: RUN_ID=$id"
    Invoke-DemoSql -Query @"
SELECT s.rule_id,r.severity,s.checked_rows,s.checked_rows-s.passed_rows AS failed_rows,s.pass_pct
FROM dq.scorecard s JOIN dq.rule_catalog r USING(rule_id) WHERE s.run_id='$id' ORDER BY s.rule_id;
SELECT check_id,count(*) FILTER(WHERE status='PASS') AS pass_count,
       count(*) FILTER(WHERE status='FAIL') AS fail_count,count(*) FILTER(WHERE status='EXCEPTION') AS exception_count
FROM ops.reconciliation WHERE run_id='$id' GROUP BY check_id ORDER BY check_id;
SELECT check_id,scope_key,status,expected,actual,note FROM ops.reconciliation
WHERE run_id='$id' AND status<>'PASS' ORDER BY check_id,scope_key;
SELECT source_system,last_success_at,age_hours,slo_status FROM ops.freshness_log
WHERE run_id='$id' ORDER BY source_system;
"@
    $quality = Invoke-DemoSql -Scalar -Query @"
SELECT json_build_object('checked',count(*),'critical_failed',
  COALESCE(sum(s.checked_rows-s.passed_rows) FILTER(WHERE r.severity='CRITICAL'),0))
FROM dq.scorecard s JOIN dq.rule_catalog r USING(rule_id) WHERE s.run_id='$id';
"@ | ConvertFrom-Json
    if ($quality.checked -eq 0) { throw "No DQ results for $id; the run did not reach quality checks." }
    if ($quality.critical_failed -gt 0) { throw "Run $id has $($quality.critical_failed) failed CRITICAL rows." }
    Write-Host 'DQ has no failed CRITICAL rows. Read source discrepancies and freshness separately.'
}
