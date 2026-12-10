Set-StrictMode -Version Latest

$script:EdtMcpEndpoint = if ($env:AXIOMA_EDT_MCP_ENDPOINT) {
    $env:AXIOMA_EDT_MCP_ENDPOINT.TrimEnd('/')
} else {
    'http://127.0.0.1:6868/mcp'
}
$script:EdtMcpHealthEndpoint = if ($env:AXIOMA_EDT_MCP_HEALTH_URL) {
    $env:AXIOMA_EDT_MCP_HEALTH_URL
} else {
    $script:EdtMcpEndpoint -replace '/mcp/?$', '/health'
}
$script:EdtProjectName = if ($env:AXIOMA_EDT_PROJECT_NAME) {
    $env:AXIOMA_EDT_PROJECT_NAME
} else {
    ''
}
$script:EdtGitRemoteName = if (-not [string]::IsNullOrWhiteSpace($env:AXIOMA_MR_GIT_REMOTE)) {
    $env:AXIOMA_MR_GIT_REMOTE.Trim()
} else {
    'axioma'
}
$script:EdtBaseBranch = if (-not [string]::IsNullOrWhiteSpace($env:AXIOMA_MR_EDT_BASE_BRANCH)) {
    $env:AXIOMA_MR_EDT_BASE_BRANCH.Trim()
} else {
    'axioma-dev'
}

function Get-EdtField {
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Test-AflReviewCancellation {
    $cancelPath = [string]$env:AXIOMA_MR_CANCEL_FILE
    if (-not [string]::IsNullOrWhiteSpace($cancelPath) -and (Test-Path -LiteralPath $cancelPath -PathType Leaf)) {
        throw [System.OperationCanceledException]::new('EDT review cancellation requested.')
    }
}

function Invoke-EdtTool {
    param([string]$Name, [hashtable]$Arguments = @{}, [string]$Endpoint = $script:EdtMcpEndpoint)
    Test-AflReviewCancellation
    $request = @{ jsonrpc = '2.0'; id = [int](Get-Random -Minimum 1000 -Maximum 2147483000); method = 'tools/call'; params = @{ name = $Name; arguments = $Arguments } } | ConvertTo-Json -Depth 30
    $response = Invoke-RestMethod -Uri $Endpoint -Method Post -TimeoutSec 30 -Headers @{ Accept = 'application/json, text/event-stream'; 'Content-Type' = 'application/json' } -Body $request
    Test-AflReviewCancellation
    if (Get-EdtField $response 'error') { throw "EDT MCP $Name failed: $((Get-EdtField $response.error 'message'))" }
    $toolResult = Get-EdtField $response 'result'
    if (Get-EdtField $toolResult 'isError') {
        $errorText = (@((Get-EdtField $toolResult 'content') | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join [Environment]::NewLine)
        throw "EDT MCP $Name failed: $errorText"
    }
    $parts = @((Get-EdtField $toolResult 'content') | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text })
    if ($parts.Count -eq 0) { return $toolResult }
    $joined = $parts -join [Environment]::NewLine
    try { return ($joined | ConvertFrom-Json -ErrorAction Stop) } catch { return $joined }
}

function Invoke-EdtJobIfNeeded {
    param($Result)
    $current = $Result
    $jobId = [string](Get-EdtField $current 'jobId')
    if ($jobId) {
        do {
            Test-AflReviewCancellation
            $current = Invoke-EdtTool -Name 'job' -Arguments @{ jobId = $jobId; action = 'wait'; waitSeconds = 5 }
            $status = [string](Get-EdtField $current 'status')
        } while ($status -match '^(started|running|pending)$')
        if ($status -match '^(failed|error|cancelled|canceled)$' -or (Get-EdtField $current 'error')) {
            throw "EDT job $jobId failed: $($current | ConvertTo-Json -Depth 8 -Compress)"
        }
    }
    $settled = Get-EdtField $current 'buildJobsSettled'
    if ($null -ne $settled -and -not $settled) {
        throw 'EDT build jobs did not settle; refusing incomplete validation results.'
    }
    return $current
}

function Invoke-EdtRefreshAndBuild {
    param([string]$ProjectName)
    Test-AflReviewCancellation
    $result = Invoke-EdtTool -Name 'refresh_workspace' -Arguments @{ projectName = $ProjectName; build = $true }
    return (Invoke-EdtJobIfNeeded -Result $result)
}

function Get-EdtMarkerFingerprint {
    param([object[]]$Markers)
    $signatures = @(
        foreach ($marker in $Markers) {
            @(
                [string](Get-EdtField $marker 'checkId')
                [string](Get-EdtField $marker 'message')
                [string](Get-EdtField $marker 'severity')
                [string](Get-EdtField $marker 'object')
                [string](Get-EdtField $marker 'location')
                [string](Get-EdtField $marker 'source')
            ) -join [char]31
        }
    )
    [Array]::Sort($signatures, [StringComparer]::Ordinal)
    $payload = [string]::Join("`n", [string[]]$signatures)
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($payload))
    return [Convert]::ToHexString($hash)
}

