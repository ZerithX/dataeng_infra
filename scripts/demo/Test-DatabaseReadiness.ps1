# Verify installed SQL and nonempty raw input before the presentation pipeline.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Assert-DemoDocker
    Assert-DemoDatabaseReady -RequireRaw
    Invoke-DemoSql -Query @'
SELECT current_database(),current_setting('TimeZone') AS timezone;
SELECT count(*) AS raw_payloads FROM raw.api_response;
SELECT to_regprocedure('mart.refresh_facts(text,date)') AS fact_loader,
       to_regprocedure('mart.resolve_snapshot(text,text)') AS snapshot_helper;
'@
    Write-Host 'PASS: latest SQL and raw input are ready.'
}
