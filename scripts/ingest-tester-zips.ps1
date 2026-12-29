<#
.SYNOPSIS
    Thin PowerShell wrapper for runtime/tools/frame-report/tester_ingest.py.
.DESCRIPTION
    Forwards all arguments to `python runtime/tools/frame-report/tester_ingest.py`.
    Supports both `ingest` (Fluxer tester zip-logs bundles) and `gate` (Carbon V4 A/B regression gate).
.EXAMPLE
    .\scripts\ingest-tester-zips.ps1 ingest .\tester-zips\ --markdown .\report.md --csv .\report.csv --json .\report.json
.EXAMPLE
    .\scripts\ingest-tester-zips.ps1 gate --baseline-csv v3.csv --candidate-csv v4.csv --baseline-cards v3_cards.tsv --candidate-cards v4_cards.tsv
#>
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ForwardArgs
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$ToolPath = Join-Path $RepoRoot 'runtime\tools\frame-report\tester_ingest.py'

if (-not (Test-Path -LiteralPath $ToolPath)) {
    Write-Error "Missing tester_ingest.py at $ToolPath"
    exit 2
}

$PythonCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $PythonCmd) {
    $PythonCmd = Get-Command py -ErrorAction SilentlyContinue
    if (-not $PythonCmd) {
        Write-Error 'Python 3.10+ (python or py) is required on PATH.'
        exit 2
    }
    & $PythonCmd.Source -3 $ToolPath @ForwardArgs
    exit $LASTEXITCODE
}

& $PythonCmd.Source $ToolPath @ForwardArgs
exit $LASTEXITCODE
