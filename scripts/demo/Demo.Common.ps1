# Shared demo helpers. Dot-source from the entry scripts; no commands run on import.
Set-StrictMode -Version Latest
$script:DemoRepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Invoke-InDemoRepository([scriptblock]$Action) {
    Push-Location $script:DemoRepoRoot
    try { & $Action } finally { Pop-Location }
}

function Invoke-DemoCommand {
    param([string]$FilePath, [string[]]$Arguments)
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$FilePath failed (exit $LASTEXITCODE)." }
}

function Invoke-DemoCompose([string[]]$Arguments) {
    $previous = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        Invoke-DemoCommand -FilePath docker -Arguments (@('compose', '-f', (Join-Path $script:DemoRepoRoot 'compose.yaml')) + $Arguments)
    } finally { [Console]::OutputEncoding = $previous }
}

function Invoke-DemoLab {
    param([string]$Command, [string]$Module = 'core', [string]$RunId = '')
    & (Join-Path $script:DemoRepoRoot 'scripts/lab.ps1') -Command $Command -Module $Module -RunId $RunId
}

function Assert-DemoDocker {
    if (-not (Test-Path -LiteralPath (Join-Path $script:DemoRepoRoot '.env'))) {
        throw 'Missing .env. For a new environment run scripts/lab.ps1 init; see README for existing volumes.'
    }
    Invoke-DemoCommand -FilePath docker -Arguments @('info', '--format', '{{.ServerVersion}}')
}

function Invoke-DemoSql {
    param([string]$Query, [switch]$Scalar)
    $arguments = @('exec', '-T', '--interactive=false', 'postgres', 'psql', '-X', '-q', '-P', 'pager=off',
                   '-v', 'ON_ERROR_STOP=1', '-U', 'labuser', '-d', 'labdata')
    if ($Scalar) { $arguments += '-At' }
    $arguments += @('-c', "BEGIN TRANSACTION READ ONLY; $Query COMMIT;")
    if ($Scalar) {
        return ((@(Invoke-DemoCompose -Arguments $arguments) -join "`n").Trim())
    }
    Invoke-DemoCompose -Arguments $arguments
}

function Assert-DemoDatabaseReady([switch]$RequireRaw) {
    $ready = Invoke-DemoSql -Scalar -Query @"
SELECT to_regprocedure('mart.refresh_facts(text,date)') IS NOT NULL
   AND to_regprocedure('mart.resolve_snapshot(text,text)') IS NOT NULL
   AND to_regclass('ops.snapshot_context') IS NOT NULL
   AND (SELECT count(*) FROM pg_views WHERE schemaname='semantic') = 7;
"@
    if ($ready -ne 't') { throw 'Latest SQL is missing. Run scripts/demo/Deploy-DatabaseSql.ps1 first.' }
    if ($RequireRaw) {
        $count = Invoke-DemoSql -Scalar -Query 'SELECT count(*) FROM raw.api_response;'
        if ([long]$count -eq 0) { throw 'Raw is empty. Run scripts/demo/Load-SampleData.ps1 or ingest API data first.' }
    }
}

function Test-DemoRunId([string]$RunId) {
    if ($RunId -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:+@-]{0,127}$') {
        throw 'Invalid RunId: use 1-128 letters/digits or _.:+@-; commas, quotes and spaces are not allowed.'
    }
    return $RunId
}

function Get-DemoProjectName {
    $config = (@(Invoke-DemoCompose -Arguments @('config', '--format', 'json')) -join "`n") | ConvertFrom-Json
    return [string]$config.name
}

function Get-DemoStatePath {
    return Join-Path $script:DemoRepoRoot 'workspace/evidence/demo-run.json'
}

