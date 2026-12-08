# Back up the existing labdata database, then apply the latest SQL definitions.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    $previous = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        Invoke-DemoLab -Command backup
    } finally { [Console]::OutputEncoding = $previous }
    Invoke-DemoLab -Command apply-sql
    Assert-DemoDatabaseReady
    Write-Host 'SQL deployment verified. Input loading and mart processing are separate steps.'
}
