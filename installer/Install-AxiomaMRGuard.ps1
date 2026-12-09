param(
    [switch]$SkipNetworkCheck
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Step([int]$Number, [string]$Title) {
    Write-Host "`n[$Number/5] $Title" -ForegroundColor Cyan
}

function Test-TcpEndpoint([string]$HostName, [int]$Port) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        if (-not $task.Wait(4000)) { return $false }
        return $client.Connected
    } catch { return $false }
    finally { $client.Dispose() }
}

function Read-SecretValue([string]$Name, [string]$Description) {
    $existing = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not $existing) { $existing = [Environment]::GetEnvironmentVariable($Name, 'Process') }
    if ($existing) {
        $answer = Read-Host "$Name уже задан. Нажмите Enter, чтобы оставить, или введите R для замены"
        if ($answer.Trim().ToUpperInvariant() -ne 'R') { return $existing }
    }
    Write-Host $Description -ForegroundColor DarkGray
    $secure = Read-Host "Введите $Name (ввод скрыт; Enter — пропустить)" -AsSecureString
    if ($secure.Length -eq 0) { return $existing }
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Find-Python {
    $candidates = @(
        [pscustomobject]@{ Exe = 'py'; Prefix = @('-3.14') },
        [pscustomobject]@{ Exe = 'py'; Prefix = @('-3.13') },
        [pscustomobject]@{ Exe = 'py'; Prefix = @('-3.12') },
        [pscustomobject]@{ Exe = 'py'; Prefix = @('-3.11') },
        [pscustomobject]@{ Exe = 'python'; Prefix = @() }
    )
    foreach ($candidate in $candidates) {
        $exe = $candidate.Exe
        $prefix = [string[]]$candidate.Prefix
        try {
            $probe = & $exe @prefix -c "import sys, tkinter, tomllib; print(sys.version_info >= (3, 11))" 2>$null
            if ($LASTEXITCODE -eq 0 -and $probe -match 'True') {
                return [pscustomobject]@{ Exe = $exe; Prefix = $prefix }
            }
        } catch { }
    }
    return $null
}

