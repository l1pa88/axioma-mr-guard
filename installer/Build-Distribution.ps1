param(
    [string]$OutputDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist')
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$version = (Select-String -Path (Join-Path $repoRoot 'pyproject.toml') -Pattern '^version\s*=\s*"([^"]+)"').Matches.Groups[1].Value
if (-not $version) { throw 'Не удалось прочитать версию из pyproject.toml.' }

$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$stageName = "AxiomaMRGuard-$version"
$stageRoot = Join-Path $OutputDirectory $stageName
if (Test-Path -LiteralPath $stageRoot) {
    $stageName = "AxiomaMRGuard-$version-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $stageRoot = Join-Path $OutputDirectory $stageName
}
New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $stageRoot 'src') | Out-Null

$sourcePackage = Join-Path $repoRoot 'src\mr_guard'
$targetPackage = Join-Path $stageRoot 'src\mr_guard'
New-Item -ItemType Directory -Force -Path $targetPackage | Out-Null
Get-ChildItem -LiteralPath $sourcePackage -Filter '*.py' -File -Recurse | ForEach-Object {
    $relative = $_.FullName.Substring($sourcePackage.Length).TrimStart('\', '/')
    $target = Join-Path $targetPackage $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $_.FullName -Destination $target
}
Copy-Item -LiteralPath (Join-Path $repoRoot 'config.example.toml') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-AxiomaMRGuard.ps1') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install.bat') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $repoRoot 'INSTALL.md') -Destination $stageRoot
$runnerSource = Join-Path $repoRoot 'runner'
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'review-mr-axioma.ps1'))) {
    throw 'Runner source files are missing from the repository.'
}
Copy-Item -Path $runnerSource -Destination $stageRoot -Recurse

$archive = Join-Path $OutputDirectory "$stageName.zip"
Compress-Archive -Path (Join-Path $stageRoot '*') -DestinationPath $archive -CompressionLevel Optimal
Write-Host "Дистрибутив создан: $archive" -ForegroundColor Green
Write-Host 'Перед передачей проверьте, что в архиве нет config.toml, токенов, логов и базы данных.'
