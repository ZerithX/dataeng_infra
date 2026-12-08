param([string]$RunId = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    $id = Resolve-DemoRunId $RunId
    $snapshot = Get-DemoSnapshot $id
    Assert-DemoCompletedRun $id
    $dateSk = [int]$snapshot.date_sk
    Write-Host "KPI results: RUN_ID=$id; snapshot=$($snapshot.snapshot_date)"
    Invoke-DemoSql -Query @"
SELECT application,snapshot_date,kpi_id,kpi_name,value,unit
FROM semantic.v_kpi WHERE mart.date_sk(snapshot_date)=$dateSk ORDER BY application,kpi_id;
SELECT application,snapshot_date,
       max(value) FILTER(WHERE kpi_id='KPI-01') AS unique_production_vulnerabilities,
       max(value) FILTER(WHERE kpi_id='KPI-03') AS direct_production_libyears,
       max(value) FILTER(WHERE kpi_id='KPI-06') AS p1_pairs
FROM semantic.v_kpi WHERE mart.date_sk(snapshot_date)=$dateSk GROUP BY application,snapshot_date ORDER BY application;
SELECT p.project_bk AS application,e.priority,pv.package_bk AS package,pv.version AS version_used,
       v.vuln_key,sv.severity,e.first_fixed_version,e.patch_lag_days
FROM mart.fact_vulnerability_exposure e
JOIN mart.dim_project p USING(project_sk) JOIN mart.dim_package_version pv USING(package_version_sk)
JOIN mart.dim_vulnerability v USING(vulnerability_sk) LEFT JOIN mart.dim_severity sv USING(severity_sk)
WHERE e.date_sk=$dateSk AND e.priority='P1' ORDER BY p.project_bk,pv.package_bk,v.vuln_key LIMIT 10;
"@
    Write-Host 'NULL means unknown/not covered, not zero risk. P1 pairs are not a count of distinct vulnerabilities per application.'
}