function Save-DemoRunState {
    param([string]$RunId, [string]$Status, [string]$Workflow, [string]$StartedAt)
    $null = Test-DemoRunId $RunId
    $path = Get-DemoStatePath
    $parent = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $state = [ordered]@{
        version = 1; run_id = $RunId; status = $Status; last_workflow = $Workflow
        database = 'labdata'; project = Get-DemoProjectName
        started_at = $StartedAt; updated_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::WriteAllText($temporary, ($state | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $temporary -Destination $path -Force
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Resolve-DemoRunId([string]$RunId) {
    if ($RunId) { return Test-DemoRunId $RunId }
    $path = Get-DemoStatePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw 'No saved demo run. Run Invoke-RawToMart.ps1 first, or pass -RunId explicitly.'
    }
    $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    foreach ($property in @('version', 'run_id', 'status', 'last_workflow', 'database', 'project')) {
        if (-not $state.PSObject.Properties[$property]) { throw 'Invalid demo-run.json; required fields are missing.' }
    }
    if ($state.version -ne 1 -or $state.database -ne 'labdata' -or $state.project -ne (Get-DemoProjectName)) {
        throw 'Saved run belongs to another database/Compose project. Pass -RunId explicitly or start a new demo run.'
    }
    if ($state.status -ne 'SUCCESS') { Write-Warning "Saved run $($state.run_id) is $($state.status) at $($state.last_workflow); showing that run, not an older success." }
    return Test-DemoRunId ([string]$state.run_id)
}

function Get-DemoSnapshot([string]$RunId) {
    $null = Test-DemoRunId $RunId
    $json = Invoke-DemoSql -Scalar -Query "SELECT json_build_object('run_id',run_id,'snapshot_date',snapshot_date,'date_sk',mart.date_sk(snapshot_date)) FROM ops.snapshot_context WHERE run_id='$RunId';"
    if (-not $json) { throw "Run $RunId has no snapshot context. Check its workflow/DQ results first." }
    return $json | ConvertFrom-Json
}

function Assert-DemoCompletedRun {
    param([string]$RunId, [switch]$IgnoreSavedState)
    $null = Test-DemoRunId $RunId
    $path = Get-DemoStatePath
    if (-not $IgnoreSavedState -and (Test-Path -LiteralPath $path)) {
        $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($state.run_id -eq $RunId -and $state.project -eq (Get-DemoProjectName) -and $state.status -ne 'SUCCESS') {
            throw "Saved attempt for $RunId is $($state.status). Older database logs cannot prove this attempt succeeded."
        }
    }
    $result = Invoke-DemoSql -Scalar -Query @"
WITH latest AS (
  SELECT DISTINCT ON (pipeline_name) pipeline_name,status FROM ops.pipeline_runs
  WHERE run_ref='$RunId' AND pipeline_name IN ('wf_04_dq_quality_gate','wf_05_stg_to_mart','wf_06_reconcile')
  ORDER BY pipeline_name,run_id DESC
) SELECT json_build_object('checked',count(*),'passed',count(*) FILTER(WHERE status='SUCCESS')) FROM latest;
"@ | ConvertFrom-Json
    if ($result.checked -ne 3 -or $result.passed -ne 3) {
        throw "Run $RunId is incomplete or failed. Check Show-PipelineResults.ps1 and Show-DataQuality.ps1."
    }
}

function Find-DemoBash([string]$BashExecutable) {
    if ($BashExecutable) { return (Get-Command $BashExecutable -CommandType Application -ErrorAction Stop).Source }
    if ($env:OS -ne 'Windows_NT') { return (Get-Command bash -CommandType Application -ErrorAction Stop).Source }
    $candidates = @()
    foreach ($folder in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($folder) { $candidates += Join-Path $folder 'Git/bin/bash.exe'; $candidates += Join-Path $folder 'Programs/Git/bin/bash.exe' }
    }
    $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($git) {
        $folder = Split-Path -Parent $git.Source
        foreach ($level in 1..3) {
            $candidates += Join-Path $folder 'bin/bash.exe'
            $folder = Split-Path -Parent $folder
        }
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    throw 'Git Bash was not found. Install Git for Windows or pass -BashExecutable with the bash executable path.'
}

function Invoke-DemoBash {
    param([string]$Script, [string]$BashExecutable)
    Invoke-DemoCommand -FilePath (Find-DemoBash $BashExecutable) -Arguments @($Script)
}
