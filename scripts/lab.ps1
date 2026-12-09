# Dependency Risk Mart lab - Windows PowerShell 5.1+ / PowerShell 7. Linux / Git Bash: scripts/lab.sh (same commands).
param(
  [Parameter(Position=0)][string]$Command = 'help',
  [Parameter(Position=1)][string]$Module = 'core',
  [Parameter(Position=2)][string]$RunId = ''
)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$Profiles = @('--profile','orchestration','--profile','bi')
$Wf = '/config/workspace/hop-project/workflows'
Push-Location $Root
try {
  function Get-Secret {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 24
    $rng.GetBytes($buf)
    $rng.Dispose()
    return ([BitConverter]::ToString($buf)).Replace('-','').ToLowerInvariant()
  }
  function Compose([string[]]$Parameters) {
    & docker @(@('compose','-f','compose.yaml') + $Parameters)
    if ($LASTEXITCODE -ne 0) { throw "docker compose failed ($LASTEXITCODE): $($Parameters -join ' ')" }
  }
  function Psql([string[]]$Parameters) {
    Compose (@('exec','-T','postgres','psql','-v','ON_ERROR_STOP=1','-U','labuser','-d','labdata') + $Parameters)
  }
  function Ensure-Ready {
    if (-not (Test-Path .env)) { throw 'Missing .env; run .\scripts\lab.ps1 init' }
    & docker info *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Docker Engine is not running' }
  }
  function Get-Services([string]$mod) {
    switch ($mod) {
      'core'          { @('postgres','workbench','cloudbeaver') }
      'orchestration' { @('airflow') }
      'bi'            { @('superset') }
      default { throw "Unknown module $mod (use core, orchestration or bi)" }
    }
  }
  switch ($Command.ToLowerInvariant()) {
    'init' {
      if (Test-Path .env) { throw 'Refusing to overwrite existing .env' }
      $new = foreach ($line in (Get-Content -LiteralPath .env.example)) {
        if ($line -match '^([^#][^=]*)=__GENERATE__$') { "$($Matches[1])=$(Get-Secret)" } else { $line }
      }
      [System.IO.File]::WriteAllLines((Join-Path $Root '.env'), [string[]]$new, (New-Object System.Text.UTF8Encoding($false)))
      Write-Host 'Created .env with generated local-only passwords. Do not commit or publish it.'
    }
    {$_ -in 'up','start'} {
      # No --build: an image is built only when it does not exist yet. Use 'build' to rebuild.
      Ensure-Ready
      Compose (@('up','-d') + (Get-Services 'core'))
      # Register the Hop project once the workbench answers (creates /config/hop-config; idempotent)
      foreach ($i in 1..30) {
        & docker compose -f compose.yaml exec -T -u abc workbench test -d /config/workspace *> $null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 2
      }
      & docker compose -f compose.yaml exec -T -u abc workbench /usr/local/bin/hop-setup *> $null
      if ($LASTEXITCODE -eq 0) {
        & docker compose -f compose.yaml exec -T -u abc workbench bash -lc 'cd /opt/hop && ./hop-conf.sh --default-project=capstone-local --default-environment=docker-local >/dev/null' *> $null
        Write-Host 'Hop project capstone-local / environment docker-local ready'
      } else { Write-Warning 'hop-setup failed; run: .\scripts\lab.ps1 hop-setup' }
      if ($Module -ne 'core') { Compose (@('--profile',$Module,'up','-d') + (Get-Services $Module)) }
    }
    'build' {
      Ensure-Ready
      if ($Module -eq 'core') { Compose @('build','workbench') } else { Compose ($Profiles + @('build',$Module)) }
    }
    'stop'  { Ensure-Ready; Compose ($Profiles + @('stop') + (Get-Services $Module)) }
    {$_ -in 'ps','status'} { Ensure-Ready; Compose ($Profiles + @('ps','-a')) }
    'preflight' {
      Ensure-Ready
      Write-Host '--- Containers ---'
      Compose @('ps')
      Write-Host '--- DepRisk objects (expected: endpoints 9, raw rows >= 0) ---'
      Psql @('-Atc',"SELECT 'endpoints ' || count(*) FROM ops.endpoint_registry; SELECT 'raw rows  ' || count(*) FROM raw.api_response; SELECT 'ingest view ' || CASE WHEN to_regclass('ops.v_ingest_request') IS NULL THEN 'MISSING: run apply-sql' ELSE 'ok' END;")
      Write-Host '--- Workbench tools ---'
      Compose @('exec','-T','workbench','bash','-lc','python --version && java -version 2>&1 | head -n 1 && test -f /opt/hop/hop-gui.sh && echo "Apache Hop: present"')
      Write-Host 'Workbench https://localhost:3001 (self-signed), CloudBeaver http://localhost:8978'
    }
    'apply-sql' {
      # Re-run every init script (all idempotent): needed when the PostgreSQL volume already existed.
      Ensure-Ready
      foreach ($f in (Get-ChildItem sql/postgres-init/*.sql | Sort-Object Name)) {
        Write-Host "== $($f.Name)"
        Psql @('-q','-f',"/docker-entrypoint-initdb.d/$($f.Name)")
      }
    }
    'hop-setup'   {
      Ensure-Ready
      Compose @('exec','-T','-u','abc','workbench','/usr/local/bin/hop-setup')
      # also in docker/workbench/hop-setup; repeated here so older images get it without a rebuild
      Compose @('exec','-T','-u','abc','workbench','bash','-lc','cd /opt/hop && ./hop-conf.sh --default-project=capstone-local --default-environment=docker-local >/dev/null')
      Write-Host 'Hop GUI default: project capstone-local, environment docker-local'
    }
    'load-sample' {
      # Feasibility sample (EV-G1-01) -> raw.api_response, for development and tests
      Ensure-Ready
      Compose @('exec','-T','-u','abc','workbench','python','/config/workspace/python/load_sample_to_raw.py','/config/workspace/data/dep_sample')
    }
    'ingest' {
      # .\scripts\lab.ps1 ingest [all|registry|osv|depsdev|github|kev|epss|manifest | SOURCE_SYSTEM e.g. PYPI or "PYPI;NPM"] [RUN_ID]
      Ensure-Ready
      $src = if ($PSBoundParameters.ContainsKey('Module')) { $Module } else { 'all' }
      $run = if ($RunId) { $RunId } else { 'MANUAL-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ') }
      Write-Host "Ingest $src as RUN_ID=$run"
      $hop = @('exec','-T','-u','abc','workbench','hop-run','-j','capstone-local','-e','docker-local','-r','local')
      if ($src -in 'all','registry','osv','depsdev','github','kev','epss','manifest') {   # per-source workflow wf_01_api_to_raw_<name>.hwf
        $file = if ($src -eq 'manifest') { 'wf_01_repo_to_raw_manifest.hwf' } else { "wf_01_api_to_raw_$src.hwf" }
        Compose ($hop + @('-f',"$Wf/$file",'-p',"RUN_ID=$run"))
      } else {                                            # generic workflow for one or more SOURCE_SYSTEMs
        Compose ($hop + @('-f',"$Wf/wf_01_api_to_raw.hwf",'-p',"RUN_ID=$run,SOURCE_SYSTEM=$src"))
      }
      Psql @('-c',"SELECT run_ref, source_system, status, message FROM ops.pipeline_runs WHERE run_ref = '$run' ORDER BY run_id")
    }
    'backup' {
      Ensure-Ready
      New-Item -ItemType Directory -Path backups -Force | Out-Null
      $file = Join-Path $Root ("backups/labdata_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.sql')
      $lines = & docker compose -f compose.yaml exec -T postgres pg_dump -U labuser -d labdata --no-owner --no-privileges
      if ($LASTEXITCODE -ne 0) { throw 'PostgreSQL dump failed' }
      [System.IO.File]::WriteAllLines($file, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
      Write-Host "Saved $file"
    }
    'logs'   { Ensure-Ready; Compose ($Profiles + @('logs','--tail=120',$Module)) }
    'shell'  { Ensure-Ready; Compose @('exec','-u','abc','workbench','bash') }
    'config' { Ensure-Ready; Compose ($Profiles + @('config','--quiet')); Write-Host 'compose.yaml OK' }
    'destroy' {
      Ensure-Ready
      $confirm = Read-Host 'Type DELETE to remove containers and ALL named volumes'
      if ($confirm -ne 'DELETE') { throw 'Cancelled' }
      Compose ($Profiles + @('down','--volumes','--remove-orphans'))
    }
    default {
      Write-Host 'Dependency Risk Mart lab - Windows PowerShell'
      Write-Host '  .\scripts\lab.ps1 init                     create .env with random passwords'
      Write-Host '  .\scripts\lab.ps1 up [core|orchestration|bi]   start (builds an image only if missing)'
      Write-Host '  .\scripts\lab.ps1 build [workbench|airflow|superset]   rebuild an image on purpose'
      Write-Host '  .\scripts\lab.ps1 stop [core|orchestration|bi]'
      Write-Host '  .\scripts\lab.ps1 status / preflight / logs <service> / shell / config'
      Write-Host '  .\scripts\lab.ps1 apply-sql                re-run sql/postgres-init/*.sql (existing volume)'
      Write-Host '  .\scripts\lab.ps1 hop-setup                register Hop project capstone-local (once)'
      Write-Host '  .\scripts\lab.ps1 load-sample              load the feasibility sample into raw'
      Write-Host '  .\scripts\lab.ps1 ingest [all|registry|osv|depsdev|github|kev|epss|manifest|PYPI] [RUN_ID]   API -> raw (default all)'
      Write-Host '  .\scripts\lab.ps1 backup'
      Write-Host '  .\scripts\lab.ps1 destroy                  DESTRUCTIVE: removes all volumes (asks DELETE)'
    }
  }
} finally { Pop-Location }
