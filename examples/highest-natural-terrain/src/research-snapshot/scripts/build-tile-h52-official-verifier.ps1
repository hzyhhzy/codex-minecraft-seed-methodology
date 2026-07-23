param([string]$JavaHome = '')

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
$javac = Join-Path $javaBin 'javac.exe'
$jar = Join-Path $lavaRoot '.cache\minecraft-26.2\server-26.2.jar'
$libraryRoot = Join-Path $lavaRoot '.cache\minecraft-26.2\libs'
if (-not (Test-Path -LiteralPath $javac -PathType Leaf)) {
    throw "Java 25+ JDK not found: $javac"
}
if (-not (Test-Path -LiteralPath $jar -PathType Leaf)) {
    throw 'Minecraft 26.2 cache is missing.'
}
$libraries = (Get-ChildItem -LiteralPath $libraryRoot -Recurse -Filter '*.jar' -File |
    ForEach-Object FullName) -join ';'
$classes = Join-Path $projectRoot 'build\classes'
[IO.Directory]::CreateDirectory($classes) | Out-Null
$sources = @(
    (Join-Path $projectRoot 'src\main\java\mcseed\terrain\TileH52OfficialVerifier.java'),
    (Join-Path $projectRoot 'src\main\java\mcseed\terrain\TerrainCoordinateOfficialSampler.java')
)
& $javac -encoding UTF-8 -cp "$jar;$libraries" -d $classes $sources
if ($LASTEXITCODE -ne 0) { throw "javac failed with exit code $LASTEXITCODE" }
Write-Output $classes