function Invoke-AflGit {
    param([string]$RepositoryRoot, [string[]]$GitArguments)
    $output = & git -C $RepositoryRoot @GitArguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Git failed ($($GitArguments -join ' ')): $($output -join ' ')" }
    return ($output -join [Environment]::NewLine).Trim()
}

function Get-EdtObjectsFromChanges {
    param([object[]]$Changes)
    $types = @{
        Catalogs = 'Catalog'; Documents = 'Document'; Enumerations = 'Enum'; CommonModules = 'CommonModule'
        CommonForms = 'CommonForm'
        DataProcessors = 'DataProcessor'; Reports = 'Report'; InformationRegisters = 'InformationRegister'
        AccumulationRegisters = 'AccumulationRegister'; AccountingRegisters = 'AccountingRegister'
        CalculationRegisters = 'CalculationRegister'; BusinessProcesses = 'BusinessProcess'; Tasks = 'Task'
        Subsystems = 'Subsystem'; Roles = 'Role'; ExchangePlans = 'ExchangePlan'; Constants = 'Constant'
        DocumentJournals = 'DocumentJournal'; Sequences = 'Sequence'; ChartsOfAccounts = 'ChartOfAccounts'
        ChartsOfCharacteristicTypes = 'ChartOfCharacteristicTypes'; ChartsOfCalculationTypes = 'ChartOfCalculationTypes'
    }
    $objects = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($change in $Changes) {
        foreach ($path in @([string]$change.new_path, [string]$change.old_path)) {
            if ($path -notmatch '^src/afl_uh_conf/src/(?<folder>[^/]+)/(?<name>[^/]+)/') { continue }
            if (-not $types.ContainsKey($Matches.folder)) { continue }
            $fqn = '{0}.{1}' -f $types[$Matches.folder], $Matches.name
            if (-not $objects.ContainsKey($fqn)) {
                $objects.Add($fqn, [PSCustomObject]@{ Name = $fqn; Paths = [System.Collections.Generic.List[string]]::new() })
            }
            $normalizedPath = $path.Replace('\', '/')
            if (-not $objects[$fqn].Paths.Contains($normalizedPath)) { $objects[$fqn].Paths.Add($normalizedPath) }
        }
    }
    return @($objects.Values)
}

function Get-EdtMarkersForObjects {
    param([object[]]$Objects, [string]$ProjectName)
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($objectInfo in $Objects) {
        $previousFingerprint = ''
        $stableReads = 0
        $stableMarkers = $null
        for ($attempt = 1; $attempt -le 8; $attempt++) {
            $result = Invoke-EdtTool -Name 'get_validation_errors' -Arguments @{
                # Keep the server-side long poll well below Invoke-EdtTool's 30-second
                # HTTP deadline so a normal wait for EDT markers cannot cancel the request.
                scope = 'object'; projectName = $ProjectName; objectName = $objectInfo.Name; limit = 2000; waitSeconds = 10
            }
            if ($result.markersReady -ne $true) {
                $stableReads = 0
                $previousFingerprint = ''
                if ($attempt -lt 8) { Start-Sleep -Seconds 5 }
                continue
            }
            if ([int]$result.returned -lt [int]$result.total) {
                throw "EDT markers are truncated for $($objectInfo.Name): $($result.returned)/$($result.total)."
            }
            $currentMarkers = @($result.markers)
            $fingerprint = Get-EdtMarkerFingerprint -Markers $currentMarkers
            if ($fingerprint -eq $previousFingerprint) {
                $stableReads++
            } else {
                $previousFingerprint = $fingerprint
                $stableReads = 1
            }
            $stableMarkers = $currentMarkers
            if ($stableReads -ge 3) { break }
            if ($attempt -lt 8) { Start-Sleep -Seconds 5 }
        }
        if ($stableReads -lt 3 -or $null -eq $stableMarkers) {
            throw "EDT markers for $($objectInfo.Name) did not stabilize after refresh/build; refusing to compare a possibly stale snapshot."
        }
        foreach ($marker in $stableMarkers) {
            $all.Add([PSCustomObject]@{
                CheckId = [string](Get-EdtField $marker 'checkId'); Message = [string](Get-EdtField $marker 'message'); Severity = [string](Get-EdtField $marker 'severity')
                Object = [string](Get-EdtField $marker 'object'); Location = [string](Get-EdtField $marker 'location'); Source = [string](Get-EdtField $marker 'source'); ObjectName = [string]$objectInfo.Name
                Paths = @($objectInfo.Paths)
            })
        }
    }
    return @($all)
}

function Get-EdtRuleForMarker {
    param($Marker, [object[]]$Rules, [hashtable]$DescriptionCache, [string]$ProjectName)
    $uid = ''; $title = ''
    if ($Marker.CheckId) {
        if (-not $DescriptionCache.ContainsKey($Marker.CheckId)) {
            try {
                $DescriptionCache[$Marker.CheckId] = Invoke-EdtTool -Name 'get_check_description' -Arguments @{ checkId = $Marker.CheckId; projectName = $ProjectName }
            } catch { $DescriptionCache[$Marker.CheckId] = $null }
        }
        $description = $DescriptionCache[$Marker.CheckId]
        if ($description -and $description.matches -and $description.matches.Count -gt 0) {
            $uid = [string]$description.matches[0].uid
            $title = [string]$description.matches[0].title
        }
    }
    $ruleMatches = @()
    if ($uid) { $ruleMatches = @($Rules | Where-Object { $_.internalCode -ieq $uid }) }
    if ($ruleMatches.Count -eq 0) {
        foreach ($candidate in @($Marker.Message, $title)) {
            if (-not $candidate) { continue }
            $ruleMatches = @($Rules | Where-Object { $_.internalCode -ieq $candidate -or $_.name -ieq $candidate })
            if ($ruleMatches.Count -gt 0) { break }
        }
    }
    if ($ruleMatches.Count -eq 0) {
        foreach ($rule in $Rules) {
            if ([string]$rule.internalCode -match '%\d+') {
                $pattern = [regex]::Escape([string]$rule.internalCode)
                $pattern = [regex]::Replace($pattern, '%\d+', '.+?')
                if ([string]$Marker.Message -match ('^' + $pattern + '$')) { $ruleMatches += $rule }
            }
        }
    }
    if ($ruleMatches.Count -eq 1) { return $ruleMatches[0] }
    return $null
}

function Get-EdtMarkerPaths {
    param($Marker, [string]$RuleKey)

    $paths = @($Marker.Paths | ForEach-Object { ([string]$_).Replace('\', '/') })
    $object = [string]$Marker.Object
    $location = [string]$Marker.Location
    $expectedSuffix = $null

    if ($RuleKey -in @('EDT-166', 'EDT-168') -and $location -match '^[А-Яа-яЁёA-Za-z0-9_]+$') {
        $expectedSuffix = "/Attributes/$location/ExtInfo/ListSettings.dcss"
    }
    elseif ($object -match '\.Форма\.(?<form>[^.]+)\.Форма\.Модуль$') {
        $expectedSuffix = "/Forms/$($Matches.form)/Module.bsl"
    }
    elseif ($object -match '\.Форма\.(?<form>[^.]+)\.Форма$') {
        $expectedSuffix = "/Forms/$($Matches.form)/Form.form"
    }
    elseif ($object -match '\.МодульОбъекта$') {
        $expectedSuffix = '/ObjectModule.bsl'
    }
    elseif ($object -match '\.МодульМенеджера$') {
        $expectedSuffix = '/ManagerModule.bsl'
    }
    elseif ($object -match '\.Права$') {
        $expectedSuffix = '/Rights.rights'
    }
    elseif ($object -match '\.Модуль$') {
        $expectedSuffix = '/Module.bsl'
    }

    if (-not $expectedSuffix) { return $paths }
    $matches = @($paths | Where-Object { $_.EndsWith($expectedSuffix, [StringComparison]::OrdinalIgnoreCase) })
    if ($matches.Count -gt 0) { return $matches }

    # EDT can report a module-level finding when only the object's .mdo changed.
    # Derive the conventional module file path from that object's metadata path.
    if ($expectedSuffix -match '^/(ObjectModule|ManagerModule)\.bsl$') {
        $metadataPath = $paths | Where-Object { $_ -match '(?i)/[^/]+\.mdo$' } | Select-Object -First 1
        if ($metadataPath) { return @($metadataPath -replace '/[^/]+\.mdo$', $expectedSuffix) }
    }
    return $paths
}

function ConvertTo-EdtIssueCounts {
    param([object[]]$Markers, [object[]]$Rules, [hashtable]$DescriptionCache, [string]$ProjectName)
    $counts = @{}; $unmapped = 0
    foreach ($marker in $Markers) {
        $rule = Get-EdtRuleForMarker -Marker $marker -Rules $Rules -DescriptionCache $DescriptionCache -ProjectName $ProjectName
        if (-not $rule) { $unmapped++; continue }
        # EDT line numbers can shift when unrelated lines are inserted earlier in a module.
        # Some rule messages repeat those locations (EDT-206) or embed source locations in a call path
        # (EDT-66); normalize only those location fragments before comparing baseline counts.
        $identityMessage = [string]$marker.Message
        switch ([string]$rule.ruleKey) {
            'EDT-206' { $identityMessage = [regex]::Replace($identityMessage, '\d+', '#') }
            'EDT-66'  { $identityMessage = [regex]::Replace($identityMessage, '\{\d+\}', '{#}') }
        }
        $identity = @($rule.ruleKey, $marker.ObjectName, $identityMessage) -join [char]31
        $markerPaths = @(Get-EdtMarkerPaths -Marker $marker -RuleKey ([string]$rule.ruleKey))
        if (-not $counts.ContainsKey($identity)) {
            $counts[$identity] = [PSCustomObject]@{
                RuleKey = [string]$rule.ruleKey; RuleName = [string]$rule.name; Severity = [string]$rule.severity
                Type = [string]$rule.type; ObjectName = [string]$marker.ObjectName; Object = [string]$marker.Object
                Location = [string]$marker.Location; Locations = [System.Collections.Generic.List[string]]::new()
                Message = [string]$marker.Message; Paths = $markerPaths; Count = 0
            }
        }
        if (-not $counts[$identity].Locations.Contains([string]$marker.Location)) {
            $counts[$identity].Locations.Add([string]$marker.Location)
        }
        $counts[$identity].Count++
    }
    return [PSCustomObject]@{ Counts = $counts; UnmappedCount = $unmapped }
}

function Get-EdtFindingVerification {
    param(
        [Parameter(Mandatory = $true)]$Finding,
        [Parameter(Mandatory = $true)][string]$RepositoryRoot
    )

    $result = [PSCustomObject]@{ State = 'not_checked'; Details = '' }
    if ([string]$Finding.RuleKey -eq 'EDT-23') {
        $methodMatch = [regex]::Match([string]$Finding.Message, '(?i)неиспользуемый метод\s+["''](?<name>[^"'']+)["'']')
        if (-not $methodMatch.Success) { return $result }
        $methodName = $methodMatch.Groups['name'].Value
        $sourcePath = @($Finding.Paths | Where-Object { $_ -match '(?i)/(?:Module|ObjectModule|ManagerModule)\.bsl$' } | Select-Object -First 1)
        if ($sourcePath.Count -eq 0) { return $result }
        $sourceFullPath = Join-Path $RepositoryRoot ($sourcePath[0] -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $sourceFullPath)) { return $result }
        $scopeDirectory = Split-Path -Parent $sourceFullPath
        $scopeFiles = @(Get-ChildItem -LiteralPath $scopeDirectory -Recurse -File -Include '*.bsl', '*.form', '*.mdo', '*.dcss' -ErrorAction SilentlyContinue)
        $methodPattern = '(?<![А-Яа-яЁёA-Za-z0-9_])' + [regex]::Escape($methodName) + '(?![А-Яа-яЁёA-Za-z0-9_])'
        $uses = @(
            foreach ($scopeFile in $scopeFiles) {
                foreach ($sourceLine in [IO.File]::ReadAllLines($scopeFile.FullName)) {
                    if ($scopeFile.FullName -eq $sourceFullPath -and $sourceLine -match ('^\s*(?:Процедура|Функция)\s+' + [regex]::Escape($methodName) + '\s*\(')) { continue }
                    if ($sourceLine -match '^\s*//') { continue }
                    if ($sourceLine -match $methodPattern) { '{0}: {1}' -f $scopeFile.FullName, $sourceLine.Trim() }
                }
            }
        )
        if ($uses.Count -gt 0) {
            $result.State = 'reference_found'
            $result.Details = "Найдены внешние ссылки на метод '$methodName' в исходниках/метаданных: $($uses -join '; ')"
        } else {
            $result.State = 'no_references_confirmed'
            $result.Details = "Выполнен поиск по дереву исходников MR; кроме объявления, ссылок или привязки обработчика '$methodName' не найдено. EDT-23 подтверждён дополнительной проверкой."
        }
        return $result
    }

    if ([string]$Finding.RuleKey -in @('EDT-166', 'EDT-168')) {
        $listPath = @($Finding.Paths | Where-Object { $_ -match '(?i)/Forms/[^/]+/Attributes/[^/]+/ExtInfo/ListSettings\.dcss$' } | Select-Object -First 1)
        $formPath = @($Finding.Paths | Where-Object { $_ -match '(?i)/Forms/[^/]+/Form\.form$' } | Select-Object -First 1)
        if ($formPath.Count -eq 0 -and $listPath.Count -gt 0) {
            $formPath = @($listPath[0] -replace '/Attributes/[^/]+/ExtInfo/ListSettings\.dcss$', '/Form.form')
        }
        if ($listPath.Count -eq 0 -or $formPath.Count -eq 0) { return $result }
        $listFullPath = Join-Path $RepositoryRoot ($listPath[0] -replace '/', [IO.Path]::DirectorySeparatorChar)
        $formFullPath = Join-Path $RepositoryRoot ($formPath[0] -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $listFullPath) -or -not (Test-Path -LiteralPath $formFullPath)) { return $result }
        $listText = [IO.File]::ReadAllText($listFullPath)
        $formText = [IO.File]::ReadAllText($formFullPath)
        $linkIsDisplayed = $formText -match '(?is)<dataPath[^>]*>\s*<segments>[^<]*\.Ссылка</segments>'
        $linkIsInSettings = $listText -match '(?i)(?:Ссылка|useAlways|ИспользоватьВсегда)'
        if ($linkIsDisplayed -or $linkIsInSettings) {
            $result.State = 'metadata_contradicts_finding'
            $result.Details = "Перекрёстная проверка Form.form/ListSettings.dcss нашла упоминание реквизита Ссылка (в таблице=$linkIsDisplayed, в настройках=$linkIsInSettings); требуется ручная сверка модели EDT."
        } else {
            $result.State = 'metadata_confirms_finding'
            $result.Details = 'Перекрёстная проверка Form.form и ListSettings.dcss не нашла вывода Ссылка или настройки её использования; замечание подтверждается метаданными.'
        }
        return $result
    }

    if ([string]$Finding.RuleKey -in @('EDT-51', 'EDT-52', 'EDT-54') -and
        [string]$Finding.ObjectName -eq 'Role.ПолныеПрава') {
        $rightsPath = @($Finding.Paths | Where-Object { $_ -match '(?i)/Roles/ПолныеПрава/Rights\.rights$' } | Select-Object -First 1)
        if ($rightsPath.Count -eq 0) { return $result }
        $rightsFullPath = Join-Path $RepositoryRoot ($rightsPath[0] -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $rightsFullPath)) { return $result }
        $result.State = 'full_access_role_confirmed_review_required'
        $result.Details = 'Маркер относится к Rights.rights роли ПолныеПрава. Для этой системной роли широкие права могут быть ожидаемы; раннер не подавляет предупреждение автоматически — следует подтвердить, что добавление права согласовано с политикой проекта.'
        return $result
    }

    if ([string]$Finding.RuleKey -eq 'EDT-160') {
        $modulePath = @($Finding.Paths | Where-Object { $_ -match '(?i)/Forms/[^/]+/Module\.bsl$' } | Select-Object -First 1)
        if ($modulePath.Count -eq 0) { return $result }
        $moduleFullPath = Join-Path $RepositoryRoot ($modulePath[0] -replace '/', [IO.Path]::DirectorySeparatorChar)
        if (-not (Test-Path -LiteralPath $moduleFullPath)) { return $result }
        $lineMatch = [regex]::Match([string]$Finding.Location, '(?i)строка\s+(?<line>\d+)')
        if (-not $lineMatch.Success) { return $result }
        $lines = [IO.File]::ReadAllLines($moduleFullPath)
        $lineIndex = [int]$lineMatch.Groups['line'].Value - 1
        if ($lineIndex -lt 0 -or $lineIndex -ge $lines.Length) { return $result }
        $region = $null
        for ($i = $lineIndex; $i -ge 0; $i--) {
            if ($lines[$i] -match '^\s*#Область\s+(?<name>\S+)') { $region = $Matches.name; break }
            if ($lines[$i] -match '^\s*#КонецОбласти') { break }
        }
        $expectedRegion = [regex]::Match([string]$Finding.Message, 'область\s+["''](?<name>[^"'']+)["'']')
        if ($expectedRegion.Success -and $region -and $region -eq $expectedRegion.Groups['name'].Value) {
            $result.State = 'region_name_matches_handler_group'
            $result.Details = "Доп.проверка подтвердила, что метод находится именно в заявленной области '$region'; название области соответствует группе обработчиков элемента. Проверка EDT-160 всё равно оставлена для ручного решения, так как правило требует переноса."
        } else {
            $result.State = 'region_mismatch_confirmed'
            $result.Details = "Доп.проверка исходника: фактическая область '$region' отличается от указанной правилом EDT-160."
        }
        return $result
    }
    return $result
}

function Invoke-AflEdtMrReview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$MergeRequest, [Parameter(Mandatory = $true)][object[]]$Changes,
        [Parameter(Mandatory = $true)][string]$ProjectRoot, [Parameter(Mandatory = $true)][string]$GitLabToken,
        [Parameter(Mandatory = $true)][string]$RulesPath, [Parameter(Mandatory = $true)][string]$OutputDirectory,
        [switch]$ConfirmEdtReview
    )

    $rulesData = Get-Content -LiteralPath $RulesPath -Raw | ConvertFrom-Json
    if ([int]$rulesData.ruleCount -ne 209 -or @($rulesData.rules).Count -ne 209) { throw 'AFL EDT rule snapshot must contain exactly 209 active rules.' }
    $objects = @(Get-EdtObjectsFromChanges -Changes $Changes)
    if ($objects.Count -eq 0) { throw 'Changed paths could not be mapped to EDT metadata objects.' }
    $mappedPaths = @($objects | ForEach-Object { $_.Paths } | ForEach-Object { [string]$_ })
    $unmappedPaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($change in $Changes) {
        foreach ($path in @([string]$change.new_path, [string]$change.old_path)) {
            # The root configuration descriptor is not a single metadata object.
            # Concrete metadata files in this MR still define the EDT validation scope.
            if ($path -ieq 'src/afl_uh_conf/src/Configuration/Configuration.mdo') { continue }
            if ($path -like 'src/afl_uh_conf/src/*' -and $mappedPaths -notcontains $path) { [void]$unmappedPaths.Add($path) }
        }
    }
    if ($unmappedPaths.Count -gt 0) {
        $unmappedList = @($unmappedPaths | Sort-Object)
        throw "EDT scope is incomplete; changed project files could not be mapped to metadata objects: $($unmappedList -join ', ')"
    }

    $repo = Invoke-AflGit -RepositoryRoot $ProjectRoot -GitArguments @('rev-parse', '--show-toplevel')
    $branch = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('branch', '--show-current')
    $dirty = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('status', '--porcelain', '--untracked-files=all')
    if ($dirty) { throw 'EDT review stopped: the Git working tree is not clean.' }
    $originalHead = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', 'HEAD')
    if (-not $branch) { throw 'EDT review cannot restore the original state because HEAD is detached.' }
    $knownRemoteOutput = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('remote')
    $knownRemotes = @($knownRemoteOutput -split "`r?`n" | Where-Object { $_ })
    if ($knownRemotes -cnotcontains $script:EdtGitRemoteName) {
        throw "Git remote '$($script:EdtGitRemoteName)' не найден. Повторно запустите установщик и выберите remote Аксиомы."
    }
    $knownBranchOutput = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('for-each-ref', '--format=%(refname:short)', 'refs/heads')
    $knownBranches = @($knownBranchOutput -split "`r?`n" | Where-Object { $_ })
    if ($knownBranches -cnotcontains $script:EdtBaseBranch) {
        throw "Локальная базовая ветка '$($script:EdtBaseBranch)' не найдена. Получите её в Git и повторно запустите установщик для выбора базовой ветки."
    }
    $remoteUrl = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('remote', 'get-url', $script:EdtGitRemoteName)
    $remoteUri = [Uri]$remoteUrl
    $configuredGitLabUrl = [Uri]$env:AXIOMA_MR_AXIOMA_GITLAB_URL
    $configuredProjectPath = ([string]$env:AXIOMA_MR_AXIOMA_PROJECT_PATH).Trim('/')
    $remoteProjectPath = $remoteUri.AbsolutePath.TrimEnd('/')
    if ($remoteProjectPath.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
        $remoteProjectPath = $remoteProjectPath.Substring(0, $remoteProjectPath.Length - 4)
    }
    $remoteProjectPath = $remoteProjectPath.Trim('/')
    if ($remoteUri.Host -ne $configuredGitLabUrl.Host -or $remoteUri.Port -ne $configuredGitLabUrl.Port -or
        ($configuredProjectPath -and $remoteProjectPath -ne $configuredProjectPath)) {
        throw "Git remote '$($script:EdtGitRemoteName)' must match the GitLab URL and project path configured in MR Guard."
    }

    $health = Invoke-RestMethod -Uri $script:EdtMcpHealthEndpoint -TimeoutSec 3
    if ($health.status -ne 'ok' -or -not ($health.projects -contains $script:EdtProjectName)) { throw 'EDT companion/project is unavailable.' }
    $projects = @(Invoke-EdtTool -Name 'list_workspace_projects')
    $project = $projects | Where-Object { $_.name -eq $script:EdtProjectName -and $_.open } | Select-Object -First 1
    if (-not $project -or [IO.Path]::GetFullPath($project.path) -ne [IO.Path]::GetFullPath($ProjectRoot)) {
        throw "Open EDT project '$($script:EdtProjectName)' path differs from configured ProjectRoot."
    }
    $debugState = Invoke-EdtTool -Name 'getState'
    if ($debugState.targets -and @($debugState.targets).Count -gt 0) { throw 'An EDT debug session is active; stopping before Git changes.' }
    if (-not $ConfirmEdtReview -and (Read-Host "EDT will switch from '$branch' to $($script:EdtBaseBranch), validate base/head for MR !$($MergeRequest.iid), then restore '$branch'. Confirm EDT is idle and type YES") -cne 'YES') {
        throw 'EDT workspace switch was not confirmed.'
    }

    $lockDir = Join-Path $env:LOCALAPPDATA 'AFL-MR-Review'
    New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    $lock = $null; $switched = $false
    $cfgCount = [int]$env:GIT_CONFIG_COUNT; $cfgIndex = $cfgCount
    $cfgKey = "GIT_CONFIG_KEY_$cfgIndex"; $cfgValue = "GIT_CONFIG_VALUE_$cfgIndex"
    $oldCount = $env:GIT_CONFIG_COUNT
    $oldKey = [Environment]::GetEnvironmentVariable($cfgKey, 'Process')
    $oldValue = [Environment]::GetEnvironmentVariable($cfgValue, 'Process')
    try {
        $lock = [IO.File]::Open((Join-Path $lockDir 'edt-review.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        if ($branch -ne $script:EdtBaseBranch) {
            $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('switch', '--quiet', $script:EdtBaseBranch)
            $switched = $true
        }
        $env:GIT_CONFIG_COUNT = [string]($cfgCount + 1)
        [Environment]::SetEnvironmentVariable($cfgKey, 'http.extraHeader', 'Process')
        [Environment]::SetEnvironmentVariable($cfgValue, "PRIVATE-TOKEN: $GitLabToken", 'Process')
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('fetch', '--quiet', '--no-tags', $script:EdtGitRemoteName, "refs/heads/$($MergeRequest.target_branch)")
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('fetch', '--quiet', '--no-tags', $script:EdtGitRemoteName, "refs/merge-requests/$($MergeRequest.iid)/head")
        $fetchedHead = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', 'FETCH_HEAD')
        $sourceSha = [string]$MergeRequest.diff_refs.head_sha
        if ($fetchedHead -ne $sourceSha) { throw 'MR HEAD changed after GitLab API read; retry the review.' }
        $baseSha = [string]$MergeRequest.diff_refs.start_sha
        if (-not $baseSha) { $baseSha = [string]$MergeRequest.diff_refs.base_sha }
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('cat-file', '-e', "$baseSha^{commit}")
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('cat-file', '-e', "$sourceSha^{commit}")
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', $oldCount, 'Process')
        [Environment]::SetEnvironmentVariable($cfgKey, $oldKey, 'Process')
        [Environment]::SetEnvironmentVariable($cfgValue, $oldValue, 'Process')

        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('switch', '--quiet', '--detach', $baseSha); $switched = $true
        $checkedOutBase = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', 'HEAD')
        if ($checkedOutBase -ne $baseSha) { throw "EDT baseline checkout mismatch: expected $baseSha, got $checkedOutBase." }
        $null = Invoke-EdtRefreshAndBuild -ProjectName $script:EdtProjectName
        $baseMarkers = @(Get-EdtMarkersForObjects -Objects $objects -ProjectName $script:EdtProjectName)
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('switch', '--quiet', '--detach', $sourceSha)
        $checkedOutSource = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', 'HEAD')
        if ($checkedOutSource -ne $sourceSha) { throw "EDT MR checkout mismatch: expected $sourceSha, got $checkedOutSource." }
        $null = Invoke-EdtRefreshAndBuild -ProjectName $script:EdtProjectName
        $sourceMarkers = @(Get-EdtMarkersForObjects -Objects $objects -ProjectName $script:EdtProjectName)

        $markerCountDelta = [Math]::Abs($sourceMarkers.Count - $baseMarkers.Count)
        $largestSnapshot = [Math]::Max($sourceMarkers.Count, $baseMarkers.Count)
        $materialDeltaLimit = [Math]::Max(100, [Math]::Ceiling($largestSnapshot * 0.25))
        if ($markerCountDelta -gt $materialDeltaLimit) {
            throw "EDT marker snapshots changed implausibly after refresh/build (baseline=$($baseMarkers.Count), MR=$($sourceMarkers.Count), delta=$markerCountDelta). EDT findings were withheld; rerun after the workspace finishes refreshing."
        }

        $descriptionCache = @{}
        $baseCounts = ConvertTo-EdtIssueCounts -Markers $baseMarkers -Rules @($rulesData.rules) -DescriptionCache $descriptionCache -ProjectName $script:EdtProjectName
        $sourceCounts = ConvertTo-EdtIssueCounts -Markers $sourceMarkers -Rules @($rulesData.rules) -DescriptionCache $descriptionCache -ProjectName $script:EdtProjectName
        $findings = [System.Collections.Generic.List[object]]::new()
        $filteredFindings = [System.Collections.Generic.List[object]]::new()
        foreach ($identity in $sourceCounts.Counts.Keys) {
            $previous = if ($baseCounts.Counts.ContainsKey($identity)) { [int]$baseCounts.Counts[$identity].Count } else { 0 }
            $delta = [int]$sourceCounts.Counts[$identity].Count - $previous
            if ($delta -gt 0) {
                $sourceFinding = $sourceCounts.Counts[$identity]
                if ([string]$sourceFinding.RuleKey -eq 'EDT-23') {
                    $methodMatch = [regex]::Match([string]$sourceFinding.Message, '(?i)неиспользуемый метод\s+["''](?<name>[^"'']+)["'']')
                    if ($methodMatch.Success) {
                        $methodName = $methodMatch.Groups['name'].Value
                        $methodPattern = '(?<![А-Яа-яЁёA-Za-z0-9_])' + [regex]::Escape($methodName) + '(?![А-Яа-яЁёA-Za-z0-9_])'
                        $sourceFileChanged = $false
                        $methodMentionedInDiff = $false
                        foreach ($change in $Changes) {
                            foreach ($changePath in @([string]$change.new_path, [string]$change.old_path)) {
                                if ($sourceFinding.Paths -contains $changePath.Replace('\', '/')) { $sourceFileChanged = $true }
                            }
                            foreach ($diffLine in ([string]$change.diff -split "`r?`n")) {
                                if ($diffLine -match '^[+-](?![+-])' -and $diffLine -match $methodPattern) {
                                    $methodMentionedInDiff = $true
                                }
                            }
                        }
                        if (-not $sourceFileChanged -and -not $methodMentionedInDiff) {
                            $filteredFindings.Add([PSCustomObject]@{
                                RuleKey = [string]$sourceFinding.RuleKey; ObjectName = [string]$sourceFinding.ObjectName
                                Message = [string]$sourceFinding.Message; Paths = @($sourceFinding.Paths)
                                Reason = 'Метод находится в неизменённом файле, а в изменённых строках diff нет его объявления или ссылок; EDT нашёл существующее замечание в области затронутого объекта, но связь с этим MR не подтверждена.'
                                Verification = (Get-EdtFindingVerification -Finding $sourceFinding -RepositoryRoot $repo)
                            })
                            continue
                        }
                    }
                }
                $baseLocations = if ($baseCounts.Counts.ContainsKey($identity)) { @($baseCounts.Counts[$identity].Locations) } else { @() }
                $newLocations = @($sourceFinding.Locations | Where-Object { $baseLocations -notcontains $_ })
                $locationIsExact = $newLocations.Count -eq $delta
                $location = if ($locationIsExact) { $newLocations -join ', ' } else { "не удалось однозначно сопоставить $delta новое(ых) срабатывание(й)" }
                $findings.Add([PSCustomObject]@{
                    RuleKey = $sourceFinding.RuleKey; RuleName = $sourceFinding.RuleName; Severity = $sourceFinding.Severity
                    Type = $sourceFinding.Type; ObjectName = $sourceFinding.ObjectName; Object = $sourceFinding.Object
                    Location = $location; Locations = $newLocations; LocationIsExact = $locationIsExact
                    Message = $sourceFinding.Message; Paths = $sourceFinding.Paths; Count = $delta
                    Verification = (Get-EdtFindingVerification -Finding $sourceFinding -RepositoryRoot $repo)
                })
            }
        }
        $result = [PSCustomObject]@{
            status = 'completed'; profile = [string]$rulesData.profile; activeRuleCount = [int]$rulesData.ruleCount
            baselineSha = $baseSha; headSha = $sourceSha; objectsChecked = @($objects | ForEach-Object { $_.Name })
            findings = @($findings); sourceUnmappedMarkers = [int]$sourceCounts.UnmappedCount
            baselineUnmappedMarkers = [int]$baseCounts.UnmappedCount; sourceMarkerCount = $sourceMarkers.Count
            baselineMarkerCount = $baseMarkers.Count; filteredFindings = @($filteredFindings)
        }
        $result | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $OutputDirectory 'edt-review.json') -Encoding UTF8
        return $result
    }
    finally {
        [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', $oldCount, 'Process')
        [Environment]::SetEnvironmentVariable($cfgKey, $oldKey, 'Process')
        [Environment]::SetEnvironmentVariable($cfgValue, $oldValue, 'Process')
        try {
            if ($switched) {
                $reviewCancelled = -not [string]::IsNullOrWhiteSpace([string]$env:AXIOMA_MR_CANCEL_FILE) -and
                    (Test-Path -LiteralPath $env:AXIOMA_MR_CANCEL_FILE -PathType Leaf)
                $currentDirty = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('status', '--porcelain', '--untracked-files=all')
                if ($currentDirty) { throw 'Files changed during EDT validation. Preserving them; refusing automatic branch switch.' }
                $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('switch', '--quiet', '--detach', $originalHead)
                $originalBranchRef = "refs/heads/$branch"
                $branchHead = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', '--verify', $originalBranchRef)
                if ($branchHead -ne $originalHead) {
                    throw "Original branch '$branch' moved during EDT validation; preserving detached HEAD at $originalHead."
                }
                # The detached HEAD is already at the original branch commit. Reattach HEAD
                # symbolically so Git does not rewrite the large index a second time.
                $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('symbolic-ref', 'HEAD', $originalBranchRef)
                if ((Invoke-AflGit -RepositoryRoot $repo -GitArguments @('branch', '--show-current')) -ne $branch) {
                    throw "Could not reattach HEAD to '$branch'."
                }
                if ((Invoke-AflGit -RepositoryRoot $repo -GitArguments @('rev-parse', 'HEAD')) -ne $originalHead) { throw "Could not restore '$branch' to its original commit." }
                if (-not $reviewCancelled) {
                    $null = Invoke-EdtJobIfNeeded -Result (Invoke-EdtTool -Name 'refresh_workspace' -Arguments @{ projectName = $script:EdtProjectName; build = $true })
                }
            }
        }
        finally { if ($lock) { $lock.Dispose() } }
    }
}
