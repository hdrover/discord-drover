# Free Pascal 3.2.2 with the x86_64-win64 target. Only builds the DLL.
param([string]$Compiler = 'fpc', [string]$Units)
$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    New-Item -ItemType Directory -Force Win64 | Out-Null
    $flags = @('-Twin64', '-Mdelphiunicode', '-FUWin64', '-FEWin64', '-O2', '-Xs')
    if ($Units) { $flags += @('-n', "-Fu$Units\*") }
    if ($Compiler -eq 'fpc') { $flags += '-Px86_64' }
    & $Compiler @flags drover.dpr
    if ($LASTEXITCODE) { throw 'DLL build failed' }
    Copy-Item Win64\drover.dll Win64\version.dll -Force
} finally {
    Pop-Location
}
