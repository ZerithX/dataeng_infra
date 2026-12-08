param([string]$PythonExecutable = 'python')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Demo.Common.ps1')
Invoke-InDemoRepository {
    Invoke-DemoCommand -FilePath $PythonExecutable -Arguments @('-B', '-m', 'unittest', 'discover', '-s', 'tests', '-p', 'test_*.py')
}
