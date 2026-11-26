param([string]$BashExecutable = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Invoke-DemoBash -Script 'tests/test_mart_test_helpers.sh' -BashExecutable $BashExecutable
}
