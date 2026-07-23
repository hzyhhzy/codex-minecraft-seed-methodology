param(
    [string]$CudaArch = 'sm_89'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$buildRoot = Join-Path $projectRoot 'build\cuda'
[IO.Directory]::CreateDirectory($buildRoot) | Out-Null

$nvcc = (Get-Command nvcc.exe -ErrorAction Stop).Source
$source = Join-Path $projectRoot 'cuda\base3d_tile_h52_expander.cu'
$output = Join-Path $buildRoot 'base3d_tile_h52_expander.exe'
$vswhere = Join-Path ${env:ProgramFiles(x86)} `
    'Microsoft Visual Studio\Installer\vswhere.exe'
$vsInstall = (& $vswhere -latest -version '[17.0,18.0)' -products '*' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath | Select-Object -First 1)
if (-not $vsInstall) { throw 'Visual Studio 2022 C++ tools were not found.' }
$vcvars = Join-Path $vsInstall 'VC\Auxiliary\Build\vcvars64.bat'
$command = 'call "' + $vcvars + '" >nul && "' + $nvcc + `
    '" -O3 -std=c++17 -arch=' + $CudaArch + `
    ' -Xcompiler /O2 -Xcompiler /Zc:preprocessor -o "' + `
    $output + '" "' + $source + '"'
& $env:ComSpec /d /s /c $command
if ($LASTEXITCODE -ne 0) { throw "nvcc failed with exit code $LASTEXITCODE" }
Write-Output $output