function Set-UserSecret([string]$Name, [string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return }
    [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Set-UserSetting([string]$Name, [string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return }
    [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
    [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Refresh-ProcessPath {
    $machinePath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    $env:PATH = @($machinePath, $userPath) -join ';'
}

function Get-Winget {
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $winget) { throw 'Для автоматической установки зависимостей требуется Windows Package Manager (winget). Установите App Installer из Microsoft Store и повторите запуск.' }
    return $winget.Source
}

function Install-WingetPackage([string]$Id, [string]$Label) {
    $wingetPath = Get-Winget
    Write-Host "Устанавливаю $Label ($Id)…" -ForegroundColor Yellow
    & $wingetPath install --id $Id --exact --source winget --silent --accept-source-agreements --accept-package-agreements
    if ($LASTEXITCODE -ne 0) { throw "Не удалось установить $Label через winget (код $LASTEXITCODE)." }
    Refresh-ProcessPath
}

function Get-Java21Path {
    $candidates = [System.Collections.Generic.List[string]]::new()
    $java = Get-Command java -ErrorAction SilentlyContinue
    if ($java) { $candidates.Add($java.Source) }
    foreach ($scope in @('Process', 'User', 'Machine')) {
        $javaHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', $scope)
        if ($javaHome) { $candidates.Add((Join-Path $javaHome 'bin\java.exe')) }
    }
    foreach ($pattern in @(
        (Join-Path $env:ProgramFiles 'Microsoft\jdk-21*\bin\java.exe'),
        (Join-Path $env:ProgramFiles 'Eclipse Adoptium\jdk-21*\bin\java.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Microsoft\jdk-21*\bin\java.exe')
    )) {
        Get-ChildItem -Path $pattern -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_.FullName) }
    }
    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $versionOutput = (& $path -version 2>&1 | Out-String)
        $match = [regex]::Match($versionOutput, 'version "(?<major>\d+)')
        if ($match.Success -and [int]$match.Groups['major'].Value -ge 21) { return $path }
    }
    return $null
}

function Get-PowerShell7Path {
    $candidates = [System.Collections.Generic.List[string]]::new()
    $command = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($command) { $candidates.Add($command.Source) }
    $candidates.Add((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'))
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\PowerShell\7\pwsh.exe'))
    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    return $null
}

function Test-EdtCompanion([string]$HealthUrl, [string]$ProjectName) {
    try {
        $health = Invoke-RestMethod -Uri $HealthUrl -TimeoutSec 3
        return [pscustomobject]@{
            ServiceAvailable = ($health.status -eq 'ok')
            ProjectLoaded = ($health.status -eq 'ok' -and @($health.projects) -contains $ProjectName)
            Workspace = [string]$health.workspaceName
        }
    } catch {
        return [pscustomobject]@{ ServiceAvailable = $false; ProjectLoaded = $false; Workspace = '' }
    }
}

function Get-BslServerDigest {
    return '9d93da9964cc2e17eb1c790512666e1684ba12a396f1aac6b7fc3ec7ec25f227'
}

Write-Host 'Установка Axioma MR Guard' -ForegroundColor White
Write-Host 'Мастер установит приложение для текущего пользователя Windows, проверит доступность серверов и создаст ярлык.'
Write-Host 'Токены сохраняются только в пользовательских переменных Windows (HKCU), не в файлах приложения.' -ForegroundColor DarkGray

Write-Step 1 'Проверка сетевой доступности'
$disableInternalTlsValidation = $false
if (-not $SkipNetworkCheck) {
    $endpoints = @(
        @{ Name = 'GitLab Аксиомы'; Host = '192.168.202.254'; Port = 444 },
        @{ Name = 'GitLab АФЛ'; Host = 'afl-gitlab.afl.lan'; Port = 80 },
        @{ Name = 'Yandex Tracker API'; Host = 'api.tracker.yandex.net'; Port = 443 },
        @{ Name = 'SonarQube'; Host = '192.168.202.254'; Port = 444 }
    )
    foreach ($endpoint in $endpoints) {
        $ok = Test-TcpEndpoint $endpoint.Host $endpoint.Port
        $mark = if ($ok) { 'ДОСТУПЕН' } else { 'НЕТ TCP-ДОСТУПА' }
        $color = if ($ok) { 'Green' } else { 'Yellow' }
        Write-Host ("{0}: {1}:{2} — {3}" -f $endpoint.Name, $endpoint.Host, $endpoint.Port, $mark) -ForegroundColor $color
    }
    Write-Host 'Проверка выполняется по TCP; отсутствие ответа на ping не считается ошибкой.' -ForegroundColor DarkGray
}
Write-Host 'На внутреннем GitLab по IP может использоваться сертификат без подходящего имени. Предпочтителен доверенный сертификат/CA.' -ForegroundColor Yellow
$tlsAnswer = Read-Host 'Если CA нет, временно отключить проверку сертификата GitLab Аксиомы в этой конфигурации? Только для доверенной сети/VPN [y/N]'
$disableInternalTlsValidation = $tlsAnswer.Trim().ToLowerInvariant() -in @('y', 'yes', 'д', 'да')

Write-Step 2 'Токены и доступы'
Write-Host 'Создайте личные токены в профилях соответствующих систем. Мастер не включает значения токенов в конфигурацию или установочный архив.'
$axiomaToken = Read-SecretValue 'GITLAB_AXIOMA_API_TOKEN' 'GitLab Аксиомы → Профиль → Access Tokens. Для чтения достаточно read_api; для действий записи — api.'
$aflToken = Read-SecretValue 'GITLAB_TOKEN' 'GitLab заказчика → Профиль → Access Tokens. Для списка MR и pipeline нужен read_api.'
$sonarToken = Read-SecretValue 'SONARQUBE_API_TOKEN' 'Необязательно: SonarQube → My Account → Security → Generate Token. Нужен для количества замечаний Sonar.'
$trackerToken = Read-SecretValue 'YANDEX_TRACKER_TOKEN' 'Необязательно: OAuth access token с доступом к Tracker. Client secret приложения вместо access token не подходит.'
if ([string]::IsNullOrWhiteSpace($axiomaToken)) { throw 'Для установки требуется личный GitLab API-токен Аксиомы.' }
if ([string]::IsNullOrWhiteSpace($aflToken)) { throw 'Для установки требуется личный GitLab API-токен заказчика.' }
$orgId = Read-Host 'ID организации Yandex Tracker (Enter — оставить значение в конфигурации)'
$orgHeader = Read-Host 'Заголовок организации: X-Org-ID или X-Cloud-Org-ID [X-Org-ID]'
if ([string]::IsNullOrWhiteSpace($orgHeader)) { $orgHeader = 'X-Org-ID' }
if ($orgHeader -notin @('X-Org-ID', 'X-Cloud-Org-ID')) { throw 'Допустимы только X-Org-ID и X-Cloud-Org-ID.' }

Write-Step 3 'Настройка локального ревью-раннера'
$defaultProjectRoot = Join-Path $env:USERPROFILE 'git\treasury\src\afl_uh_conf'
$projectRoot = $defaultProjectRoot
if (-not (Test-Path -LiteralPath (Join-Path $projectRoot '.git')) -or
    -not (Test-Path -LiteralPath (Join-Path $projectRoot '.bsl-language-server.json'))) {
    $projectRoot = Read-Host 'Путь к локальному Git-проекту afl_uh_conf, открытому в EDT (Enter — настроить мониторинг без EDT-части)'
}
if (-not [string]::IsNullOrWhiteSpace($projectRoot)) {
    $projectRoot = [IO.Path]::GetFullPath($projectRoot.Trim('"'))
    if (-not (Test-Path -LiteralPath (Join-Path $projectRoot '.git')) -or
        -not (Test-Path -LiteralPath (Join-Path $projectRoot '.bsl-language-server.json'))) {
        Write-Host 'В папке должны быть Git checkout и .bsl-language-server.json. EDT-ревью будет установлено, но не настроено.' -ForegroundColor Yellow
        $projectRoot = ''
    }
}
$edtProjectName = Read-Host 'Имя проекта в EDT [afl_uh_conf]'
if ([string]::IsNullOrWhiteSpace($edtProjectName)) { $edtProjectName = 'afl_uh_conf' }
$edtEndpoint = Read-Host 'Адрес EDT MCP Companion [http://127.0.0.1:6868/mcp]'
if ([string]::IsNullOrWhiteSpace($edtEndpoint)) { $edtEndpoint = 'http://127.0.0.1:6868/mcp' }
$edtEndpoint = $edtEndpoint.TrimEnd('/')
if ($edtEndpoint -notmatch '/mcp$') { throw 'Адрес EDT MCP должен оканчиваться на /mcp.' }
$edtHealthUrl = $edtEndpoint -replace '/mcp$', '/health'
$outputRoot = Read-Host 'Папка для отчётов ревью [%USERPROFILE%\Documents\AFL-MR-Reviews]'
if ([string]::IsNullOrWhiteSpace($outputRoot)) { $outputRoot = Join-Path $env:USERPROFILE 'Documents\AFL-MR-Reviews' }
$outputRoot = [Environment]::ExpandEnvironmentVariables($outputRoot.Trim('"'))
$edtState = Test-EdtCompanion -HealthUrl $edtHealthUrl -ProjectName $edtProjectName
if ($edtState.ProjectLoaded) {
    Write-Host "EDT MCP и проект '$edtProjectName' доступны." -ForegroundColor Green
} elseif ($edtState.ServiceAvailable) {
    Write-Host "EDT MCP работает в workspace '$($edtState.Workspace)', но проект '$edtProjectName' там не найден. Откройте этот проект в нужном EDT." -ForegroundColor Yellow
} else {
    Write-Host @"
EDT MCP недоступен. Установите плагин в 1C:EDT:
  1. Откройте Help → Install New Software…
  2. В поле Work with укажите https://sekam68.github.io/edt-companion-mcp/
  3. Выберите edt-companion-mcp, завершите установку и перезапустите EDT.
  4. Откройте workspace с проектом '$edtProjectName' и повторите проверку:
     $edtHealthUrl

Адрес сервера сохранён: $edtEndpoint
Инструкция: https://github.com/SeKam68/edt-companion-mcp#установка
"@ -ForegroundColor Yellow
}

Write-Step 4 'Установка зависимостей'
$python = Find-Python
if (-not $python) {
    Install-WingetPackage 'Python.Python.3.14' 'Python 3.14 с Tkinter'
    $python = Find-Python
    if (-not $python) { throw 'Python установлен, но не найден в PATH текущего окна. Перезапустите мастер установки.' }
}
Write-Host "Python найден: $($python.Exe) $($python.Prefix -join ' ')" -ForegroundColor Green

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Install-WingetPackage 'Git.Git' 'Git for Windows'
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'После установки Git перезапустите мастер.' }
$pwshPath = Get-PowerShell7Path
if (-not $pwshPath) {
    Install-WingetPackage 'Microsoft.PowerShell' 'PowerShell 7'
    $pwshPath = Get-PowerShell7Path
}
if (-not $pwshPath) { throw 'PowerShell 7 не найден после установки.' }
$javaPath = Get-Java21Path
if (-not $javaPath) {
    Install-WingetPackage 'Microsoft.OpenJDK.21' 'Microsoft OpenJDK 21'
    $javaPath = Get-Java21Path
}
if (-not $javaPath) { throw 'Не найден Java 21+. Проверьте завершение установки OpenJDK и повторите запуск мастера.' }
Write-Host 'Git, PowerShell 7 и Java 21+ готовы.' -ForegroundColor Green

$sourceRoot = if (Test-Path (Join-Path $PSScriptRoot 'src\mr_guard')) {
    $PSScriptRoot
} else {
    Split-Path -Parent $PSScriptRoot
}
$payloadSource = Join-Path $sourceRoot 'src\mr_guard'
if (-not (Test-Path (Join-Path $payloadSource '__main__.py'))) {
    throw 'Не найдены файлы приложения. Запускайте мастер из распакованного дистрибутива Axioma MR Guard.'
}
$installRoot = Join-Path $env:LOCALAPPDATA 'Programs\AxiomaMRGuard'
$configRoot = Join-Path $env:APPDATA 'AxiomaMRGuard'
$dataRoot = Join-Path $env:LOCALAPPDATA 'AxiomaMRGuard'
New-Item -ItemType Directory -Force -Path $installRoot, $configRoot, $dataRoot | Out-Null
Copy-Item -Path $payloadSource -Destination $installRoot -Recurse -Force
$runnerSource = Join-Path $sourceRoot 'runner'
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'review-mr-axioma.ps1'))) {
    throw 'В дистрибутиве отсутствует review runner.'
}
$runnerInstallRoot = Join-Path $installRoot 'runner'
New-Item -ItemType Directory -Force -Path $runnerInstallRoot | Out-Null
Copy-Item -Path (Join-Path $runnerSource '*') -Destination $runnerInstallRoot -Force

