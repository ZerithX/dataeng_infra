# Bootstrap the sample only when raw is empty, preserving existing inputs.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    Assert-DemoDatabaseReady
    $count = Invoke-DemoSql -Scalar -Query 'SELECT count(*) FROM raw.api_response;'
    if ([long]$count -gt 0) {
        Write-Host "Raw already contains $count payloads; keeping the existing dataset."
        return
    }
    Invoke-DemoLab -Command load-sample
    Assert-DemoDatabaseReady -RequireRaw
    Write-Host 'Sample archive loaded. This is not a new live API fetch.'
}
