# Process the current raw dataset. Save run context before executing, including failures.
param([string]$RunId = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    if (-not $RunId) { $RunId = 'DEMO-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssfffZ') }
    $RunId = Test-DemoRunId $RunId
    $started = (Get-Date).ToUniversalTime().ToString('o')
    $workflow = ''
    Save-DemoRunState -RunId $RunId -Status RUNNING -Workflow $workflow -StartedAt $started
    Write-Host "RUN_ID=$RunId"
    try {
        Assert-DemoDatabaseReady -RequireRaw
        foreach ($workflow in @('wf_02_raw_to_stg','wf_03_stg_to_mdm','wf_04_dq_quality_gate','wf_05_stg_to_mart','wf_06_reconcile')) {
            Save-DemoRunState -RunId $RunId -Status RUNNING -Workflow $workflow -StartedAt $started
            Invoke-DemoCompose -Arguments @('exec','-T','--interactive=false','-u','abc','workbench','hop-run',
                '-j','capstone-local','-e','docker-local','-r','local',
                '-f',"/config/workspace/hop-project/workflows/$workflow.hwf",'-p',"RUN_ID=$RunId,LAB_DB_NAME=labdata")
        }
        Assert-DemoCompletedRun -RunId $RunId -IgnoreSavedState
        Save-DemoRunState -RunId $RunId -Status SUCCESS -Workflow $workflow -StartedAt $started
        Write-Host "PASS: raw -> staging -> MDM -> DQ -> mart -> reconciliation. RUN_ID=$RunId"
        Write-Host 'The next Show/Test scripts reuse workspace/evidence/demo-run.json.'
    } catch {
        $failure = $_
        try { Save-DemoRunState -RunId $RunId -Status FAILED -Workflow $workflow -StartedAt $started }
        catch { Write-Warning 'Could not save failed-run state.' }
        throw $failure
    }
}
