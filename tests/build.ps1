# Builds everything tests\run-regression.sh runs:
#   tests\Win64\udptest.exe          the harness
#   tests\Win64\dllhost.exe          the host that loads a real version.dll
#   tests\Win64\dll\version.dll      drover.dpr
#
#   powershell -ExecutionPolicy Bypass -File tests\build.ps1
#
# -NSSystem;Winapi;System.Win is needed because DDetours.pas and CPUID.pas use unscoped unit
# names; -U/-I point the compiler at the project directory.

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$out = Join-Path $PSScriptRoot 'Win64'

$studio = $env:BDS
if (-not $studio) { $studio = 'C:\Program Files (x86)\Embarcadero\Studio\37.0' }
$dcc = Join-Path $studio 'bin\dcc64.exe'
if (-not (Test-Path $dcc)) {
  throw "dcc64.exe not found at $dcc - set BDS to your Studio directory"
}

function Build([string]$source, [string]$exeDir, [string]$unitDir, [string[]]$extra) {
  Write-Host "=== $source -> $exeDir ==="
  New-Item -ItemType Directory -Force $exeDir, $unitDir | Out-Null
  & $dcc -B "-NSSystem;Winapi;System.Win" "-U$root" "-I$root" "-R$root" "-E$exeDir" "-N0$unitDir" @extra $source
  if ($LASTEXITCODE -ne 0) { throw "$source failed to compile" }
}

Build (Join-Path $PSScriptRoot 'udptest.dpr') $out (Join-Path $out 'dcu-udptest') @()
Build (Join-Path $PSScriptRoot 'dllhost.dpr') $out (Join-Path $out 'dcu-dllhost') @()

# -W-SYMBOL_PLATFORM matches drover.dproj, which turns that warning off for the exports.
$dll = Join-Path $out 'dll'
Build (Join-Path $root 'drover.dpr') $dll (Join-Path $out 'dcu-dll') @('-DRELEASE', '-W-SYMBOL_PLATFORM')
Move-Item -Force (Join-Path $dll 'drover.dll') (Join-Path $dll 'version.dll')

Write-Host ''
Write-Host "built into $out"
