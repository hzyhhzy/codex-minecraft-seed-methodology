param(
    [string]$CudaArch = 'sm_89',
    [string]$OutputName = 'base3d_grid_scan_multistage_candidate.exe',
    [ValidateSet(32, 64, 128, 256)]
    [int]$SampleThreads = 128
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$source = Join-Path $projectRoot `
    'cuda\base3d_grid_scan_multistage_candidate.cu'
$candidateSource = Join-Path $projectRoot `
    'cuda\base3d_grid_scan_dominant_candidate.cu'
$outputRoot = Join-Path $projectRoot 'build\cuda'
$output = Join-Path $outputRoot $OutputName
$log = Join-Path $outputRoot ($OutputName + '.build.log')
$nvcc = (Get-Command nvcc.exe -ErrorAction Stop).Source
[IO.Directory]::CreateDirectory($outputRoot) | Out-Null

$generated = Join-Path $outputRoot `
    'base3d_grid_scan_dominant_candidate_renamed.generated.cu'
$candidateText = [IO.File]::ReadAllText($candidateSource)
$mainSignature = 'int main(int argc, char** argv) {'
$matches = ([regex]::Matches(
    $candidateText, [regex]::Escape($mainSignature))).Count
if ($matches -ne 1) {
    throw "expected exactly one candidate main signature, found $matches"
}
$generatedText = $candidateText.Replace(
    $mainSignature,
    'int base3d_dominant_candidate_main(int argc, char** argv) {')
[IO.File]::WriteAllText(
    $generated, $generatedText, [Text.UTF8Encoding]::new($false))

$vswhere = Join-Path ${env:ProgramFiles(x86)} `
    'Microsoft Visual Studio\Installer\vswhere.exe'
$vsInstall = (& $vswhere -latest -version '[17.0,19.0)' -products '*' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
    -property installationPath | Select-Object -First 1)
if (-not $vsInstall) { throw 'Visual Studio C++ tools were not found.' }
$vcvars = Join-Path $vsInstall 'VC\Auxiliary\Build\vcvars64.bat'
$command = 'call "' + $vcvars + '" >nul && "' + $nvcc + `
    '" -O3 -std=c++17 -arch=' + $CudaArch + `
    ' -DMULTISTAGE_SAMPLE_THREADS=' + $SampleThreads + `
    ' -Xptxas=-v -Xcompiler /O2 -Xcompiler /Zc:preprocessor -o "' + `
    $output + '" "' + $source + '" >"' + $log + '" 2>&1'
& $env:ComSpec /d /s /c $command
if ($LASTEXITCODE -ne 0) {
    Get-Content -LiteralPath $log
    throw "nvcc failed with exit code $LASTEXITCODE"
}
Get-Content -LiteralPath $log
Get-FileHash -Algorithm SHA256 -LiteralPath $output
