param([string]$RunId = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    $id = Resolve-DemoRunId $RunId
    $snapshot = Get-DemoSnapshot $id
    $dateSk = [int]$snapshot.date_sk
    Write-Host "Pipeline results: RUN_ID=$id; snapshot=$($snapshot.snapshot_date)"
    Invoke-DemoSql -Query @"
SELECT run_id,snapshot_date,observed_on FROM ops.snapshot_context WHERE run_id='$id';
SELECT pipeline_name,status,rows_processed,rows_rejected,started_at,completed_at
FROM ops.pipeline_runs WHERE run_ref='$id' ORDER BY run_id;
SELECT 'raw_payloads' AS metric,count(*) AS rows FROM raw.api_response
UNION ALL SELECT 'applications',count(DISTINCT project_id) FROM stg.manifest_dependency
UNION ALL SELECT 'manifest_dependencies',count(*) FROM stg.manifest_dependency
UNION ALL SELECT 'staging_tables',count(*) FROM information_schema.tables WHERE table_schema='stg' AND table_type='BASE TABLE'
UNION ALL SELECT 'dependency_snapshot',count(*) FROM mart.fact_dependency_snapshot WHERE date_sk=$dateSk
UNION ALL SELECT 'vulnerability_exposure',count(*) FROM mart.fact_vulnerability_exposure WHERE date_sk=$dateSk
UNION ALL SELECT 'release',count(*) FROM mart.fact_release
UNION ALL SELECT 'repo_health_snapshot',count(*) FROM mart.fact_repo_health_snapshot WHERE date_sk=$dateSk
UNION ALL SELECT 'semantic_views',count(*) FROM pg_views WHERE schemaname='semantic';
SELECT workflow,step,rows_in,rows_out,rows_rejected,data_version
FROM ops.step_log WHERE run_id='$id' ORDER BY step_log_id;
"@
    Write-Host 'Snapshot facts are date-filtered; releases/raw are not snapshot facts.'
    Write-Host 'wf_02/wf_03 success is visible in Hop CLI; per-workflow DB logs currently start at wf_04.'
}
