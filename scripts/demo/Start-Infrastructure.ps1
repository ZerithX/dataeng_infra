# Start the core lab services and register/check Apache Hop.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    Invoke-DemoLab -Command up
    Invoke-DemoLab -Command hop-setup
    Invoke-DemoLab -Command status
    Invoke-DemoLab -Command preflight
    Write-Host 'Core startup completed. Check database/input readiness with Test-DatabaseReadiness.ps1.'
}