$dependencyRoot = Join-Path $installRoot 'dependencies'
New-Item -ItemType Directory -Force -Path $dependencyRoot | Out-Null
$bslVersion = '1.1.0-rc.9'
$bslJarPath = Join-Path $dependencyRoot "bsl-language-server-$bslVersion-exec.jar"
$expectedBslHash = Get-BslServerDigest
$existingBslHash = if (Test-Path -LiteralPath $bslJarPath -PathType Leaf) {
    (Get-FileHash -LiteralPath $bslJarPath -Algorithm SHA256).Hash.ToLowerInvariant()
} else { '' }
if ($existingBslHash -ne $expectedBslHash) {
    Write-Host 'Загружаю BSL Language Server 1.1.0-rc.9 (около 130 МБ) с официального GitHub-релиза…' -ForegroundColor Yellow
    $downloadPath = "$bslJarPath.download"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $oldProgressPreference = $ProgressPreference
    $ProgressPreference = 'Continue'
    try {
        Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/1c-syntax/bsl-language-server/releases/download/v1.1.0-rc.9/bsl-language-server-1.1.0-rc.9-exec.jar' -OutFile $downloadPath
    } finally { $ProgressPreference = $oldProgressPreference }
    $downloadHash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($downloadHash -ne $expectedBslHash) {
        [IO.File]::Delete($downloadPath)
        throw 'SHA-256 BSL Language Server не совпал с опубликованным релизом.'
    }
    [IO.File]::Copy($downloadPath, $bslJarPath, $true)
    [IO.File]::Delete($downloadPath)
}
Write-Host 'BSL Language Server проверен по SHA-256.' -ForegroundColor Green

