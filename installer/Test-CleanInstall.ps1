param(
    [switch]$KeepRoot
)

$ErrorActionPreference = 'Stop'
$installer = Join-Path $PSScriptRoot 'Install-AxiomaMRGuard.ps1'
$buildScript = Join-Path $PSScriptRoot 'Build-Distribution.ps1'
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testRoot = Join-Path $tempRoot ("AxiomaMRGuard-CleanInstall-" + [guid]::NewGuid().ToString('N'))
$reportPath = Join-Path $tempRoot ("AxiomaMRGuard-CleanInstall-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-report.json')

$watchedVariables = @(
    'PATH', 'GITLAB_AXIOMA_API_TOKEN', 'GITLAB_TOKEN', 'SONARQUBE_API_TOKEN', 'YANDEX_TRACKER_TOKEN',
    'AXIOMA_MR_PROJECT_ROOT', 'AXIOMA_MR_GIT_REMOTE', 'AXIOMA_MR_EDT_BASE_BRANCH', 'AXIOMA_EDT_MCP_ENDPOINT', 'AXIOMA_EDT_MCP_HEALTH_URL',
    'AXIOMA_EDT_PROJECT_NAME', 'AXIOMA_MR_OUTPUT_ROOT', 'AXIOMA_MR_GIT_PATH',
    'AXIOMA_MR_POWERSHELL', 'AXIOMA_MR_JAVA_PATH', 'AXIOMA_MR_BSL_JAR',
    'AXIOMA_MR_REVIEW_SCRIPT', 'AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT',
    'AXIOMA_MR_AXIOMA_GITLAB_URL', 'AXIOMA_MR_AXIOMA_PROJECT_ID', 'AXIOMA_MR_AXIOMA_PROJECT_PATH',
    'AXIOMA_MR_AFL_GITLAB_URL', 'AXIOMA_MR_AFL_PROJECT_ID', 'AXIOMA_MR_TRACKER_ORG_ID',
    'AXIOMA_MR_TRACKER_ORG_HEADER', 'AXIOMA_MR_TRACKER_ATP_FIELD_ID'
)
function Get-VariableSnapshot([string]$Scope) {
    $snapshot = @{}
    foreach ($name in $watchedVariables) {
        $snapshot[$name] = [Environment]::GetEnvironmentVariable($name, $Scope)
    }
    return $snapshot
}
function Assert-SnapshotEqual([hashtable]$Before, [hashtable]$After, [string]$Label) {
    foreach ($name in $watchedVariables) {
        if ($Before[$name] -cne $After[$name]) { throw "$Label изменена во время теста: $name" }
    }
}
function Invoke-Checked([string]$File, [string[]]$Arguments, [string]$LogPath) {
    $process = Start-Process -FilePath $File -ArgumentList $Arguments -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $LogPath -RedirectStandardError ($LogPath + '.err')
    if ($process.ExitCode -ne 0) {
        $details = (Get-Content -LiteralPath $LogPath -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath ($LogPath + '.err') -Raw -ErrorAction SilentlyContinue)
        throw "Команда завершилась с кодом $($process.ExitCode): $File $($Arguments -join ' ')`n$($details.Trim())"
    }
    return $process
}

$beforeProcess = Get-VariableSnapshot 'Process'
$beforeUser = Get-VariableSnapshot 'User'
$beforeMachinePath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
$report = [ordered]@{
    started_at = (Get-Date).ToString('o')
    test_root = $testRoot
    passed = $false
    runtime = @{}
    external_edt = 'not_checked'
    restoration = 'not_checked'
    environment_unchanged = $false
    detail = ''
}

try {
    New-Item -ItemType Directory -Force -Path $testRoot | Out-Null
    $distributionRoot = Join-Path $testRoot 'distribution'
    $buildLog = Join-Path $testRoot 'distribution-build.stdout.log'
    Write-Host 'Собираю дистрибутив из текущего дерева проекта…' -ForegroundColor Cyan
    Invoke-Checked -File 'powershell.exe' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $buildScript, '-OutputDirectory', $distributionRoot) -LogPath $buildLog | Out-Null
    $archive = Get-ChildItem -LiteralPath $distributionRoot -Filter '*.zip' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $archive) { throw 'Скрипт сборки не создал ZIP дистрибутива.' }
    $payloadRoot = Join-Path $testRoot 'payload'
    Expand-Archive -LiteralPath $archive.FullName -DestinationPath $payloadRoot
    $packagedInstaller = Join-Path $payloadRoot 'Install-AxiomaMRGuard.ps1'
    if (-not (Test-Path -LiteralPath (Join-Path $payloadRoot 'Install-LocalRuntime.ps1') -PathType Leaf)) { throw 'В дистрибутив не включён Install-LocalRuntime.ps1.' }
    $forbiddenFiles = Get-ChildItem -LiteralPath $payloadRoot -File -Recurse | Where-Object { $_.Name -ieq 'config.toml' -or $_.Extension -in @('.db', '.sqlite', '.log') }
    if ($forbiddenFiles) { throw "В пакет попали локальные настройки/данные: $($forbiddenFiles[0].FullName)" }
    $secretValues = @('GITLAB_AXIOMA_API_TOKEN', 'GITLAB_TOKEN', 'SONARQUBE_API_TOKEN', 'YANDEX_TRACKER_TOKEN') |
        ForEach-Object { [Environment]::GetEnvironmentVariable($_, 'Process'); [Environment]::GetEnvironmentVariable($_, 'User') } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
    $textFiles = Get-ChildItem -LiteralPath $payloadRoot -File -Recurse | Where-Object { $_.Extension -in @('.py', '.ps1', '.json', '.toml', '.md', '.bat', '.qml') }
    foreach ($secret in $secretValues) {
        foreach ($file in $textFiles) {
            if ([IO.File]::ReadAllText($file.FullName).Contains($secret)) { throw "Дистрибутив содержит значение внешнего секрета в файле $($file.FullName)." }
        }
    }
    $report.package_hygiene = 'В дистрибутиве нет локальной конфигурации, базы, логов и значений доступных внешних токенов.'

    $installLog = Join-Path $testRoot 'installer.stdout.log'
    Write-Host "Готовлю пустую внутреннюю установку: $testRoot" -ForegroundColor Cyan
    $installerArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $packagedInstaller, '-TestRoot', $testRoot, '-SkipNetworkCheck', '-NoLaunch')
    Invoke-Checked -File 'powershell.exe' -Arguments $installerArgs -LogPath $installLog | Out-Null

    $installRoot = Join-Path $testRoot 'install'
    $configPath = Join-Path $testRoot 'config\config.toml'
    $venvPython = Join-Path $installRoot 'venv\Scripts\python.exe'
    $manifestPath = Join-Path $installRoot 'manifest.lock.json'
    foreach ($requiredPath in @(
        $configPath,
        $venvPython,
        $manifestPath,
        (Join-Path $installRoot 'runner\bsl-language-server.json'),
        (Join-Path $installRoot 'dependencies\bsl-language-server-1.1.0-rc.9-exec.jar'),
        (Join-Path $installRoot 'Uninstall-AxiomaMRGuard.ps1'),
        (Join-Path $installRoot 'Uninstall.bat')
    )) {
        if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) { throw "После чистой установки отсутствует: $requiredPath" }
    }

    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $report.distribution = [string]$archive.FullName
    $runtimeChecks = @(
        @{ Name = 'Python'; Path = [string]$manifest.python.path; Args = @('--version'); Pattern = '3\.13\.17' },
        @{ Name = 'Git'; Path = [string]$manifest.git.path; Args = @('--version'); Pattern = '2\.56\.1' },
        @{ Name = 'PowerShell'; Path = [string]$manifest.powershell.path; Args = @('-NoLogo', '-NoProfile', '-Command', '$PSVersionTable.PSVersion.ToString()'); Pattern = '7\.6\.11' },
        @{ Name = 'Java'; Path = [string]$manifest.java.path; Args = @('-version'); Pattern = '21\.0\.13\.1'; CaptureStderr = $true }
    )
    foreach ($check in $runtimeChecks) {
        if (-not (Test-Path -LiteralPath $check.Path -PathType Leaf)) { throw "$($check.Name): путь из manifest.lock.json не существует." }
        if ($check.CaptureStderr) {
            $stdoutPath = Join-Path $testRoot "$($check.Name.ToLowerInvariant())-version.stdout.txt"
            $stderrPath = Join-Path $testRoot "$($check.Name.ToLowerInvariant())-version.stderr.txt"
            $runtimeProcess = Start-Process -FilePath $check.Path -ArgumentList $check.Args -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
            $output = (Get-Content -LiteralPath $stdoutPath -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath $stderrPath -Raw -ErrorAction SilentlyContinue)
            $runtimeExitCode = $runtimeProcess.ExitCode
        } else {
            $output = (& $check.Path @($check.Args) 2>&1 | Out-String)
            $runtimeExitCode = $LASTEXITCODE
        }
        if ($runtimeExitCode -ne 0 -or $output -notmatch $check.Pattern) { throw "$($check.Name): локальная версия не прошла проверку: $($output.Trim())" }
        $report.runtime[$check.Name] = ($output.Trim() -replace '\s+', ' ')
    }

    $gitRoot = Join-Path $installRoot 'tools\git'
    Remove-Item -LiteralPath $gitRoot -Recurse -Force
    $repairLog = Join-Path $testRoot 'runtime-repair.stdout.log'
    Invoke-Checked -File 'powershell.exe' -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $installRoot 'Install-LocalRuntime.ps1'), '-Root', $installRoot) -LogPath $repairLog | Out-Null
    $restoredGit = Join-Path $gitRoot 'cmd\git.exe'
    if (-not (Test-Path -LiteralPath $restoredGit -PathType Leaf)) { throw 'Удалённый локальный Git не восстановился повторным запуском установщика runtime.' }
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw 'Восстановление runtime затронуло конфигурацию.' }
    $report.restoration = 'Git удалён из временной установки и восстановлен из локального кэша; конфигурация сохранена.'

    $oldProcessEnvironment = Get-VariableSnapshot 'Process'
    $processKeys = @(
        'AXIOMA_MR_GUARD_TEST_MODE', 'QT_QPA_PLATFORM', 'PYTHONPATH', 'AXIOMA_MR_GIT_PATH',
        'AXIOMA_MR_GIT_REMOTE', 'AXIOMA_MR_EDT_BASE_BRANCH',
        'AXIOMA_MR_POWERSHELL', 'AXIOMA_MR_JAVA_PATH', 'AXIOMA_MR_BSL_JAR',
        'AXIOMA_MR_REVIEW_SCRIPT', 'AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT', 'AXIOMA_MR_OUTPUT_ROOT', 'AXIOMA_MR_PROJECT_ROOT', 'PATH'
    )
    try {
        $env:AXIOMA_MR_GUARD_TEST_MODE = '1'
        $env:QT_QPA_PLATFORM = 'offscreen'
        $env:PYTHONPATH = $installRoot
        $env:AXIOMA_MR_GIT_PATH = $restoredGit
        $env:AXIOMA_MR_POWERSHELL = [string]$manifest.powershell.path
        $env:AXIOMA_MR_JAVA_PATH = [string]$manifest.java.path
        $env:AXIOMA_MR_BSL_JAR = Join-Path $installRoot 'dependencies\bsl-language-server-1.1.0-rc.9-exec.jar'
        $env:AXIOMA_MR_REVIEW_SCRIPT = Join-Path $installRoot 'runner\review-mr-axioma.ps1'
        $env:AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT = Join-Path $installRoot 'runner\upload-mr-annotations.ps1'
        $env:AXIOMA_MR_OUTPUT_ROOT = Join-Path $testRoot 'reports'
        $env:AXIOMA_MR_PROJECT_ROOT = [Environment]::GetEnvironmentVariable('AXIOMA_MR_PROJECT_ROOT', 'User')
        $env:PATH = @((Join-Path $installRoot 'tools\git\cmd'), (Join-Path $installRoot 'tools\powershell'), (Split-Path -Parent ([string]$manifest.java.path)), (Join-Path $installRoot 'venv\Scripts'), $oldProcessEnvironment['PATH']) -join [IO.Path]::PathSeparator
        New-Item -ItemType Directory -Force -Path $env:AXIOMA_MR_OUTPUT_ROOT | Out-Null
        $layoutOutput = (& $venvPython -c "from pathlib import Path; from mr_guard.qt_gui import APP_DIR; import sys; expected=Path(sys.argv[1]).resolve(); print(APP_DIR); raise SystemExit(0 if APP_DIR.resolve() == expected else 1)" $installRoot 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) { throw "Установленное приложение неверно определило корень или runner/runtime: ожидалось $installRoot, найдено $layoutOutput" }
        $report.installed_app_root = $layoutOutput
        if (-not [string]::IsNullOrWhiteSpace($env:AXIOMA_MR_PROJECT_ROOT)) {
            $runnerCheck = (& $venvPython -c "from pathlib import Path; from PySide6.QtGui import QGuiApplication; from mr_guard.qt_gui import APP_DIR, MrGuardBridge; import sys; app=QGuiApplication([]); b=MrGuardBridge(Path(sys.argv[1])); command, env=b._runner_command('https://gitlab.example.invalid/group/project/-/merge_requests/1'); assert Path(command[5]).is_file(); assert Path(env['AXIOMA_MR_BSL_JAR']).is_file(); print(command[5])" $configPath 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) { throw "Не удалось подготовить команду ревью из чистой установки: $runnerCheck" }
            $report.installed_runner_preflight = $runnerCheck
        } else {
            $report.installed_runner_preflight = 'skipped: AXIOMA_MR_PROJECT_ROOT is not configured for this user.'
        }
        $smokeLog = Join-Path $testRoot 'gui-smoke.stdout.log'
        $launcherPath = Join-Path $installRoot 'AxiomaMRGuard.cmd'
        if (-not (Test-Path -LiteralPath $launcherPath -PathType Leaf)) { throw 'После установки отсутствует пользовательский launcher.' }
        Invoke-Checked -File $env:ComSpec -Arguments @('/d', '/c', "`"$launcherPath`" --smoke-test") -LogPath $smokeLog | Out-Null
        $smokeOutput = (Get-Content -LiteralPath $smokeLog -Raw -ErrorAction SilentlyContinue) + (Get-Content -LiteralPath ($smokeLog + '.err') -Raw -ErrorAction SilentlyContinue)
        if ($smokeOutput -match 'failed to load component|module "QtQuick" is not installed|Traceback \(most recent call last\)') {
            throw "GUI smoke-test вывел ошибку загрузки QML/runtime:`n$smokeOutput"
        }
        $report.gui_smoke_test = 'Qt Quick интерфейс загружен и штатно закрылся.'
    } finally {
        foreach ($name in $processKeys) {
            if ($null -eq $oldProcessEnvironment[$name]) {
                Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
            } else {
                Set-Item -LiteralPath "Env:$name" -Value $oldProcessEnvironment[$name]
            }
        }
    }

    Assert-SnapshotEqual $beforeUser (Get-VariableSnapshot 'User') 'Пользовательская переменная'
    Assert-SnapshotEqual $beforeProcess (Get-VariableSnapshot 'Process') 'Процессная переменная'
    if ($beforeMachinePath -cne [Environment]::GetEnvironmentVariable('PATH', 'Machine')) { throw 'Системный PATH изменился во время теста.' }
    $report.environment_unchanged = $true
    $report.external_edt = 'Использованы текущие переменные/EDT; GitLab, Tracker и Sonar не опрашивались.'
    $report.passed = $true
    Write-Host 'Чистая внутренняя установка, восстановление runtime и GUI smoke-test прошли.' -ForegroundColor Green
} catch {
    $report.detail = $_.Exception.Message
    Write-Host "Тест не пройден. Изолированная среда оставлена для диагностики: $testRoot" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
} finally {
    $report.finished_at = (Get-Date).ToString('o')
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $reportPath -Encoding UTF8
    Write-Host "Отчёт теста: $reportPath" -ForegroundColor Cyan
    $tempPrefix = Join-Path $tempRoot 'AxiomaMRGuard-CleanInstall-'
    $resolvedRoot = [IO.Path]::GetFullPath($testRoot)
    if ($report.passed -and -not $KeepRoot -and $resolvedRoot.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
        Write-Host 'Временная внутренняя установка удалена после успешного теста.' -ForegroundColor DarkGray
    } elseif ($KeepRoot -and $report.passed) {
        Write-Host "Временная установка сохранена: $testRoot" -ForegroundColor DarkGray
    }
}

if (-not $report.passed) { exit 1 }
