param(
    [Parameter(Mandatory = $true)][long]$Seed,
    [Parameter(Mandatory = $true)][string]$InputFile,
    [int]$MinimumBaseY = 249,
    [int]$Threads = 16,
    [ValidateSet('first', 'all')][string]$AttemptPolicy = 'first',
    [string]$OutputFile = '-',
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
$resolvedInput = [IO.Path]::GetFullPath($InputFile)
$resolvedOutput = if ($OutputFile -eq '-') {
    '-'
} else {
    [IO.Path]::GetFullPath($OutputFile)
}

& $java -Xms1g -Xmx6g -cp "$classes;$jar;$libraries" `
    mcseed.terrain.TileH52OfficialVerifier `
    $Seed $resolvedInput $MinimumBaseY $Threads $AttemptPolicy $resolvedOutput
if ($LASTEXITCODE -ne 0) { throw "verifier failed with exit code $LASTEXITCODE" }
