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

function Get-EdtField {
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Invoke-EdtTool {
    param([string]$Name, [hashtable]$Arguments = @{}, [string]$Endpoint = $script:EdtMcpEndpoint)
    $request = @{ jsonrpc = '2.0'; id = [int](Get-Random -Minimum 1000 -Maximum 2147483000); method = 'tools/call'; params = @{ name = $Name; arguments = $Arguments } } | ConvertTo-Json -Depth 30
    $response = Invoke-RestMethod -Uri $Endpoint -Method Post -TimeoutSec 600 -Headers @{ Accept = 'application/json, text/event-stream'; 'Content-Type' = 'application/json' } -Body $request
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
            $current = Invoke-EdtTool -Name 'job' -Arguments @{ jobId = $jobId; action = 'wait'; waitSeconds = 120 }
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
    $result = Invoke-EdtTool -Name 'refresh_workspace' -Arguments @{ projectName = $ProjectName; build = $true }
    return (Invoke-EdtJobIfNeeded -Result $result)
}

function Get-EdtMarkerFingerprint {
    param([object[]]$Markers)
    $signatures = @(
        foreach ($marker in $Markers) {
            @(
                [string]$marker.checkId
                [string]$marker.message
                [string]$marker.severity
                [string]$marker.object
                [string]$marker.location
                [string]$marker.source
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
                scope = 'object'; projectName = $ProjectName; objectName = $objectInfo.Name; limit = 2000; waitSeconds = 120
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
                CheckId = [string]$marker.checkId; Message = [string]$marker.message; Severity = [string]$marker.severity
                Object = [string]$marker.object; Location = [string]$marker.location; Source = [string]$marker.source; ObjectName = [string]$objectInfo.Name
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
        if (-not $counts.ContainsKey($identity)) {
            $counts[$identity] = [PSCustomObject]@{
                RuleKey = [string]$rule.ruleKey; RuleName = [string]$rule.name; Severity = [string]$rule.severity
                Type = [string]$rule.type; ObjectName = [string]$marker.ObjectName; Object = [string]$marker.Object
                Location = [string]$marker.Location; Locations = [System.Collections.Generic.List[string]]::new()
                Message = [string]$marker.Message; Paths = @($marker.Paths); Count = 0
            }
        }
        if (-not $counts[$identity].Locations.Contains([string]$marker.Location)) {
            $counts[$identity].Locations.Add([string]$marker.Location)
        }
        $counts[$identity].Count++
    }
    return [PSCustomObject]@{ Counts = $counts; UnmappedCount = $unmapped }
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
    $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('show-ref', '--verify', '--quiet', 'refs/heads/axioma-dev')
    $remoteUrl = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('remote', 'get-url', 'axioma')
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
        throw "Remote 'axioma' must match the GitLab URL and project path configured in MR Guard."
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
    if (-not $ConfirmEdtReview -and (Read-Host "EDT will switch from '$branch' to axioma-dev, validate base/head for MR !$($MergeRequest.iid), then restore '$branch'. Confirm EDT is idle and type YES") -cne 'YES') {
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
        if ($branch -ne 'axioma-dev') {
            $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('switch', '--quiet', 'axioma-dev')
            $switched = $true
        }
        $env:GIT_CONFIG_COUNT = [string]($cfgCount + 1)
        [Environment]::SetEnvironmentVariable($cfgKey, 'http.extraHeader', 'Process')
        [Environment]::SetEnvironmentVariable($cfgValue, "PRIVATE-TOKEN: $GitLabToken", 'Process')
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('fetch', '--quiet', '--no-tags', 'axioma', "refs/heads/$($MergeRequest.target_branch)")
        $null = Invoke-AflGit -RepositoryRoot $repo -GitArguments @('fetch', '--quiet', '--no-tags', 'axioma', "refs/merge-requests/$($MergeRequest.iid)/head")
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
        foreach ($identity in $sourceCounts.Counts.Keys) {
            $previous = if ($baseCounts.Counts.ContainsKey($identity)) { [int]$baseCounts.Counts[$identity].Count } else { 0 }
            $delta = [int]$sourceCounts.Counts[$identity].Count - $previous
            if ($delta -gt 0) {
                $sourceFinding = $sourceCounts.Counts[$identity]
                $baseLocations = if ($baseCounts.Counts.ContainsKey($identity)) { @($baseCounts.Counts[$identity].Locations) } else { @() }
                $newLocations = @($sourceFinding.Locations | Where-Object { $baseLocations -notcontains $_ })
                $locationIsExact = $newLocations.Count -eq $delta
                $location = if ($locationIsExact) { $newLocations -join ', ' } else { "не удалось однозначно сопоставить $delta новое(ых) срабатывание(й)" }
                $findings.Add([PSCustomObject]@{
                    RuleKey = $sourceFinding.RuleKey; RuleName = $sourceFinding.RuleName; Severity = $sourceFinding.Severity
                    Type = $sourceFinding.Type; ObjectName = $sourceFinding.ObjectName; Object = $sourceFinding.Object
                    Location = $location; Locations = $newLocations; LocationIsExact = $locationIsExact
                    Message = $sourceFinding.Message; Paths = $sourceFinding.Paths; Count = $delta
                })
            }
        }
        $result = [PSCustomObject]@{
            status = 'completed'; profile = [string]$rulesData.profile; activeRuleCount = [int]$rulesData.ruleCount
            baselineSha = $baseSha; headSha = $sourceSha; objectsChecked = @($objects | ForEach-Object { $_.Name })
            findings = @($findings); sourceUnmappedMarkers = [int]$sourceCounts.UnmappedCount
            baselineUnmappedMarkers = [int]$baseCounts.UnmappedCount; sourceMarkerCount = $sourceMarkers.Count
            baselineMarkerCount = $baseMarkers.Count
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
                $null = Invoke-EdtJobIfNeeded -Result (Invoke-EdtTool -Name 'refresh_workspace' -Arguments @{ projectName = $script:EdtProjectName; build = $true })
            }
        }
        finally { if ($lock) { $lock.Dispose() } }
    }
}
