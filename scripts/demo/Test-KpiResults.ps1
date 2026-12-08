param([string]$RunId = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    $id = Resolve-DemoRunId $RunId
    $snapshot = Get-DemoSnapshot $id
    Assert-DemoCompletedRun $id
    $dateSk = [int]$snapshot.date_sk
    $newer = Invoke-DemoSql -Scalar -Query "SELECT count(*) FROM semantic.v_kpi WHERE mart.date_sk(snapshot_date)>$dateSk;"
    if ([long]$newer -gt 0) {
        throw 'The raw verifier reads latest snapshots. Use the latest completed run, or inspect history with Show-KpiResults.ps1.'
    }
    Write-Host "Independent raw comparison for latest completed RUN_ID=$id"
    Invoke-DemoCompose -Arguments @('exec','-T','--interactive=false','-u','abc','-e','LAB_DB_NAME=labdata',
        '-e','PGOPTIONS=-c default_transaction_read_only=on','workbench','python','/config/workspace/python/verify_kpis.py')
    Write-Host 'PASS: all expected application/KPI-01,03,06 comparisons matched; KPI-02,04,05 have a separate validation scope.'
}
