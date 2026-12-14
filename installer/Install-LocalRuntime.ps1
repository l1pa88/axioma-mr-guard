param(
    [Parameter(Mandatory = $true)]
    [string]$Root
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = [IO.Path]::GetFullPath($Root)
$runtimeRoot = Join-Path $Root 'runtime'
$toolRoot = Join-Path $Root 'tools'
$cacheRoot = Join-Path $Root 'cache'
New-Item -ItemType Directory -Force -Path $runtimeRoot, $toolRoot, $cacheRoot | Out-Null

function Get-Sha256([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try { return ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($stream))).Replace('-', '') }
    finally { $stream.Dispose() }
}

function Install-VerifiedZip([string]$Name, [string]$Url, [string]$Sha256, [string]$Destination, [string]$Probe) {
    $probePath = Join-Path $Destination $Probe
    $probeLeaf = Split-Path -Leaf $Probe
    $probeSuffix = $Probe.Replace('/', '\').TrimStart('\')
    $existingProbe = Get-ChildItem -LiteralPath $Destination -Filter $probeLeaf -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName.EndsWith($probeSuffix, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($existingProbe) { return }
    $archive = Join-Path $cacheRoot $Name
    if (-not (Test-Path -LiteralPath $archive -PathType Leaf) -or
        (Get-Sha256 $archive) -ine $Sha256) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        Write-Host "Загружаю $Name…" -ForegroundColor Yellow
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $archive
    }
    $actual = Get-Sha256 $archive
    if ($actual -ine $Sha256) {
        Remove-Item -LiteralPath $archive -Force
        throw "SHA-256 $Name не совпал: $actual"
    }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    Expand-Archive -LiteralPath $archive -DestinationPath $Destination -Force
    $extractedProbe = Get-ChildItem -LiteralPath $Destination -Filter $probeLeaf -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName.EndsWith($probeSuffix, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if (-not $extractedProbe) {
        throw "После распаковки $Name не найден $probePath"
    }
}

$uvVersion = '0.13.13'
$uvRoot = Join-Path $toolRoot 'uv-bootstrap'
Write-Host 'Проверяю локальный менеджер пакетов uv…'
Install-VerifiedZip "uv-x86_64-pc-windows-msvc-$uvVersion.zip" "https://github.com/astral-sh/uv/releases/download/$uvVersion/uv-x86_64-pc-windows-msvc.zip" 'b656d0fee47bfac6d2656743c74131b248aaadcfa7359fa0b0c05b07d8ed576a' $uvRoot 'uv.exe'
$uvExe = Join-Path $uvRoot 'uv.exe'
$pythonVersion = '3.13.17'
$pythonRoot = Join-Path $runtimeRoot 'python'
$env:UV_PYTHON_INSTALL_DIR = $pythonRoot
$env:UV_PYTHON_BIN_DIR = $pythonRoot
$env:UV_CACHE_DIR = Join-Path $cacheRoot 'uv'
Write-Host "Проверяю локальный Python $pythonVersion…"
if (-not (Test-Path -LiteralPath $pythonRoot -PathType Container) -or
    -not (Get-ChildItem -LiteralPath $pythonRoot -Filter python.exe -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1)) {
    Write-Host "Загружаю изолированный Python $pythonVersion…" -ForegroundColor Yellow
    & $uvExe python install $pythonVersion --install-dir $pythonRoot --managed-python
    if ($LASTEXITCODE -ne 0) { throw "Не удалось установить изолированный Python $pythonVersion (код $LASTEXITCODE)." }
}
$pythonExe = (Get-ChildItem -LiteralPath $pythonRoot -Filter python.exe -File -Recurse | Select-Object -First 1).FullName
$pythonProbe = (& $pythonExe --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $pythonProbe -notmatch [regex]::Escape($pythonVersion)) { throw "Ожидался Python $pythonVersion, найден $pythonProbe." }

$gitRoot = Join-Path $toolRoot 'git'
$gitExe = Join-Path $gitRoot 'cmd\git.exe'
Write-Host 'Проверяю локальный Git…'
if (Test-Path -LiteralPath $gitExe -PathType Leaf) {
    $gitVersion = (& $gitExe --version 2>&1 | Out-String)
    if ($gitVersion -notmatch '2\.56\.1') { Remove-Item -LiteralPath $gitRoot -Recurse -Force }
}
Install-VerifiedZip 'MinGit-2.56.1.2-64-bit.zip' 'https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/MinGit-2.56.1.2-64-bit.zip' 'e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28' $gitRoot 'cmd\git.exe'

$pwshVersion = '7.6.11'
$pwshRoot = Join-Path $toolRoot 'powershell'
$pwshExe = Join-Path $pwshRoot 'pwsh.exe'
Write-Host "Проверяю локальный PowerShell $pwshVersion…"
if (Test-Path -LiteralPath $pwshExe -PathType Leaf) {
    $pwshProbe = (& $pwshExe -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1 | Out-String)
    if ($pwshProbe -notmatch [regex]::Escape($pwshVersion)) { Remove-Item -LiteralPath $pwshRoot -Recurse -Force }
}
Install-VerifiedZip "PowerShell-$pwshVersion-win-x64.zip" "https://github.com/PowerShell/PowerShell/releases/download/v$pwshVersion/PowerShell-$pwshVersion-win-x64.zip" '6BE9B24D7675E053209E4C7A388F01524D95C8EB083523B45EE40523D91A463A' $pwshRoot 'pwsh.exe'

$jdkVersion = '21.0.13.1-1'
$jdkArchiveName = "microsoft-jdk-$jdkVersion-windows-x64.zip"
$jdkRoot = Join-Path $toolRoot 'java'
Write-Host "Проверяю локальную Java $jdkVersion…"
$javaExe = (Get-ChildItem -LiteralPath $jdkRoot -Filter java.exe -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.FullName.EndsWith('\bin\java.exe', [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1).FullName
if ($javaExe) {
    $javaStdout = Join-Path $cacheRoot 'java-version.stdout.txt'
    $javaStderr = Join-Path $cacheRoot 'java-version.stderr.txt'
    $javaProcess = Start-Process -FilePath $javaExe -ArgumentList '-version' -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $javaStdout -RedirectStandardError $javaStderr
    $javaProbe = (Get-Content -LiteralPath $javaStdout -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath $javaStderr -Raw -ErrorAction SilentlyContinue)
    if ($javaProbe -notmatch '21\.0\.13\.1') { Remove-Item -LiteralPath $jdkRoot -Recurse -Force; $javaExe = '' }
}
Install-VerifiedZip $jdkArchiveName "https://aka.ms/download-jdk/microsoft-jdk-$jdkVersion-windows-x64.zip" '206e1fff36e6651cf3317901f185b66e755b4a4cbac916260b3595444deb5452' $jdkRoot 'bin\java.exe'
$javaExe = (Get-ChildItem -LiteralPath $jdkRoot -Filter java.exe -File -Recurse | Where-Object { $_.FullName.EndsWith('\bin\java.exe', [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1).FullName

$venvRoot = Join-Path $Root 'venv'
$venvPython = Join-Path $venvRoot 'Scripts\python.exe'
Write-Host 'Проверяю изолированное окружение приложения…'
if (Test-Path -LiteralPath $venvPython -PathType Leaf) {
    & $venvPython --version *> $null
    if ($LASTEXITCODE -ne 0) { Remove-Item -LiteralPath $venvRoot -Recurse -Force }
}
if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) {
    & $uvExe venv --python $pythonExe $venvRoot
    if ($LASTEXITCODE -ne 0) { throw "Не удалось создать локальное окружение Python (код $LASTEXITCODE)." }
}
$qtVersion = '6.12.1'
function Test-LocalQt {
    param([string]$Python, [string]$Version)

    $probe = @'
from importlib.metadata import version
import sys

try:
    if any(version(package) != sys.argv[1] for package in ('PySide6-Essentials', 'shiboken6')):
        sys.exit(1)
    import PySide6.QtQuick
    import PySide6.QtQml
except Exception:
    sys.exit(1)
'@
    & $Python -I -c $probe $Version
    return ($LASTEXITCODE -eq 0)
}

Write-Host "Проверяю локальный графический интерфейс Qt $qtVersion…"
if (Test-LocalQt -Python $venvPython -Version $qtVersion) {
    Write-Host "Qt $qtVersion уже установлен и работает. Использую существующее окружение." -ForegroundColor Green
} else {
    Write-Host "Устанавливаю или восстанавливаю Qt $qtVersion…"
    & $uvExe pip install --python $venvPython --reinstall --only-binary=:all: "PySide6-Essentials==$qtVersion"
    if ($LASTEXITCODE -ne 0) { throw "Не удалось установить закреплённый PySide6-Essentials (код $LASTEXITCODE)." }
    if (-not (Test-LocalQt -Python $venvPython -Version $qtVersion)) { throw 'Проверка Qt Quick завершилась ошибкой.' }
}

$bslVersion = '1.1.0-rc.9'
$bslSha = '9d93da9964cc2e17eb1c790512666e1684ba12a396f1aac6b7fc3ec7ec25f227'
$bslUrl = "https://github.com/1c-syntax/bsl-language-server/releases/download/v$bslVersion/bsl-language-server-$bslVersion-exec.jar"
$dependencyRoot = Join-Path $Root 'dependencies'
New-Item -ItemType Directory -Force -Path $dependencyRoot | Out-Null
$bslPath = Join-Path $dependencyRoot "bsl-language-server-$bslVersion-exec.jar"
Write-Host "Проверяю BSL Language Server $bslVersion…"
$bslActualHash = if (Test-Path -LiteralPath $bslPath -PathType Leaf) { Get-Sha256 $bslPath } else { '' }
if ($bslActualHash -ine $bslSha) {
    $bslDownload = Join-Path $cacheRoot "bsl-language-server-$bslVersion-exec.jar"
    if (-not (Test-Path -LiteralPath $bslDownload -PathType Leaf) -or
        (Get-Sha256 $bslDownload) -ine $bslSha) {
        Remove-Item -LiteralPath $bslDownload -Force -ErrorAction SilentlyContinue
        Write-Host "Загружаю BSL Language Server $bslVersion…" -ForegroundColor Yellow
        Invoke-WebRequest -UseBasicParsing -Uri $bslUrl -OutFile $bslDownload
    }
    if ((Get-Sha256 $bslDownload) -ine $bslSha) {
        Remove-Item -LiteralPath $bslDownload -Force
        throw 'SHA-256 BSL Language Server не совпал.'
    }
    Copy-Item -LiteralPath $bslDownload -Destination $bslPath -Force
}
Write-Host "BSL Language Server $bslVersion проверен по SHA-256." -ForegroundColor Green

$manifest = [ordered]@{
    uv = [ordered]@{ version = $uvVersion; path = $uvExe; sha256 = 'b656d0fee47bfac6d2656743c74131b248aaadcfa7359fa0b0c05b07d8ed576a' }
    python = [ordered]@{ version = $pythonVersion; path = $pythonExe; distribution = 'uv-managed CPython, install isolated under runtime/python' }
    pyside6_essentials = [ordered]@{ version = $qtVersion }
    git = [ordered]@{ version = '2.56.1.2'; path = $gitExe; sha256 = 'e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28' }
    powershell = [ordered]@{ version = $pwshVersion; path = $pwshExe; sha256 = '6BE9B24D7675E053209E4C7A388F01524D95C8EB083523B45EE40523D91A463A' }
    java = [ordered]@{ version = $jdkVersion; path = $javaExe; sha256 = '206e1fff36e6651cf3317901f185b66e755b4a4cbac916260b3595444deb5452' }
    bsl_language_server = [ordered]@{ version = $bslVersion; path = $bslPath; sha256 = $bslSha }
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Root 'manifest.lock.json') -Encoding UTF8
Write-Host "Изолированный runtime готов: $Root" -ForegroundColor Green