$template = Join-Path $sourceRoot 'config.example.toml'
if (-not (Test-Path $template)) { throw 'В дистрибутиве отсутствует config.example.toml.' }
$configPath = Join-Path $configRoot 'config.toml'
if (-not (Test-Path $configPath)) {
    $text = Get-Content -LiteralPath $template -Raw -Encoding UTF8
    $dbPath = (Join-Path $dataRoot 'mr_guard.sqlite3').Replace('\', '/')
    $text = $text.Replace('database_path = "./data/mr_guard.sqlite3"', "database_path = `"$dbPath`"")
    if ($disableInternalTlsValidation) {
        $text = [regex]::Replace(
            $text,
            '(?m)(^\[\[gitlab_projects\]\][\s\S]*?^verify_tls\s*=\s*)true',
            [System.Text.RegularExpressions.MatchEvaluator]{ param($match) $match.Groups[1].Value + 'false' },
            1
        )
        Write-Host 'Проверка TLS отключена только для подключения GitLab Аксиомы. Используйте приложение только внутри доверенной сети/VPN.' -ForegroundColor Yellow
    }
    if (-not [string]::IsNullOrWhiteSpace($orgId)) {
        $escapedOrg = $orgId.Replace('\', '\\').Replace('"', '\"')
        $text = [regex]::Replace($text, '(?m)^organization_id\s*=\s*".*"\s*$', "organization_id = `"$escapedOrg`"")
    }
    $text = [regex]::Replace($text, '(?m)^organization_header\s*=\s*".*"\s*$', "organization_header = `"$orgHeader`"")
    [IO.File]::WriteAllText($configPath, $text, [Text.UTF8Encoding]::new($false))
} else {
    Write-Host "Существующая конфигурация сохранена: $configPath" -ForegroundColor Yellow
}

Set-UserSecret 'GITLAB_AXIOMA_API_TOKEN' $axiomaToken
Set-UserSecret 'GITLAB_TOKEN' $aflToken
Set-UserSecret 'SONARQUBE_API_TOKEN' $sonarToken
Set-UserSecret 'YANDEX_TRACKER_TOKEN' $trackerToken

$runnerSettings = @{
    AXIOMA_MR_REVIEW_SCRIPT = Join-Path $runnerInstallRoot 'review-mr-axioma.ps1'
    AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT = Join-Path $runnerInstallRoot 'upload-mr-annotations.ps1'
    AXIOMA_MR_BSL_JAR = $bslJarPath
    AXIOMA_MR_JAVA_PATH = $javaPath
    AXIOMA_MR_POWERSHELL = $pwshPath
    AXIOMA_MR_OUTPUT_ROOT = $outputRoot
    AXIOMA_EDT_MCP_ENDPOINT = $edtEndpoint
    AXIOMA_EDT_MCP_HEALTH_URL = $edtHealthUrl
    AXIOMA_EDT_PROJECT_NAME = $edtProjectName
}
if (-not [string]::IsNullOrWhiteSpace($projectRoot)) { $runnerSettings.AXIOMA_MR_PROJECT_ROOT = $projectRoot }
foreach ($setting in $runnerSettings.GetEnumerator()) { Set-UserSetting $setting.Key $setting.Value }

$launcher = Join-Path $installRoot 'AxiomaMRGuard.cmd'
$pythonArgs = ($python.Prefix -join ' ')
$launcherText = @"
@echo off
setlocal
set "PYTHONPATH=$installRoot"
cd /d "$installRoot"
"$($python.Exe)" $pythonArgs -m mr_guard.gui --config "$configPath"
endlocal
"@
Set-Content -LiteralPath $launcher -Value $launcherText -Encoding ASCII
$desktop = [Environment]::GetFolderPath('Desktop')
$shortcutPath = Join-Path $desktop 'Axioma MR Guard.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $launcher
$shortcut.WorkingDirectory = $installRoot
$shortcut.Description = 'Мониторинг MR Аксиомы и АФЛ'
$shortcut.Save()

Write-Step 5 'Завершение и запуск'
Write-Host "Приложение установлено: $installRoot" -ForegroundColor Green
Write-Host "Конфигурация: $configPath" -ForegroundColor Green
Write-Host "Ярлык создан на рабочем столе: $shortcutPath" -ForegroundColor Green
Write-Host "Раннеры и правила: $runnerInstallRoot" -ForegroundColor Green
Write-Host "Java: $javaPath; PowerShell 7: $pwshPath" -ForegroundColor Green
Write-Host "BSL Language Server: $bslJarPath" -ForegroundColor Green
if ([string]::IsNullOrWhiteSpace($projectRoot)) {
    Write-Host 'EDT-часть не привязана к рабочей копии. Заполните AXIOMA_MR_PROJECT_ROOT в пользовательских переменных Windows после клонирования проекта.' -ForegroundColor Yellow
}
Write-Host 'Для запуска закройте и заново откройте приложение, чтобы оно получило новые переменные среды.'
$launchNow = Read-Host 'Запустить приложение сейчас? [Y/n]'
if ($launchNow -notmatch '^(n|нет)$') { Start-Process -FilePath $launcher -WindowStyle Hidden }
