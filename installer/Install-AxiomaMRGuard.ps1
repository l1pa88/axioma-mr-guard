param(
    [switch]$SkipNetworkCheck,
    [switch]$SkipEdtProbe,
    [switch]$NoLaunch,
    [string]$TestRoot,
    [switch]$ExerciseWizard
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Step([int]$Number, [string]$Title) {
    Write-Host "`n[$Number/5] $Title" -ForegroundColor Cyan
}

function Get-Sha256([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try { return ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($stream))).Replace('-', '') }
    finally { $stream.Dispose() }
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

function Get-EndpointParts([string]$Value, [string]$SettingName) {
    $uri = $null
    if (-not [Uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin @('http', 'https')) {
        throw "$SettingName должен быть полным HTTP/HTTPS URL, например https://gitlab.example.org:444."
    }
    return [pscustomobject]@{ Host = $uri.Host; Port = $uri.Port }
}

function ConvertTo-TomlString([string]$Value) {
    $escaped = $Value.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n')
    return '"' + $escaped + '"'
}

function Get-ExistingEnvironmentValue([string]$Name) {
    $processValue = [Environment]::GetEnvironmentVariable($Name, 'Process')
    $userValue = [Environment]::GetEnvironmentVariable($Name, 'User')
    $machineValue = [Environment]::GetEnvironmentVariable($Name, 'Machine')
    if (-not [string]::IsNullOrWhiteSpace($userValue)) {
        if ($processValue -and $processValue -cne $userValue -and $processValue -cne $machineValue) {
            return [pscustomobject]@{ Value = $processValue; Scope = 'текущего процесса' }
        }
        return [pscustomobject]@{ Value = $userValue; Scope = 'пользовательских' }
    }
    if (-not [string]::IsNullOrWhiteSpace($machineValue)) {
        if ($processValue -and $processValue -cne $machineValue) {
            return [pscustomobject]@{ Value = $processValue; Scope = 'текущего процесса' }
        }
        return [pscustomobject]@{ Value = $machineValue; Scope = 'системных' }
    }
    if (-not [string]::IsNullOrWhiteSpace($processValue)) {
        return [pscustomobject]@{ Value = $processValue; Scope = 'текущего процесса' }
    }
    return $null
}

function Read-SecretValue([string]$Name, [string]$Description) {
    $found = Get-ExistingEnvironmentValue $Name
    $existing = if ($found) { [string]$found.Value } else { '' }
    if ($existing) {
        $masked = if ($existing.Length -le 8) { '••••••••' } else { $existing.Substring(0, 3) + '••••••' + $existing.Substring($existing.Length - 3) }
        Write-Host "${Name}: найдено значение в $($found.Scope) переменных: $masked" -ForegroundColor Green
        $answer = Read-Host 'Enter — оставить найденное значение; R — заменить'
        if ($answer.Trim().ToUpperInvariant() -ne 'R') {
            [Environment]::SetEnvironmentVariable($Name, $existing, 'Process')
            return [pscustomobject]@{ Value = $existing; PersistUser = ($found.Scope -eq 'текущего процесса') }
        }
    } else {
        Write-Host "${Name}: значение не найдено." -ForegroundColor Yellow
    }
    Write-Host $Description -ForegroundColor DarkGray
    $secure = Read-Host "Введите $Name (ввод скрыт; Enter — пропустить)" -AsSecureString
    if ($secure.Length -eq 0) { return [pscustomobject]@{ Value = $existing; PersistUser = $false } }
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    [Environment]::SetEnvironmentVariable($Name, $value, 'Process')
    return [pscustomobject]@{ Value = $value; PersistUser = $true }
}

function Read-SettingValue([string]$Name, [string]$Prompt, [string]$DefaultValue = '') {
    $found = Get-ExistingEnvironmentValue $Name
    if ($found) {
        Write-Host "$Name ($($found.Scope) переменные): $($found.Value)" -ForegroundColor Green
        if ($DefaultValue) { Write-Host "Подсказка: значение по умолчанию для новой установки — $DefaultValue" -ForegroundColor DarkGray }
        $answer = Read-Host 'Enter — оставить это значение; введите новое для перезаписи'
        if ([string]::IsNullOrWhiteSpace($answer)) {
            [Environment]::SetEnvironmentVariable($Name, [string]$found.Value, 'Process')
            return [pscustomobject]@{ Value = [string]$found.Value; PersistUser = ($found.Scope -eq 'текущего процесса') }
        }
        [Environment]::SetEnvironmentVariable($Name, $answer.Trim(), 'Process')
        return [pscustomobject]@{ Value = $answer.Trim(); PersistUser = $true }
    }
    Write-Host "${Name}: значение не найдено. Будет предложено значение по умолчанию, если оно есть." -ForegroundColor DarkGray
    $answer = Read-Host "$Prompt [$DefaultValue]"
    if ([string]::IsNullOrWhiteSpace($answer)) { $answer = $DefaultValue }
    if (-not [string]::IsNullOrWhiteSpace($answer)) { [Environment]::SetEnvironmentVariable($Name, $answer.Trim(), 'Process') }
    return [pscustomobject]@{ Value = $answer.Trim(); PersistUser = -not [string]::IsNullOrWhiteSpace($answer) }
}

function Select-InstallerChoice([string]$Prompt, [object[]]$Items, [string]$Preferred = '') {
    if ($Items.Count -eq 0) { throw "Невозможно выбрать значение для настройки: $Prompt" }
    $names = @($Items | ForEach-Object { [string]$_.Name })
    $defaultIndex = [Array]::IndexOf($names, $Preferred)
    if ($defaultIndex -lt 0) { $defaultIndex = 0 }
    Write-Host "`n$Prompt" -ForegroundColor Cyan
    for ($index = 0; $index -lt $Items.Count; $index++) {
        $defaultText = if ($index -eq $defaultIndex) { '  (по умолчанию)' } else { '' }
        Write-Host ("  {0}. {1} — {2}{3}" -f ($index + 1), $Items[$index].Name, $Items[$index].Description, $defaultText)
    }
    $answer = Read-Host "Введите номер или имя (Enter — $($Items[$defaultIndex].Name))"
    if ([string]::IsNullOrWhiteSpace($answer)) { return [string]$Items[$defaultIndex].Name }
    $number = 0
    if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Items.Count) {
        return [string]$Items[$number - 1].Name
    }
    if ($names -ccontains $answer.Trim()) { return $answer.Trim() }
    throw "Выбор '$answer' не найден. Повторно запустите установщик и выберите значение из списка."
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
$testInstall = -not [string]::IsNullOrWhiteSpace($TestRoot)
if ($testInstall) {
    $TestRoot = [IO.Path]::GetFullPath($TestRoot)
    Write-Host "ТЕСТОВЫЙ РЕЖИМ: внутренние файлы устанавливаются изолированно в $TestRoot" -ForegroundColor Yellow
    Write-Host 'Пользовательские переменные, ярлыки и основная установка не изменяются.' -ForegroundColor Yellow
} else {
    Write-Host 'Токены хранятся во внешних пользовательских переменных Windows, runtime приложения — локально рядом с программой.' -ForegroundColor DarkGray
}

if ($testInstall -and -not $ExerciseWizard) {
    $axiomaUrl = if ($env:AXIOMA_MR_AXIOMA_GITLAB_URL) { $env:AXIOMA_MR_AXIOMA_GITLAB_URL } else { 'https://gitlab.example.invalid' }
    $axiomaProjectId = if ($env:AXIOMA_MR_AXIOMA_PROJECT_ID) { $env:AXIOMA_MR_AXIOMA_PROJECT_ID } else { '1' }
    $aflUrl = if ($env:AXIOMA_MR_AFL_GITLAB_URL) { $env:AXIOMA_MR_AFL_GITLAB_URL } else { '' }
    $aflProjectId = if ($env:AXIOMA_MR_AFL_PROJECT_ID) { $env:AXIOMA_MR_AFL_PROJECT_ID } else { '' }
    $trackerOrgId = if ($env:AXIOMA_MR_TRACKER_ORG_ID) { $env:AXIOMA_MR_TRACKER_ORG_ID } else { '' }
    $trackerOrgHeader = 'X-Org-ID'
    $trackerAtpFieldId = '66fa68cc2cb88d0a1c87c931--atp'
} else {
    $axiomaUrlSetting = Read-SettingValue 'AXIOMA_MR_AXIOMA_GITLAB_URL' 'URL GitLab Аксиомы' ''
    $axiomaProjectIdSetting = Read-SettingValue 'AXIOMA_MR_AXIOMA_PROJECT_ID' 'ID проекта GitLab Аксиомы (для текущего проекта)' '1'
    $aflUrlSetting = Read-SettingValue 'AXIOMA_MR_AFL_GITLAB_URL' 'URL GitLab АФЛ (Enter — отключить связанный список)' ''
    $aflProjectIdSetting = Read-SettingValue 'AXIOMA_MR_AFL_PROJECT_ID' 'ID проекта GitLab АФЛ (Enter — отключить связанный список)' ''
    $axiomaUrl = [string]$axiomaUrlSetting.Value
    $axiomaProjectId = [string]$axiomaProjectIdSetting.Value
    $aflUrl = [string]$aflUrlSetting.Value
    $aflProjectId = [string]$aflProjectIdSetting.Value
    if ([string]::IsNullOrWhiteSpace($axiomaUrl) -or [string]::IsNullOrWhiteSpace($axiomaProjectId)) {
        throw 'Для GitLab Аксиомы обязательно задайте URL и ID проекта.'
    }
    if ([string]::IsNullOrWhiteSpace($aflUrl) -xor [string]::IsNullOrWhiteSpace($aflProjectId)) {
        throw 'Для GitLab АФЛ задайте и URL, и ID проекта либо оставьте оба поля пустыми.'
    }
}

$axiomaEndpoint = Get-EndpointParts $axiomaUrl 'AXIOMA_MR_AXIOMA_GITLAB_URL'
$aflEndpoint = if ($aflUrl) { Get-EndpointParts $aflUrl 'AXIOMA_MR_AFL_GITLAB_URL' } else { $null }

Write-Step 1 'Проверка сетевой доступности'
if ((-not $testInstall -or $ExerciseWizard) -and -not $SkipNetworkCheck) {
    $endpoints = @(@{ Name = 'GitLab Аксиомы'; Host = $axiomaEndpoint.Host; Port = $axiomaEndpoint.Port },
        @{ Name = 'Yandex Tracker API'; Host = 'api.tracker.yandex.net'; Port = 443 })
    if ($aflUrl) {
        $endpoints += @{ Name = 'GitLab АФЛ'; Host = $aflEndpoint.Host; Port = $aflEndpoint.Port }
    }
    foreach ($endpoint in $endpoints) {
        $ok = Test-TcpEndpoint $endpoint.Host $endpoint.Port
        $mark = if ($ok) { 'ДОСТУПЕН' } else { 'НЕТ TCP-ДОСТУПА' }
        $color = if ($ok) { 'Green' } else { 'Yellow' }
        Write-Host ("{0}: {1}:{2} — {3}" -f $endpoint.Name, $endpoint.Host, $endpoint.Port, $mark) -ForegroundColor $color
    }
    Write-Host 'Проверка выполняется по TCP; отсутствие ответа на ping не считается ошибкой.' -ForegroundColor DarkGray
}
Write-Step 2 'Токены и доступы'
if ($testInstall -and -not $ExerciseWizard) {
    $axiomaToken = $env:GITLAB_AXIOMA_API_TOKEN
    $aflToken = $env:GITLAB_TOKEN
    $sonarToken = $env:SONARQUBE_API_TOKEN
    $trackerToken = $env:YANDEX_TRACKER_TOKEN
    $trackerOrgId = if ($env:AXIOMA_MR_TRACKER_ORG_ID) { $env:AXIOMA_MR_TRACKER_ORG_ID } else { '' }
    $trackerOrgHeader = 'X-Org-ID'
    $trackerAtpFieldId = if ($env:AXIOMA_MR_TRACKER_ATP_FIELD_ID) { $env:AXIOMA_MR_TRACKER_ATP_FIELD_ID } else { '66fa68cc2cb88d0a1c87c931--atp' }
    Write-Host 'Внешние секреты не копируются и не меняются; тест не запускает интеграционные запросы.' -ForegroundColor DarkGray
} else {
    Write-Host 'Создайте личные токены в профилях соответствующих систем. Мастер не включает значения токенов в конфигурацию или установочный архив.'
    $axiomaSecret = Read-SecretValue 'GITLAB_AXIOMA_API_TOKEN' 'GitLab Аксиомы → Профиль → Access Tokens. Для чтения достаточно read_api; для действий записи — api.'
    $aflSecret = Read-SecretValue 'GITLAB_TOKEN' 'GitLab заказчика → аватар → Preferences/Настройки → Access Tokens → Add new token. Выдайте read_api для списка MR и pipeline. Если GitLab заказчика не настроен, оставьте поле пустым.'
    $sonarSecret = Read-SecretValue 'SONARQUBE_API_TOKEN' "Получение токена SonarQube:`n1) Откройте внутренний SonarQube: https://192.168.202.254:444/sonar и войдите своей учётной записью.`n2) Нажмите аватар → My Account → Security.`n3) В Generate Tokens задайте имя, выберите тип User Token и срок действия, нажмите Generate.`n4) Скопируйте появившийся токен сразу и вставьте сюда. Повторно SonarQube его не покажет. Нужен для счётчика и критичности замечаний."
    $trackerSecret = Read-SecretValue 'YANDEX_TRACKER_TOKEN' "Получение OAuth-токена Yandex Tracker:`n1) Откройте https://oauth.yandex.ru/ и создайте приложение «Для доступа к API или отладки».`n2) В правах доступа добавьте tracker:read; для изменения статусов и полей задач также добавьте tracker:write.`n3) Создайте приложение и скопируйте его Client ID.`n4) Откройте ссылку ниже, подставив Client ID вместо <CLIENT_ID>:`n   https://oauth.yandex.ru/authorize?response_type=token&client_id=<CLIENT_ID>`n5) Войдите под своей учётной записью, разрешите доступ и скопируйте OAuth access token из результата.`nВажно: вводить нужно OAuth access token. Client ID и Client Secret приложения токеном не являются."
    $axiomaToken = $axiomaSecret.Value
    $aflToken = $aflSecret.Value
    $sonarToken = $sonarSecret.Value
    $trackerToken = $trackerSecret.Value
    if ([string]::IsNullOrWhiteSpace($axiomaToken)) { throw 'Для установки требуется личный GitLab API-токен Аксиомы.' }
    if ($aflUrl -and [string]::IsNullOrWhiteSpace($aflToken)) { throw 'Для связанного списка АФЛ требуется личный GitLab API-токен заказчика.' }
    $orgIdSetting = Read-SettingValue 'AXIOMA_MR_TRACKER_ORG_ID' 'ID организации Yandex Tracker (Enter — настроить позже)' ''
    $orgHeaderSetting = Read-SettingValue 'AXIOMA_MR_TRACKER_ORG_HEADER' 'Заголовок организации: X-Org-ID или X-Cloud-Org-ID' 'X-Org-ID'
    $atpFieldSetting = [pscustomobject]@{ Value = '66fa68cc2cb88d0a1c87c931--atp'; PersistUser = $false }
    $trackerOrgId = [string]$orgIdSetting.Value
    $trackerOrgHeader = [string]$orgHeaderSetting.Value
    $trackerAtpFieldId = [string]$atpFieldSetting.Value
    if ([string]::IsNullOrWhiteSpace($trackerOrgHeader)) { $trackerOrgHeader = 'X-Org-ID' }
    if ($trackerOrgHeader -notin @('X-Org-ID', 'X-Cloud-Org-ID')) { throw 'Допустимы только X-Org-ID и X-Cloud-Org-ID.' }
}
[Environment]::SetEnvironmentVariable('AXIOMA_MR_TRACKER_ORG_ID', $trackerOrgId, 'Process')
[Environment]::SetEnvironmentVariable('AXIOMA_MR_TRACKER_ORG_HEADER', $trackerOrgHeader, 'Process')
[Environment]::SetEnvironmentVariable('AXIOMA_MR_TRACKER_ATP_FIELD_ID', $trackerAtpFieldId, 'Process')

Write-Step 3 'Настройка локального ревью-раннера'
if ($testInstall -and -not $ExerciseWizard) {
    $projectRoot = $env:AXIOMA_MR_PROJECT_ROOT
    $axiomaGitRemote = $env:AXIOMA_MR_GIT_REMOTE
    $edtBaseBranch = $env:AXIOMA_MR_EDT_BASE_BRANCH
    $edtProjectName = if ($env:AXIOMA_EDT_PROJECT_NAME) { $env:AXIOMA_EDT_PROJECT_NAME } else { 'afl_uh_conf' }
    $edtEndpoint = if ($env:AXIOMA_EDT_MCP_ENDPOINT) { $env:AXIOMA_EDT_MCP_ENDPOINT } else { 'http://127.0.0.1:6868/mcp' }
    $outputRoot = Join-Path $TestRoot 'reports'
} else {
    $defaultProjectRoot = ''
    $projectRootSetting = Get-ExistingEnvironmentValue 'AXIOMA_MR_PROJECT_ROOT'
    Write-Host 'Укажите папку самого проекта, открытого в EDT. Если проект вложен в монорепозиторий, выберите его подпапку (например, <репозиторий>\src\<проект>), а не корень репозитория. Путь должен совпадать с проектом в EDT.' -ForegroundColor DarkGray
    if ($projectRootSetting) {
        $projectRootChoice = Read-SettingValue 'AXIOMA_MR_PROJECT_ROOT' 'Папка проекта, открытого в EDT' $defaultProjectRoot
    } else {
        $projectRootChoice = Read-SettingValue 'AXIOMA_MR_PROJECT_ROOT' 'Папка проекта, открытого в EDT (Enter — настроить мониторинг без EDT-части)' ''
    }
    $projectRoot = [string]$projectRootChoice.Value
    if (-not [string]::IsNullOrWhiteSpace($projectRoot)) {
        $projectRoot = [IO.Path]::GetFullPath($projectRoot.Trim('"'))
        if ([IO.Path]::GetFileName($projectRoot.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) -ieq '.git') {
            $projectRoot = Split-Path -Parent $projectRoot
        }
        $gitMetadata = $projectRoot
        $isGitCheckout = $false
        while ($gitMetadata) {
            if (Test-Path -LiteralPath (Join-Path $gitMetadata '.git')) {
                $isGitCheckout = $true
                break
            }
            $parent = Split-Path -Parent $gitMetadata
            if (-not $parent -or $parent -eq $gitMetadata) { break }
            $gitMetadata = $parent
        }
        if (-not (Test-Path -LiteralPath $projectRoot -PathType Container) -or -not $isGitCheckout) {
            Write-Host 'Папка не выглядит как Git checkout. EDT-ревью будет установлено, но не настроено.' -ForegroundColor Yellow
            $projectRoot = ''
        }
    }
    $axiomaGitRemote = ''
    $edtBaseBranch = ''
    if (-not [string]::IsNullOrWhiteSpace($projectRoot)) {
        $configuredRemote = Get-ExistingEnvironmentValue 'AXIOMA_MR_GIT_REMOTE'
        $configuredBranch = Get-ExistingEnvironmentValue 'AXIOMA_MR_EDT_BASE_BRANCH'
        $remoteNames = @(& git -C $projectRoot remote 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $remoteChoices = @(
            foreach ($remoteName in $remoteNames) {
                $url = (& git -C $projectRoot remote get-url $remoteName 2>$null | Select-Object -First 1)
                [PSCustomObject]@{ Name = [string]$remoteName; Description = [string]$url }
            }
        )
        if ($remoteChoices.Count -eq 0) {
            Write-Host "В '$projectRoot' не настроены Git remotes. EDT-ревью будет установлено, но запуск потребует настройки remote через повторный запуск мастера." -ForegroundColor Yellow
        } else {
            $preferredRemote = if ($configuredRemote) { [string]$configuredRemote.Value } else { '' }
            if (-not $preferredRemote) {
                $matchingRemoteNames = @(
                    foreach ($choice in $remoteChoices) {
                        $candidateUri = $null
                        if ([Uri]::TryCreate([string]$choice.Description, [UriKind]::Absolute, [ref]$candidateUri) -and
                            $candidateUri.Host -eq $axiomaEndpoint.Host -and $candidateUri.Port -eq $axiomaEndpoint.Port) {
                            [string]$choice.Name
                        }
                    }
                )
                if ($matchingRemoteNames.Count -eq 1) { $preferredRemote = [string]$matchingRemoteNames[0] }
            }
            if (-not $preferredRemote -and $remoteNames -ccontains 'origin') { $preferredRemote = 'origin' }
            if (-not $preferredRemote) { $preferredRemote = [string]$remoteNames[0] }
            $axiomaGitRemote = Select-InstallerChoice 'Выберите remote репозитория GitLab Аксиомы' $remoteChoices $preferredRemote
        }

        $branchNames = @(& git -C $projectRoot for-each-ref '--format=%(refname:short)' refs/heads 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($branchNames.Count -eq 0) {
            Write-Host "В '$projectRoot' нет локальных веток. EDT-ревью будет установлено, но запуск потребует получить базовую ветку и повторно пройти мастер." -ForegroundColor Yellow
        } else {
            $branchChoices = @($branchNames | ForEach-Object { [PSCustomObject]@{ Name = [string]$_; Description = 'локальная ветка' } })
            $preferredBranch = if ($configuredBranch) { [string]$configuredBranch.Value } else { '' }
            if (-not $preferredBranch) {
                foreach ($candidate in @('axioma-dev', 'dev', 'develop', 'development', 'main', 'master')) {
                    if ($branchNames -ccontains $candidate) { $preferredBranch = $candidate; break }
                }
            }
            if (-not $preferredBranch) {
                $preferredBranch = (& git -C $projectRoot branch --show-current 2>$null | Select-Object -First 1)
            }
            if (-not $preferredBranch -or $branchNames -cnotcontains $preferredBranch) { $preferredBranch = [string]$branchNames[0] }
            Write-Host 'Эту локальную ветку раннер будет выбирать перед временным переключением на коммиты MR, затем вернёт исходную ветку.' -ForegroundColor DarkGray
            $edtBaseBranch = Select-InstallerChoice 'Выберите локальную базовую ветку EDT-ревью' $branchChoices $preferredBranch
        }
        [Environment]::SetEnvironmentVariable('AXIOMA_MR_GIT_REMOTE', $axiomaGitRemote, 'Process')
        [Environment]::SetEnvironmentVariable('AXIOMA_MR_EDT_BASE_BRANCH', $edtBaseBranch, 'Process')
    }
    $edtProjectSetting = Read-SettingValue 'AXIOMA_EDT_PROJECT_NAME' 'Имя проекта в EDT' 'afl_uh_conf'
    $edtEndpointSetting = Read-SettingValue 'AXIOMA_EDT_MCP_ENDPOINT' 'Адрес локального EDT MCP Companion' 'http://127.0.0.1:6868/mcp'
    $defaultOutputRoot = Join-Path $env:USERPROFILE 'Documents\AFL-MR-Reviews'
    $existingOutputRoot = Get-ExistingEnvironmentValue 'AXIOMA_MR_OUTPUT_ROOT'
    $outputRoot = if ($existingOutputRoot) { [string]$existingOutputRoot.Value } else { $defaultOutputRoot }
    $outputRootSetting = [pscustomobject]@{ Value = $outputRoot; PersistUser = (-not $existingOutputRoot) }
    $edtProjectName = [string]$edtProjectSetting.Value
    $edtEndpoint = [string]$edtEndpointSetting.Value
    $outputRoot = [string]$outputRootSetting.Value
}

$existingProjectPath = Get-ExistingEnvironmentValue 'AXIOMA_MR_AXIOMA_PROJECT_PATH'
$axiomaProjectPath = if ($existingProjectPath) { [string]$existingProjectPath.Value } else { '' }
$projectPathSetting = [pscustomobject]@{ Value = $axiomaProjectPath; PersistUser = ($existingProjectPath -and $existingProjectPath.Scope -eq 'текущего процесса') }
if (-not [string]::IsNullOrWhiteSpace($projectRoot) -and -not [string]::IsNullOrWhiteSpace($axiomaGitRemote)) {
    $axiomaRemoteUrl = (& git -C $projectRoot remote get-url $axiomaGitRemote 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $axiomaRemoteUrl) {
        [Environment]::SetEnvironmentVariable('AXIOMA_MR_GIT_REMOTE', $axiomaGitRemote, 'Process')
        $remoteUri = $null
        if ([Uri]::TryCreate([string]$axiomaRemoteUrl, [UriKind]::Absolute, [ref]$remoteUri)) {
            $configuredUri = Get-EndpointParts $axiomaUrl 'AXIOMA_MR_AXIOMA_GITLAB_URL'
            $path = $remoteUri.AbsolutePath.TrimEnd('/')
            if ($path.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) { $path = $path.Substring(0, $path.Length - 4) }
            if ($remoteUri.Host -eq $configuredUri.Host -and $remoteUri.Port -eq $configuredUri.Port) {
                $projectPathSetting = Read-SettingValue 'AXIOMA_MR_AXIOMA_PROJECT_PATH' 'Путь проекта GitLab Аксиомы из URL MR' $path.Trim('/')
                $axiomaProjectPath = ([string]$projectPathSetting.Value).Trim('/')
            }
        }
    }
}
if ($axiomaProjectPath) { [Environment]::SetEnvironmentVariable('AXIOMA_MR_AXIOMA_PROJECT_PATH', $axiomaProjectPath, 'Process') }

$edtEndpoint = $edtEndpoint.TrimEnd('/')
if ($edtEndpoint -notmatch '/mcp$') { throw 'Адрес EDT MCP должен оканчиваться на /mcp.' }
$edtHealthUrl = $edtEndpoint -replace '/mcp$', '/health'
$outputRoot = [Environment]::ExpandEnvironmentVariables($outputRoot.Trim('"'))
if (-not $SkipEdtProbe) {
    $edtState = Test-EdtCompanion -HealthUrl $edtHealthUrl -ProjectName $edtProjectName
    if ($edtState.ProjectLoaded) {
        Write-Host "EDT MCP и проект '$edtProjectName' доступны." -ForegroundColor Green
    } elseif ($edtState.ServiceAvailable) {
        Write-Host "EDT MCP работает в workspace '$($edtState.Workspace)', но проект '$edtProjectName' там не найден." -ForegroundColor Yellow
    } elseif ($testInstall) {
        Write-Host 'Внешний EDT MCP пока недоступен; внутренняя установка продолжится без EDT-проверки.' -ForegroundColor Yellow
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
}

Write-Step 4 'Установка зависимостей'
$sourceRoot = if (Test-Path (Join-Path $PSScriptRoot 'src\mr_guard')) {
    $PSScriptRoot
} else {
    Split-Path -Parent $PSScriptRoot
}
$payloadSource = Join-Path $sourceRoot 'src\mr_guard'
if (-not (Test-Path (Join-Path $payloadSource '__main__.py'))) {
    throw 'Не найдены файлы приложения. Запускайте мастер из распакованного дистрибутива Axioma MR Guard.'
}
$installRoot = if ($testInstall) { Join-Path $TestRoot 'install' } else { Join-Path $env:LOCALAPPDATA 'Programs\AxiomaMRGuard' }
$configRoot = if ($testInstall) { Join-Path $TestRoot 'config' } else { Join-Path $env:APPDATA 'AxiomaMRGuard' }
$dataRoot = if ($testInstall) { Join-Path $TestRoot 'data' } else { Join-Path $env:LOCALAPPDATA 'AxiomaMRGuard' }
New-Item -ItemType Directory -Force -Path $installRoot, $configRoot, $dataRoot | Out-Null
$runtimeInstaller = Join-Path $sourceRoot 'installer\Install-LocalRuntime.ps1'
if (-not (Test-Path -LiteralPath $runtimeInstaller -PathType Leaf)) {
    $runtimeInstaller = Join-Path $sourceRoot 'Install-LocalRuntime.ps1'
}
if (-not (Test-Path -LiteralPath $runtimeInstaller -PathType Leaf)) { throw 'В дистрибутиве не найден Install-LocalRuntime.ps1.' }
Copy-Item -LiteralPath $runtimeInstaller -Destination (Join-Path $installRoot 'Install-LocalRuntime.ps1') -Force
& $runtimeInstaller -Root $installRoot
if ($LASTEXITCODE -ne 0) { throw "Установка локального runtime завершилась с кодом $LASTEXITCODE." }
$venvRoot = Join-Path $installRoot 'venv'
$venvPython = Join-Path $venvRoot 'Scripts\python.exe'
$venvPythonw = Join-Path $venvRoot 'Scripts\pythonw.exe'
if (-not (Test-Path -LiteralPath $venvPython -PathType Leaf)) { throw 'В локальном runtime не создано окружение приложения.' }
if (-not (Test-Path -LiteralPath $venvPythonw -PathType Leaf)) { throw 'В локальном runtime отсутствует pythonw.exe для запуска GUI без консольного окна.' }
Copy-Item -Path $payloadSource -Destination $installRoot -Recurse -Force
$templateForStartup = Join-Path $sourceRoot 'config.example.toml'
if (-not (Test-Path -LiteralPath $templateForStartup -PathType Leaf)) {
    throw 'В дистрибутиве отсутствует config.example.toml.'
}
Copy-Item -LiteralPath $templateForStartup -Destination (Join-Path $installRoot 'config.example.toml') -Force
$buildInfoSource = Join-Path $sourceRoot 'build-info.json'
if (Test-Path -LiteralPath $buildInfoSource -PathType Leaf) {
    Copy-Item -LiteralPath $buildInfoSource -Destination (Join-Path $installRoot 'build-info.json') -Force
} else {
    Write-Host 'В сборке нет build-info.json; автоматическая проверка обновлений будет недоступна до повторной сборки дистрибутива.' -ForegroundColor Yellow
}
$runnerSource = Join-Path $sourceRoot 'runner'
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'review-mr-axioma.ps1'))) {
    throw 'В дистрибутиве отсутствует review runner.'
}
if (-not (Test-Path -LiteralPath (Join-Path $runnerSource 'bsl-language-server.json'))) {
    throw 'В дистрибутиве отсутствует встроенный профиль BSL LS runner/bsl-language-server.json.'
}
$runnerInstallRoot = Join-Path $installRoot 'runner'
New-Item -ItemType Directory -Force -Path $runnerInstallRoot | Out-Null
Copy-Item -Path (Join-Path $runnerSource '*') -Destination $runnerInstallRoot -Force
$uninstallerSource = Join-Path $sourceRoot 'Uninstall-AxiomaMRGuard.ps1'
if (-not (Test-Path -LiteralPath $uninstallerSource -PathType Leaf)) {
    $uninstallerSource = Join-Path $sourceRoot 'installer\Uninstall-AxiomaMRGuard.ps1'
}
if (-not (Test-Path -LiteralPath $uninstallerSource -PathType Leaf)) { throw 'В дистрибутиве отсутствует деинсталлятор.' }
Copy-Item -LiteralPath $uninstallerSource -Destination (Join-Path $installRoot 'Uninstall-AxiomaMRGuard.ps1') -Force
$uninstallerBatchSource = Join-Path $sourceRoot 'Uninstall.bat'
if (-not (Test-Path -LiteralPath $uninstallerBatchSource -PathType Leaf)) {
    $uninstallerBatchSource = Join-Path $sourceRoot 'installer\Uninstall.bat'
}
if (-not (Test-Path -LiteralPath $uninstallerBatchSource -PathType Leaf)) { throw 'В дистрибутиве отсутствует Uninstall.bat.' }
Copy-Item -LiteralPath $uninstallerBatchSource -Destination (Join-Path $installRoot 'Uninstall.bat') -Force

$runtimeManifestPath = Join-Path $installRoot 'manifest.lock.json'
$runtimeManifest = Get-Content -LiteralPath $runtimeManifestPath -Raw | ConvertFrom-Json
$gitPath = [string]$runtimeManifest.git.path
$pwshPath = [string]$runtimeManifest.powershell.path
$javaPath = [string]$runtimeManifest.java.path
$bslVersion = '1.1.0-rc.9'
$bslJarPath = Join-Path (Join-Path $installRoot 'dependencies') "bsl-language-server-$bslVersion-exec.jar"

$dependencyRoot = Join-Path $installRoot 'dependencies'
New-Item -ItemType Directory -Force -Path $dependencyRoot | Out-Null
$bslJarPath = Join-Path $dependencyRoot "bsl-language-server-$bslVersion-exec.jar"
$expectedBslHash = Get-BslServerDigest
$existingBslHash = if (Test-Path -LiteralPath $bslJarPath -PathType Leaf) {
    (Get-Sha256 $bslJarPath).ToLowerInvariant()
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
    $downloadHash = (Get-Sha256 $downloadPath).ToLowerInvariant()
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
    $text = $text.Replace('"__AXIOMA_GITLAB_URL__"', (ConvertTo-TomlString $axiomaUrl))
    $text = $text.Replace('"__AXIOMA_PROJECT_ID__"', (ConvertTo-TomlString $axiomaProjectId))
    $text = $text.Replace('"__AXIOMA_PROJECT_PATH__"', (ConvertTo-TomlString $axiomaProjectPath))
    $text = $text.Replace('"__AFL_GITLAB_URL__"', (ConvertTo-TomlString $aflUrl))
    $text = $text.Replace('"__AFL_PROJECT_ID__"', (ConvertTo-TomlString $aflProjectId))
    $text = $text.Replace('"__TRACKER_ORG_ID__"', (ConvertTo-TomlString $trackerOrgId))
    $text = $text.Replace('"__TRACKER_ORG_HEADER__"', (ConvertTo-TomlString $trackerOrgHeader))
    $text = $text.Replace('"__TRACKER_ATP_FIELD_ID__"', (ConvertTo-TomlString $trackerAtpFieldId))
    [IO.File]::WriteAllText($configPath, $text, [Text.UTF8Encoding]::new($false))
} else {
    Write-Host "Существующая конфигурация сохранена: $configPath" -ForegroundColor Yellow
}

if (-not $testInstall) {
    if ($axiomaSecret.PersistUser) { Set-UserSecret 'GITLAB_AXIOMA_API_TOKEN' $axiomaToken }
    if ($aflSecret.PersistUser) { Set-UserSecret 'GITLAB_TOKEN' $aflToken }
    if ($sonarSecret.PersistUser) { Set-UserSecret 'SONARQUBE_API_TOKEN' $sonarToken }
    if ($trackerSecret.PersistUser) { Set-UserSecret 'YANDEX_TRACKER_TOKEN' $trackerToken }
    if (-not [string]::IsNullOrWhiteSpace($projectRoot) -and $projectRootChoice.PersistUser) { Set-UserSetting 'AXIOMA_MR_PROJECT_ROOT' $projectRoot }
    if (-not [string]::IsNullOrWhiteSpace($projectRoot) -and -not [string]::IsNullOrWhiteSpace($axiomaGitRemote)) { Set-UserSetting 'AXIOMA_MR_GIT_REMOTE' $axiomaGitRemote }
    if (-not [string]::IsNullOrWhiteSpace($projectRoot) -and -not [string]::IsNullOrWhiteSpace($edtBaseBranch)) { Set-UserSetting 'AXIOMA_MR_EDT_BASE_BRANCH' $edtBaseBranch }
    if ($edtEndpointSetting.PersistUser) {
        Set-UserSetting 'AXIOMA_EDT_MCP_ENDPOINT' $edtEndpoint
        Set-UserSetting 'AXIOMA_EDT_MCP_HEALTH_URL' $edtHealthUrl
    }
    if ($edtProjectSetting.PersistUser) { Set-UserSetting 'AXIOMA_EDT_PROJECT_NAME' $edtProjectName }
    if ($outputRootSetting.PersistUser) { Set-UserSetting 'AXIOMA_MR_OUTPUT_ROOT' $outputRoot }
}

$launcher = Join-Path $installRoot 'AxiomaMRGuard.cmd'
$gitBin = Split-Path -Parent $gitPath
$pwshBin = Split-Path -Parent $pwshPath
$javaBin = Split-Path -Parent $javaPath
$testModeLine = if ($testInstall) { 'set "AXIOMA_MR_GUARD_TEST_MODE=1"' } else { '' }
$launcherText = @"
@echo off
setlocal
set "PATH=$gitBin;$pwshBin;$javaBin;$venvRoot\Scripts;%PATH%"
set "AXIOMA_MR_GIT_PATH=$gitPath"
set "AXIOMA_MR_POWERSHELL=$pwshPath"
set "AXIOMA_MR_JAVA_PATH=$javaPath"
set "AXIOMA_MR_BSL_JAR=$bslJarPath"
set "AXIOMA_MR_REVIEW_SCRIPT=$runnerInstallRoot\review-mr-axioma.ps1"
set "AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT=$runnerInstallRoot\upload-mr-annotations.ps1"
$testModeLine
set "PYTHONPATH=$installRoot"
set "STARTUP_LOG=$dataRoot\startup.log"
cd /d "$installRoot"
if not exist "$venvPython" (
  echo Local runtime is missing. Restoring it...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$installRoot\Install-LocalRuntime.ps1" -Root "$installRoot"
  if errorlevel 1 (
    echo Failed to restore the local runtime. Run the installer again.
    pause
    exit /b 1
  )
)
if not exist "$venvPythonw" (
  echo GUI runtime is missing. Restoring it...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$installRoot\Install-LocalRuntime.ps1" -Root "$installRoot"
  if errorlevel 1 (
    echo Failed to restore the GUI runtime. Run the installer again.
    pause
    exit /b 1
  )
)
"$venvPythonw" -c "import PySide6.QtQuick" >nul 2>nul
if errorlevel 1 (
  echo Qt Quick is missing or damaged. Restoring local runtime...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$installRoot\Install-LocalRuntime.ps1" -Root "$installRoot"
  if errorlevel 1 (
    echo Failed to repair the local runtime. Run the installer again.
    pause
    exit /b 1
  )
)
"$venvPythonw" -m mr_guard.qt_gui --config "$configPath" %* >> "%STARTUP_LOG%" 2>&1
if errorlevel 1 (
  echo Axioma MR Guard failed to start. Diagnostic output:
  type "%STARTUP_LOG%"
  echo.
  echo Log file: "%STARTUP_LOG%"
  pause
  exit /b 1
)
endlocal
"@
Set-Content -LiteralPath $launcher -Value $launcherText -Encoding ASCII
$shortcutPath = ''
if (-not $testInstall) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $shortcutPath = Join-Path $desktop 'Axioma MR Guard.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $venvPythonw
    $shortcut.Arguments = "-m mr_guard.qt_gui --config `"$configPath`""
    $shortcut.WorkingDirectory = $installRoot
    $shortcut.Description = 'Мониторинг MR Аксиомы и АФЛ'
    $shortcut.Save()
}

Write-Step 5 'Завершение и запуск'
Write-Host "Приложение установлено: $installRoot" -ForegroundColor Green
Write-Host "Конфигурация: $configPath" -ForegroundColor Green
Write-Host "Раннеры и правила: $runnerInstallRoot" -ForegroundColor Green
Write-Host "Java: $javaPath; PowerShell 7: $pwshPath" -ForegroundColor Green
Write-Host "BSL Language Server: $bslJarPath" -ForegroundColor Green
if ($shortcutPath) { Write-Host "Ярлык создан на рабочем столе: $shortcutPath" -ForegroundColor Green }
if ([string]::IsNullOrWhiteSpace($projectRoot)) {
    Write-Host 'EDT-часть не привязана к рабочей копии. Заполните AXIOMA_MR_PROJECT_ROOT в пользовательских переменных Windows после клонирования проекта.' -ForegroundColor Yellow
} elseif ([string]::IsNullOrWhiteSpace($axiomaGitRemote) -or [string]::IsNullOrWhiteSpace($edtBaseBranch)) {
    Write-Host 'Имена Git remote и базовой локальной ветки не настроены; EDT-ревью будет недоступно до повторной настройки рабочей копии в мастере.' -ForegroundColor Yellow
}
if (-not $testInstall) {
    Write-Host 'Системные инструменты не менялись. Перезапуск оболочки для обновления PATH не требуется.'
    if (-not $NoLaunch) {
        $launchNow = Read-Host 'Запустить приложение сейчас? [Y/n]'
        if ($launchNow -notmatch '^(n|нет)$') {
            Start-Process -FilePath $venvPythonw -ArgumentList "-m mr_guard.qt_gui --config `"$configPath`"" -WorkingDirectory $installRoot -WindowStyle Hidden
        }
    }
}
