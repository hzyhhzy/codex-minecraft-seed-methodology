param(
    [string]$CudaArch = 'sm_89'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$buildRoot = Join-Path $projectRoot 'build\cuda'
[IO.Directory]::CreateDirectory($buildRoot) | Out-Null

$nvcc = (Get-Command nvcc.exe -ErrorAction Stop).Source
$source = Join-Path $projectRoot `
    'cuda\base3d_tile_h52_expander_packed_pipeline.cu'
$output = Join-Path $buildRoot `
    'base3d_tile_h52_expander_packed_pipeline.exe'
$log = Join-Path $buildRoot `
    'base3d_tile_h52_expander_packed_pipeline-build.log'
$vswhere = Join-Path ${env:ProgramFiles(x86)} `
    'Microsoft Visual Studio\Installer\vswhere.exe'
$vsInstall = (& $vswhere -latest -products '*' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath | Select-Object -First 1)
if (-not $vsInstall) { throw 'Visual Studio C++ tools were not found.' }
$vcvars = Join-Path $vsInstall 'VC\Auxiliary\Build\vcvars64.bat'
$command = 'call "' + $vcvars + '" >nul && "' + $nvcc + `
    '" -O3 -std=c++17 -arch=' + $CudaArch + `
    ' -Xptxas=-v -Xcompiler /O2 -Xcompiler /Zc:preprocessor -o "' + `
    $output + '" "' + $source + '" 2>"' + $log + '"'
& $env:ComSpec /d /s /c $command
if ($LASTEXITCODE -ne 0) {
    Get-Content -LiteralPath $log
    throw "nvcc failed with exit code $LASTEXITCODE"
}
Get-Content -LiteralPath $log
Get-FileHash -Algorithm SHA256 -LiteralPath $output
