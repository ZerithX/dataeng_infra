# Optional live refresh, separate from the sample-based presentation.
param(
    [ValidateSet('all','registry','osv','depsdev','github','PYPI','NPM','PACKAGIST')][string]$Source = 'PYPI',
    [string]$RunId = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    Assert-DemoDatabaseReady -RequireRaw
    if (-not $RunId) { $RunId = 'INGEST-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssfffZ') }
    $RunId = Test-DemoRunId $RunId
    Write-Host "Live source=$Source; RUN_ID=$RunId"
    Invoke-DemoLab -Command ingest -Module $Source -RunId $RunId
    Write-Host 'API responses updated. Run Invoke-RawToMart.ps1 before comparing current KPIs.'
}
