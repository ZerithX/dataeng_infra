# Run the existing full suite on its unique labtest_mart_* database, with cleanup.
param([string]$BashExecutable = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    Write-Host 'Integration fixtures use a temporary labtest_mart_* database; see the database name in the test output.'
    Invoke-DemoBash -Script 'tests/run_mart_tests.sh' -BashExecutable $BashExecutable
}
