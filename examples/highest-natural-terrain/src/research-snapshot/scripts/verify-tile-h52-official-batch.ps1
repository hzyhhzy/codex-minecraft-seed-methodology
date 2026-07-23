param(
    [Parameter(Mandatory = $true)][string]$Manifest,
    [Parameter(Mandatory = $true)][string]$OutputDirectory,
    [int]$MinimumBaseY = 249,
    [int]$Threads = 16,
    [ValidateSet('first', 'all')][string]$AttemptPolicy = 'first',
    [string]$SummaryFile = '',
    [string]$JavaHome = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$repoRoot = [IO.Path]::GetFullPath((Join-Path $projectRoot '..'))
$lavaRoot = Join-Path $repoRoot 'surface_lava_lake'
$javaBin = if ($JavaHome) {
    Join-Path $JavaHome 'bin'
} else {
    Join-Path $env:APPDATA '.minecraft\runtime\java-runtime-epsilon\bin'
}
$java = Join-Path $javaBin 'java.exe'
$jar = Join-Path $lavaRoot '.cache\minecraft-26.2\server-26.2.jar'
$libraryRoot = Join-Path $lavaRoot '.cache\minecraft-26.2\libs'
$libraries = (Get-ChildItem -LiteralPath $libraryRoot -Recurse -Filter '*.jar' -File |
    ForEach-Object FullName) -join ';'
$classes = Join-Path $projectRoot 'build\classes'
$resolvedManifest = [IO.Path]::GetFullPath($Manifest)
$resolvedOutput = [IO.Path]::GetFullPath($OutputDirectory)

$arguments = @(
    '-Xms1g', '-Xmx6g', '-cp', "$classes;$jar;$libraries",
    'mcseed.terrain.TileH52OfficialVerifier',
    'batch', $resolvedManifest, $resolvedOutput,
    $MinimumBaseY, $Threads, $AttemptPolicy
)
if ($SummaryFile) {
    $arguments += [IO.Path]::GetFullPath($SummaryFile)
}
& $java @arguments
if ($LASTEXITCODE -ne 0) {
    throw "batch verifier failed with exit code $LASTEXITCODE"
}
