# Focused helper regressions. No Docker calls or changes to the real run context.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/demo/Demo.Common.ps1')
$originalRoot = $script:DemoRepoRoot
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('opencode/demo-helper-tests-' + [guid]::NewGuid().ToString('N'))
$passed = 0
function Expect-Failure([scriptblock]$Action, [string]$Expected) {
    try { & $Action } catch {
        if ($_.Exception.Message -like "*$Expected*") { return }
        throw
    }
    throw "Expected failure containing: $Expected"
}
try {
    $script:DemoRepoRoot = $testRoot
    function Get-DemoProjectName { return 'demo-test-project' }
    foreach ($invalid in @('', "bad'quote", 'bad,parameter', 'bad space')) {
        Expect-Failure { Test-DemoRunId $invalid } 'Invalid RunId'
        $passed++
    }
    Expect-Failure { Resolve-DemoRunId '' } 'No saved demo run'
    $passed++
    Save-DemoRunState -RunId 'DEMO-OLD' -Status SUCCESS -Workflow 'wf_06_reconcile' -StartedAt '2026-11-26T00:00:00Z'
    Save-DemoRunState -RunId 'DEMO-FAILED' -Status FAILED -Workflow 'wf_04_dq_quality_gate' -StartedAt '2026-11-26T01:00:00Z'
    if ((Resolve-DemoRunId '') -ne 'DEMO-FAILED') { throw 'Failed run was replaced by an older success.' }
    $passed++
    Expect-Failure { Assert-DemoCompletedRun 'DEMO-FAILED' } 'Older database logs cannot prove'
    $passed++
    if ((Resolve-DemoRunId 'DEPLOY-EXPLICIT') -ne 'DEPLOY-EXPLICIT') { throw 'Explicit RunId was ignored.' }
    $passed++
    function Get-DemoProjectName { return 'another-project' }
    Expect-Failure { Resolve-DemoRunId '' } 'another database/Compose project'
    $passed++
    $powershell = (Get-Process -Id $PID).Path
    Expect-Failure { Invoke-DemoCommand -FilePath $powershell -Arguments @('-NoProfile','-Command','exit 7') } 'exit 7'
    $passed++
    Write-Host "Demo helper regressions: $passed passed, 0 failed."
} finally {
    $script:DemoRepoRoot = $originalRoot
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
