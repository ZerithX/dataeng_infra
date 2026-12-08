param([string]$PythonExecutable = 'python')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Invoke-DemoCommand -FilePath $PythonExecutable -Arguments @('-B', 'tests/validate_package.py')
}
