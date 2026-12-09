param(
    [string]$OutputDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist')
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$version = (Select-String -Path (Join-Path $repoRoot 'pyproject.toml') -Pattern '^version\s*=\s*"([^"]+)"').Matches.Groups[1].Value
if (-not $version) { throw 'Не удалось прочитать версию из pyproject.toml.' }
$commit = (& git -C $repoRoot rev-parse HEAD 2>$null).Trim()
if ($LASTEXITCODE -ne 0 -or -not $commit) { throw 'Не удалось определить Git-коммит сборки.' }
$branch = (& git -C $repoRoot rev-parse --abbrev-ref HEAD 2>$null).Trim()
if ($LASTEXITCODE -ne 0 -or -not $branch -or $branch -eq 'HEAD') { $branch = 'main' }
$dirty = [bool](& git -C $repoRoot status --porcelain --untracked-files=normal 2>$null)
$remoteCommit = ''
if (-not $dirty) {
    $remoteLine = @(& git -C $repoRoot ls-remote --heads origin "refs/heads/$branch" 2>$null) | Select-Object -First 1
    if ($LASTEXITCODE -eq 0 -and $remoteLine -match '^(?<sha>[0-9a-fA-F]{40,64})\s+') { $remoteCommit = $Matches.sha }
}
$managed = -not $dirty -and $remoteCommit -and $remoteCommit -ieq $commit
$buildInfo = [ordered]@{
    version = $version
    commit = $commit
    branch = $branch
    update_branch = 'main'
    repository = 'https://github.com/l1pa88/axioma-mr-guard.git'
    dirty = $dirty
    managed = [bool]$managed
}

$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$stageName = "AxiomaMRGuard-$version"
$stageRoot = Join-Path $OutputDirectory $stageName
if (Test-Path -LiteralPath $stageRoot) {
    $stageName = "AxiomaMRGuard-$version-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $stageRoot = Join-Path $OutputDirectory $stageName
}
New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
$buildInfoJson = ConvertTo-Json -InputObject $buildInfo -Depth 4
[IO.File]::WriteAllText((Join-Path $stageRoot 'build-info.json'), $buildInfoJson, [Text.UTF8Encoding]::new($false))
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
$qmlSource = Join-Path $sourcePackage 'qml'
if (Test-Path -LiteralPath $qmlSource -PathType Container) {
    Copy-Item -LiteralPath $qmlSource -Destination $targetPackage -Recurse -Force
}
Copy-Item -LiteralPath (Join-Path $repoRoot 'config.example.toml') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-AxiomaMRGuard.ps1') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-LocalRuntime.ps1') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install.bat') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Uninstall-AxiomaMRGuard.ps1') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Uninstall.bat') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $repoRoot 'INSTALL.md') -Destination $stageRoot
Copy-Item -LiteralPath (Join-Path $repoRoot 'LICENSE') -Destination $stageRoot
$runnerSource = Join-Path $repoRoot 'runner'
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'review-mr-axioma.ps1'))) {
    throw 'Runner source files are missing from the repository.'
}
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'bsl-language-server.json'))) {
    throw 'The bundled BSL Language Server profile runner/bsl-language-server.json is missing.'
}
try {
    $null = Get-Content -LiteralPath (Join-Path $runnerSource 'bsl-language-server.json') -Raw | ConvertFrom-Json
}
catch {
    throw "The bundled BSL Language Server profile is not valid JSON: $($_.Exception.Message)"
}
Copy-Item -Path $runnerSource -Destination $stageRoot -Recurse

$archive = Join-Path $OutputDirectory "$stageName.zip"
Compress-Archive -Path (Join-Path $stageRoot '*') -DestinationPath $archive -CompressionLevel Optimal
Write-Host "Дистрибутив создан: $archive" -ForegroundColor Green
Write-Host 'Перед передачей проверьте, что в архиве нет config.toml, токенов, логов и базы данных.'
