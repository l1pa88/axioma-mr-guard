<#
.SYNOPSIS
Review an Axioma GitLab merge request using read-only GitLab API requests.

.DESCRIPTION
Requires GITLAB_AXIOMA_API_TOKEN with read_api scope.

.EXAMPLE
.\review-mr-axioma.ps1 'https://gitlab.example.org/group/project/-/merge_requests/123' -SkipEdt
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$MergeRequestUrl,

    [string]$ProjectRoot = $env:AXIOMA_MR_PROJECT_ROOT,

    [string]$OutputRoot = $env:AXIOMA_MR_OUTPUT_ROOT,

    [switch]$SkipEdt,
    [switch]$ConfirmEdtReview,
    [string]$JavaPath = $env:AXIOMA_MR_JAVA_PATH,
    [string]$BslJarPath = $env:AXIOMA_MR_BSL_JAR,
    [string]$BslConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding
$script:reviewWorkspace = $null
$script:reviewOutputDir = $null
$script:reviewOutputRoot = $null
$script:reviewMrIid = ''

function Test-ReviewCancellationRequested {
    $cancelPath = [string]$env:AXIOMA_MR_CANCEL_FILE
    return -not [string]::IsNullOrWhiteSpace($cancelPath) -and (Test-Path -LiteralPath $cancelPath -PathType Leaf)
}

function Stop-ReviewIfCancelled {
    param([int]$ExitCode = 130)
    if (-not (Test-ReviewCancellationRequested)) { return }
    Write-Host 'Review cancellation requested; cleaning this run and restoring the original EDT branch...'
    $tempRootFull = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if ($script:reviewWorkspace) {
        $workspaceFull = [IO.Path]::GetFullPath($script:reviewWorkspace)
        if ($workspaceFull.StartsWith($tempRootFull, [StringComparison]::OrdinalIgnoreCase) -and
            (Split-Path -Leaf $workspaceFull).StartsWith('AFL-MR-Review-', [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $workspaceFull -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($script:reviewOutputDir -and $script:reviewOutputRoot -and $script:reviewMrIid) {
        $outputRootFull = [IO.Path]::GetFullPath($script:reviewOutputRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
        $outputFull = [IO.Path]::GetFullPath($script:reviewOutputDir)
        if ($outputFull.StartsWith($outputRootFull, [StringComparison]::OrdinalIgnoreCase) -and
            (Split-Path -Leaf $outputFull).StartsWith("MR-$($script:reviewMrIid)-", [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $outputFull -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    exit $ExitCode
}

function Invoke-CancellableProcess {
    param([string]$FilePath, [string[]]$Arguments, [string]$LogPath)
    Stop-ReviewIfCancelled
    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add([string]$argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) { throw "Could not start process: $FilePath" }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        while (-not $process.WaitForExit(250)) {
            if (Test-ReviewCancellationRequested) {
                try { $process.Kill() } catch [InvalidOperationException] { }
                $process.WaitForExit()
                $cancelOutput = [string]$stdoutTask.GetAwaiter().GetResult() + [string]$stderrTask.GetAwaiter().GetResult()
                Set-Content -LiteralPath $LogPath -Value $cancelOutput -Encoding UTF8
                Stop-ReviewIfCancelled
            }
        }
        $process.WaitForExit()
        $output = [string]$stdoutTask.GetAwaiter().GetResult() + [string]$stderrTask.GetAwaiter().GetResult()
        Set-Content -LiteralPath $LogPath -Value $output -Encoding UTF8
        Stop-ReviewIfCancelled
        return $process.ExitCode
    }
    finally { $process.Dispose() }
}

if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
    throw 'Set AXIOMA_MR_PROJECT_ROOT to the local Git checkout opened in EDT.'
}
$ProjectRoot = [IO.Path]::GetFullPath($ProjectRoot.Trim().Trim('"'))
# Accept both the checkout root and its internal .git directory. Git commands
# and EDT's project mapping require the working tree root.
if ([IO.Path]::GetFileName($ProjectRoot.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)) -ieq '.git') {
    $ProjectRoot = Split-Path -Parent $ProjectRoot
}
$gitRoot = & git -C $ProjectRoot rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace(($gitRoot | Out-String).Trim())) {
    throw "ProjectRoot is not a Git checkout: $ProjectRoot"
}
if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = Join-Path $env:USERPROFILE 'Documents\AFL-MR-Reviews'
}

$edtRunnerPath = Join-Path $PSScriptRoot 'AFL-EDT-Runner.ps1'
$edtRulesPath = Join-Path $PSScriptRoot 'AFL-EDT-rules.json'
if (-not $SkipEdt) {
    if (-not (Test-Path -LiteralPath $edtRunnerPath -PathType Leaf)) { throw "EDT runner not found: $edtRunnerPath" }
    if (-not (Test-Path -LiteralPath $edtRulesPath -PathType Leaf)) { throw "EDT rule snapshot not found: $edtRulesPath" }
    . $edtRunnerPath
}

$projectPath = ''
$projectId = [string]$env:AXIOMA_MR_AXIOMA_PROJECT_ID
if ([string]::IsNullOrWhiteSpace($projectId)) { throw 'Set AXIOMA_MR_AXIOMA_PROJECT_ID in the Windows user environment.' }
if ([string]::IsNullOrWhiteSpace($JavaPath)) {
    $javaCommand = Get-Command java -ErrorAction SilentlyContinue
    $javaPath = if ($javaCommand) { $javaCommand.Source } else { $null }
} else {
    $javaPath = $JavaPath
}
if ([string]::IsNullOrWhiteSpace($BslJarPath)) {
    $extensionRoot = Join-Path $env:APPDATA 'Code\User\globalStorage\1c-syntax.language-1c-bsl\bsl-language-server'
    $jar = if (Test-Path -LiteralPath $extensionRoot) {
        Get-ChildItem -LiteralPath $extensionRoot -Filter '*-exec.jar' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    } else { $null }
    $bslJarPath = if ($jar) { $jar.FullName } else { '' }
} else {
    $bslJarPath = $BslJarPath
}
$configPath = if ([string]::IsNullOrWhiteSpace($BslConfigPath)) {
    Join-Path $PSScriptRoot 'bsl-language-server.json'
} else {
    [IO.Path]::GetFullPath($BslConfigPath)
}
$sonarRulesPath = Join-Path $ProjectRoot '.codex-rules\sonar-profile-rules.md'

$aflRuleMetadata = @{}
if (Test-Path -LiteralPath $sonarRulesPath -PathType Leaf) {
    foreach ($ruleRow in Get-Content -LiteralPath $sonarRulesPath) {
        $ruleMatch = [regex]::Match($ruleRow, '^\|\s*`(?<key>[^`]+)`\s*\|\s*`(?<type>[^`]+)`\s*\|\s*`(?<severity>[^`]+)`\s*\|')
        if ($ruleMatch.Success) {
            $aflRuleMetadata[$ruleMatch.Groups['key'].Value] = [PSCustomObject]@{
                Type = $ruleMatch.Groups['type'].Value
                Severity = $ruleMatch.Groups['severity'].Value
            }
        }
    }
}

function Get-UserGitLabToken {
    $tokenValue = $env:GITLAB_AXIOMA_API_TOKEN
    if ([string]::IsNullOrWhiteSpace($tokenValue)) {
        $tokenValue = [Environment]::GetEnvironmentVariable('GITLAB_AXIOMA_API_TOKEN', 'User')
    }
    if ([string]::IsNullOrWhiteSpace($tokenValue)) {
        throw 'GITLAB_AXIOMA_API_TOKEN is not available. Set it in the user environment before running the review.'
    }
    return $tokenValue
}

function Invoke-GitLabGet {
    param([Parameter(Mandatory = $true)][string]$Uri)

    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        Stop-ReviewIfCancelled
        try {
            $response = Invoke-RestMethod -Uri $Uri -Headers $script:gitLabHeaders -Method Get -TimeoutSec 20 -SkipCertificateCheck
            Stop-ReviewIfCancelled
            return $response
        }
        catch {
            $requestError = $_
            $statusCode = $null
            $responseProperty = $requestError.Exception.PSObject.Properties['Response']
            if ($responseProperty -and $responseProperty.Value -and $responseProperty.Value.StatusCode) {
                $statusCode = [int]$responseProperty.Value.StatusCode
            }

            # Retry only temporary server/rate-limit responses and transport failures.
            $transientHttpStatus = $statusCode -in @(408, 429, 500, 502, 503, 504)
            $transportFailure = $requestError.Exception.ToString() -match '(?i)timed out|timeout|connection attempt failed|connected host has failed to respond|connection reset|actively refused|name resolution|no such host'
            $isTransient = $transientHttpStatus -or (-not $statusCode -and $transportFailure)
            if (-not $isTransient -or $attempt -eq $maxAttempts) {
                if ($statusCode) {
                    throw "GitLab GET failed with HTTP $statusCode for $Uri"
                }
                throw "GitLab GET failed for $Uri after $attempt attempt(s): $($requestError.Exception.Message)"
            }

            $delaySeconds = 2 * $attempt
            Write-Host "GitLab temporarily unavailable (attempt $attempt/$maxAttempts); retrying in $delaySeconds sec."
            Start-Sleep -Seconds $delaySeconds
        }
    }
}

function Save-GitLabRepositoryBlob {
    param(
        [Parameter(Mandatory = $true)][string]$RepositoryPath,
        [Parameter(Mandatory = $true)][string]$Ref,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    $parentPath = (Split-Path -Parent $RepositoryPath).Replace('\', '/')
    $encodedParentPath = [Uri]::EscapeDataString($parentPath)
    $encodedRef = [Uri]::EscapeDataString($Ref)
    $treeUri = "$script:apiRoot/projects/$script:projectId/repository/tree?path=$encodedParentPath&ref=$encodedRef&per_page=100"
    $treeEntries = Invoke-GitLabGet -Uri $treeUri
    $fileName = Split-Path -Leaf $RepositoryPath
    $blobEntry = $treeEntries | Where-Object { $_.name -eq $fileName -and $_.type -eq 'blob' } | Select-Object -First 1
    if (-not $blobEntry) { throw "Could not find repository file $RepositoryPath at $Ref." }

    $destinationDirectory = Split-Path -Parent $DestinationPath
    New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
    $blobUri = "$script:apiRoot/projects/$script:projectId/repository/blobs/$($blobEntry.id)/raw"
    Stop-ReviewIfCancelled
    Invoke-WebRequest -Uri $blobUri -Headers $script:gitLabHeaders -Method Get `
        -TimeoutSec 20 -OutFile $DestinationPath -SkipCertificateCheck
    Stop-ReviewIfCancelled
    return [IO.Path]::GetFullPath($DestinationPath)
}

function Get-FormHandlerBindings {
    param([Parameter(Mandatory = $true)][string]$FormPath)

    $bindings = [System.Collections.Generic.List[object]]::new()
    $reader = [System.Xml.XmlReader]::Create($FormPath)
    $handlersDepth = -1
    $eventName = $null
    try {
        while ($reader.Read()) {
            if ($reader.NodeType -eq [System.Xml.XmlNodeType]::Element -and $reader.LocalName -eq 'handlers') {
                $handlersDepth = $reader.Depth
                $eventName = $null
                continue
            }
            if ($handlersDepth -lt 0) { continue }
            if ($reader.NodeType -eq [System.Xml.XmlNodeType]::EndElement -and
                $reader.LocalName -eq 'handlers' -and $reader.Depth -eq $handlersDepth) {
                $handlersDepth = -1
                $eventName = $null
                continue
            }
            if ($reader.NodeType -ne [System.Xml.XmlNodeType]::Element -or $reader.Depth -ne ($handlersDepth + 1)) { continue }
            if ($reader.LocalName -eq 'event') {
                $eventName = $reader.ReadElementContentAsString().Trim()
                continue
            }
            if ($reader.LocalName -eq 'name') {
                $lineInfo = [System.Xml.IXmlLineInfo]$reader
                $lineNumber = [int]$lineInfo.LineNumber
                $handlerName = $reader.ReadElementContentAsString().Trim()
                if (-not [string]::IsNullOrWhiteSpace($eventName) -and -not [string]::IsNullOrWhiteSpace($handlerName)) {
                    $bindings.Add([PSCustomObject]@{ Event = $eventName; Name = $handlerName; Line = $lineNumber })
                }
            }
        }
    }
    finally {
        $reader.Dispose()
    }
    return @($bindings)
}

function Get-DiffLineSets {
    param([string]$DiffText)

    $addedLines = New-Object 'System.Collections.Generic.HashSet[int]'
    $addedTextByNew = @{}
    $hunkLines = New-Object 'System.Collections.Generic.HashSet[int]'
    $contextOldByNew = @{}
    $newLineNumber = 0
    $oldLineNumber = 0
    $insideHunk = $false

    foreach ($diffLine in [regex]::Split($DiffText, '\r?\n')) {
        if ($diffLine -match '^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@') {
            $oldLineNumber = [int]$Matches[1]
            $newLineNumber = [int]$Matches[2]
            $insideHunk = $true
            continue
        }
        if (-not $insideHunk -or $diffLine.StartsWith('\')) { continue }
        if ($diffLine.StartsWith('+')) {
            [void]$addedLines.Add($newLineNumber)
            $addedTextByNew[$newLineNumber] = $diffLine.Substring(1)
            [void]$hunkLines.Add($newLineNumber)
            $newLineNumber++
            continue
        }
        if ($diffLine.StartsWith('-')) {
            $oldLineNumber++
            continue
        }
        if ($diffLine.StartsWith(' ')) {
            [void]$hunkLines.Add($newLineNumber)
            $contextOldByNew[$newLineNumber] = $oldLineNumber
            $newLineNumber++
            $oldLineNumber++
        }
    }

    return [PSCustomObject]@{
        Added = $addedLines
        AddedTextByNew = $addedTextByNew
        Hunk = $hunkLines
        ContextOldByNew = $contextOldByNew
    }
}

function Get-DiffExcerpt {
    param(
        [Parameter(Mandatory = $true)][string]$DiffText,
        [Parameter(Mandatory = $true)][int]$TargetLine,
        [int]$Context = 3
    )

    $lines = [regex]::Split($DiffText, '\r?\n')
    for ($index = 0; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -notmatch '^@@ -(?<oldStart>\d+)(?:,\d+)? \+(?<newStart>\d+)(?:,\d+)? @@') { continue }
        $header = $lines[$index]
        $oldStart = [int]$Matches.oldStart
        $hunkNewStart = [int]$Matches.newStart
        $newLine = $hunkNewStart
        $oldLine = $oldStart
        $records = [System.Collections.Generic.List[object]]::new()
        $targetIndex = -1
        for ($cursor = $index + 1; $cursor -lt $lines.Count; $cursor++) {
            $line = $lines[$cursor]
            if ($line -match '^@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@') { break }
            if ($line.StartsWith('+')) {
                $records.Add([PSCustomObject]@{ Text = $line; OldLine = $null; NewLine = $newLine })
                if ($newLine -eq $TargetLine) { $targetIndex = $records.Count - 1 }
                $newLine++
            }
            elseif ($line.StartsWith('-')) {
                $records.Add([PSCustomObject]@{ Text = $line; OldLine = $oldLine; NewLine = $null })
                $oldLine++
            }
            elseif ($line.StartsWith(' ')) {
                $records.Add([PSCustomObject]@{ Text = $line; OldLine = $oldLine; NewLine = $newLine })
                if ($newLine -eq $TargetLine -and $targetIndex -lt 0) { $targetIndex = $records.Count - 1 }
                $oldLine++
                $newLine++
            }
        }
        if ($targetIndex -lt 0) { continue }
        $from = [Math]::Max(0, $targetIndex - $Context)
        $to = [Math]::Min($records.Count - 1, $targetIndex + $Context)
        $selectedRecords = @($records.GetRange($from, $to - $from + 1))
        $oldCount = @($selectedRecords | Where-Object { $null -ne $_.OldLine }).Count
        $newCount = @($selectedRecords | Where-Object { $null -ne $_.NewLine }).Count
        $precedingRecords = if ($from -gt 0) { @($records.GetRange(0, $from)) } else { @() }
        $oldBefore = @($precedingRecords | Where-Object { $null -ne $_.OldLine }).Count
        $newBefore = @($precedingRecords | Where-Object { $null -ne $_.NewLine }).Count
        $excerptOldStart = if ($oldCount -gt 0) { [int]($selectedRecords | Where-Object { $null -ne $_.OldLine } | Select-Object -First 1).OldLine } else { $oldStart + $oldBefore }
        $excerptNewStart = if ($newCount -gt 0) { [int]($selectedRecords | Where-Object { $null -ne $_.NewLine } | Select-Object -First 1).NewLine } else { $hunkNewStart + $newBefore }
        $sectionText = if ($header -match '^@@.*?@@(?<section>.*)$') { [string]$Matches.section } else { '' }
        $excerptHeader = "@@ -$excerptOldStart,$oldCount +$excerptNewStart,$newCount @@$sectionText"
        $excerpt = [System.Collections.Generic.List[string]]::new()
        $excerpt.Add($excerptHeader)
        for ($recordIndex = $from; $recordIndex -le $to; $recordIndex++) {
            $excerpt.Add([string]$records[$recordIndex].Text)
        }
        if ($from -gt 0) { $excerpt.Insert(1, '…') }
        if ($to -lt $records.Count - 1) { $excerpt.Add('…') }
        return ($excerpt -join "`n")
    }
    return ''
}

function Find-AddedDuplicateLiteralLine {
    param(
        [Parameter(Mandatory = $true)][int]$DiagnosticLine,
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $true)]$LineSets,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SourceLines
    )

    if ($SourceLines.Count -eq 0 -or ($SourceLines.Count -eq 1 -and [string]::IsNullOrEmpty($SourceLines[0]))) { return $null }
    $literalMatch = [regex]::Match($Message, '"(?<literal>.*)"$')
    if (-not $literalMatch.Success -or $DiagnosticLine -lt 1 -or $DiagnosticLine -gt $SourceLines.Count) {
        return $null
    }

    $methodStart = $null
    for ($index = $DiagnosticLine - 1; $index -ge 0; $index--) {
        if ($SourceLines[$index] -match '^\s*(Процедура|Функция)\s+') {
            $methodStart = $index + 1
            break
        }
    }
    if ($null -eq $methodStart) { return $null }

    $methodEnd = $null
    for ($index = $DiagnosticLine - 1; $index -lt $SourceLines.Count; $index++) {
        if ($SourceLines[$index] -match '^\s*Конец(Процедуры|Функции)\b') {
            $methodEnd = $index + 1
            break
        }
    }
    if ($null -eq $methodEnd) { return $null }

    $quotedLiteral = '"' + $literalMatch.Groups['literal'].Value + '"'
    $nearestLine = $null
    $nearestDistance = [int]::MaxValue
    foreach ($lineNumber in $LineSets.AddedTextByNew.Keys) {
        $line = [int]$lineNumber
        if ($line -lt $methodStart -or $line -gt $methodEnd) { continue }
        $addedText = [string]$LineSets.AddedTextByNew[$lineNumber]
        if ($addedText.IndexOf($quotedLiteral, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $distance = [Math]::Abs($line - $DiagnosticLine)
        if ($distance -lt $nearestDistance) {
            $nearestLine = $line
            $nearestDistance = $distance
        }
    }
    return $nearestLine
}

function Get-MethodIdentity {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SourceLines,
          [Parameter(Mandatory = $true)][int]$Line)

    if ($SourceLines.Count -eq 0 -or ($SourceLines.Count -eq 1 -and [string]::IsNullOrEmpty($SourceLines[0]))) { return '<module>' }

    if ($Line -lt 1 -or $Line -gt $SourceLines.Count) { return '<module>' }
    for ($index = $Line - 1; $index -ge 0; $index--) {
        $methodMatch = [regex]::Match($SourceLines[$index],
            '^\s*(?<kind>Процедура|Функция)\s+(?<name>[А-Яа-яA-Za-z0-9_]+)')
        if (-not $methodMatch.Success) { continue }
        for ($endIndex = $index; $endIndex -lt $SourceLines.Count; $endIndex++) {
            if ($SourceLines[$endIndex] -match '^\s*Конец(Процедуры|Функции)\b') {
                if ($Line -le $endIndex + 1) {
                    return "$($methodMatch.Groups['kind'].Value):$($methodMatch.Groups['name'].Value)"
                }
                return '<module>'
            }
        }
        return '<module>'
    }
    return '<module>'
}

function Get-MethodBounds {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SourceLines,
          [Parameter(Mandatory = $true)][int]$Line)

    if ($SourceLines.Count -eq 0 -or $Line -lt 1 -or $Line -gt $SourceLines.Count) { return $null }
    for ($index = $Line - 1; $index -ge 0; $index--) {
        $methodMatch = [regex]::Match($SourceLines[$index],
            '^\s*(?<kind>Процедура|Функция)\s+(?<name>[А-Яа-яA-Za-z0-9_]+)')
        if (-not $methodMatch.Success) { continue }
        for ($endIndex = $index; $endIndex -lt $SourceLines.Count; $endIndex++) {
            if ($SourceLines[$endIndex] -match '^\s*Конец(Процедуры|Функции)\b') {
                if ($Line -le $endIndex + 1) {
                    return [PSCustomObject]@{
                        Kind = $methodMatch.Groups['kind'].Value
                        Name = $methodMatch.Groups['name'].Value
                        StartIndex = $index
                        EndIndex = $endIndex
                        IsExported = $SourceLines[$index] -match '\bЭкспорт\b'
                    }
                }
                return $null
            }
        }
        return $null
    }
    return $null
}

function Get-ReviewSuppressionReason {
    param([Parameter(Mandatory = $true)][string]$Code,
          [Parameter(Mandatory = $true)][string]$RepositoryPath,
          [Parameter(Mandatory = $true)][int]$Line,
          [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message,
          [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SourceLines)

    $normalizedPath = $RepositoryPath.Replace('\', '/')
    if ($Code -eq 'RedundantAccessToObject' -and
        $normalizedPath -match '(?i)(?:^|/)Forms/[^/]+/Module\.bsl$' -and
        $Line -ge 1 -and $Line -le $SourceLines.Count) {
        $sourceLine = [string]$SourceLines[$Line - 1]
        $accessMatch = [regex]::Match($sourceLine, 'ЭтотОбъект\s*\.\s*(?<name>[А-Яа-яЁёA-Za-z_][А-Яа-яЁёA-Za-z0-9_]*)')
        if ($accessMatch.Success) {
            $requisiteName = [regex]::Escape($accessMatch.Groups['name'].Value)
            $sourceText = [string]::Join("`n", [string[]]$SourceLines)
            $declaresProgrammaticRequisite = [regex]::IsMatch($sourceText,
                '(?is)Новый\s+РеквизитФормы\s*\(\s*"' + $requisiteName + '"\s*[,)]')
            $appliesProgrammaticRequisites = [regex]::IsMatch($sourceText, '(?i)\bИзменитьРеквизиты\s*\(')
            if ($declaresProgrammaticRequisite -and $appliesProgrammaticRequisites) {
                return "ЭтотОбъект.$($accessMatch.Groups['name'].Value) обращается к реквизиту, который создаётся через Новый РеквизитФормы и применяется вызовом ИзменитьРеквизиты; RedundantAccessToObject для такого реквизита не публикуется."
            }
        }
    }

    if ($Code -eq 'CompilationDirectiveNeedLess' -and
        $normalizedPath -match '(?i)(?:^|/)Forms/[^/]+/Module\.bsl$|(?:^|/)(?:CommonCommands|Commands)/[^/]+/CommandModule\.bsl$') {
        return 'Директивы компиляции допустимы в модулях управляемых форм и команд; BSL LS анализирует отдельный BSL-файл без XML-метаданных объекта.'
    }

    if ($Code -eq 'CompilationDirectiveLost' -and $normalizedPath -match '(?i)(?:^|/)ObjectModule\.bsl$') {
        return 'CompilationDirectiveLost относится к методам управляемых форм и команд; для модуля объекта директива компиляции не требуется. BSL LS анализирует отдельный BSL-файл без XML-метаданных объекта.'
    }

    if ($Code -eq 'CompilationDirectiveLost' -and $normalizedPath -match '(?i)(?:^|/)CommonModules/[^/]+/Module\.bsl$') {
        return 'CompilationDirectiveLost относится к методам управляемых форм и команд; общий модуль не требует директивы компиляции.'
    }

    if ($Code -eq 'CompilationDirectiveLost' -and $normalizedPath -match '(?i)(?:^|/)ManagerModule\.bsl$') {
        return 'Модуль менеджера выполняется на сервере и не использует директивы компиляции методов формы; BSL LS анализирует отдельный BSL-файл без типа модуля из метаданных.'
    }

    if ($Code -eq 'CommandModuleExportMethods' -and
        $normalizedPath -notmatch '(?i)(?:^|/)(?:CommonCommands|Commands)/[^/]+/CommandModule\.bsl$') {
        return 'CommandModuleExportMethods применимо только к модулям команд и общих команд; данный тип модуля определяется по метаданным и не является командным модулем.'
    }

    if ($Code -eq 'CommonModuleMissingAPI' -and
        $normalizedPath -notmatch '(?i)(?:^|/)CommonModules/[^/]+/Module\.bsl$') {
        return 'CommonModuleMissingAPI проверяет структуру общего модуля; тип текущего BSL-модуля определяется метаданными, и это не общий модуль.'
    }

    if ($Code -eq 'DataExchangeLoading' -and $normalizedPath -match '(?i)(?:^|/)Forms/[^/]+/Module\.bsl$') {
        $method = Get-MethodBounds -SourceLines $SourceLines -Line $Line
        if ($method -and $method.Name -eq 'ПередЗаписью') {
            return 'ПередЗаписью в модуле управляемой формы — клиентское событие формы с параметрами Отказ и ПараметрыЗаписи; проверка ОбменДанными.Загрузка относится к объектному обработчику записи, которого здесь нет.'
        }
    }

    if ($Code -eq 'UnusedParameters') {
        $method = Get-MethodBounds -SourceLines $SourceLines -Line $Line
        $parameterMatch = [regex]::Match($Message, '(?i)параметр\s+["''](?<name>[^"'']+)["'']')
        if ($method -and $parameterMatch.Success) {
            $parameterName = $parameterMatch.Groups['name'].Value
            if ($method.Name -eq 'Подключаемый_ПродолжитьВыполнениеКомандыНаСервере' -and
                $parameterName -eq 'ДополнительныеПараметры' -and
                $normalizedPath -match '(?i)(?:^|/)Forms/[^/]+/Module\.bsl$') {
                return 'ДополнительныеПараметры — часть стандартной сигнатуры подключаемого обработчика команды расширения; параметр должен оставаться в сигнатуре, хотя этот обработчик его не использует.'
            }
            if ($method.Name -eq 'Печать' -and $parameterName -eq 'ПараметрыВывода' -and
                $normalizedPath -match '(?i)(?:^|/)ManagerModule\.bsl$') {
                return 'ПараметрыВывода — обязательный параметр стандартного интерфейса печати БСП; его нельзя удалять из сигнатуры переопределяемого метода.'
            }
        }
    }

    if ($Code -eq 'OrdinaryAppSupport') {
        return 'OrdinaryAppSupport проверяет свойство конфигурации целиком, а не изменённый BSL-модуль. BSL LS запускается на отдельных исходниках без конфигурационных метаданных; проверьте это свойство через EDT.'
    }

    if ($Code -eq 'MethodSize') {
        $method = Get-MethodBounds -SourceLines $SourceLines -Line $Line
        if ($method) {
            $bodyLines = @()
            for ($index = $method.StartIndex + 1; $index -lt $method.EndIndex; $index++) {
                $bodyLine = ([string]$SourceLines[$index]).Trim()
                if (-not [string]::IsNullOrWhiteSpace($bodyLine)) { $bodyLines += $bodyLine }
            }
            $singleQueryReturn = $bodyLines.Count -ge 2 -and
                $bodyLines[0] -match '^Возврат\s+"(?:ВЫБРАТЬ|SELECT)\b' -and
                $bodyLines[-1] -match '^\|.*";\s*(?://.*)?$'
            if ($singleQueryReturn) {
                for ($index = 1; $index -lt $bodyLines.Count - 1; $index++) {
                    if ($bodyLines[$index] -notmatch '^\|') { $singleQueryReturn = $false; break }
                }
            }
            if ($singleQueryReturn) {
                return 'Метод состоит только из возврата многострочного текста запроса; правило MethodSize считает строки литерала запроса как размер исполняемой логики.'
            }
        }
    }

    if ($Code -ne 'MissingParameterDescription') { return $null }
    $method = Get-MethodBounds -SourceLines $SourceLines -Line $Line
    if (-not $method -or $method.IsExported) { return $null }

    $openingMarkerFound = $false
    for ($index = $method.StartIndex - 1; $index -ge [Math]::Max(0, $method.StartIndex - 4); $index--) {
        $prefixLine = ([string]$SourceLines[$index]).Trim()
        if ([string]::IsNullOrWhiteSpace($prefixLine) -or $prefixLine -match '^&На(Клиенте|Сервере|СервереБезКонтекста)\b') { continue }
        if ($prefixLine -match '^//\s*АФЛ\.КАЗ\s*$') { $openingMarkerFound = $true }
        break
    }
    if (-not $openingMarkerFound) { return $null }

    $closingLine = [string]$SourceLines[$method.EndIndex]
    if ($closingLine -match '^\s*Конец(Процедуры|Функции)\b.*//\s*АФЛ\.КАЗ\s*$') { return 'BSLdoc не требуется для неэкспортного метода; метод полностью обрамлён маркерами нетипового кода // АФЛ.КАЗ.' }
    for ($index = $method.EndIndex + 1; $index -lt [Math]::Min($SourceLines.Count, $method.EndIndex + 3); $index++) {
        $suffixLine = ([string]$SourceLines[$index]).Trim()
        if ([string]::IsNullOrWhiteSpace($suffixLine)) { continue }
        if ($suffixLine -match '^//\s*АФЛ\.КАЗ\s*$') {
            return 'BSLdoc не требуется для неэкспортного метода; метод полностью обрамлён маркерами нетипового кода // АФЛ.КАЗ.'
        }
        break
    }
    return $null
}

function Get-DiagnosticIdentity {
    param([string]$RepositoryPath, [string]$Code, [string]$MethodIdentity, [string]$Message)

    $aggregateRules = @('CognitiveComplexity', 'CyclomaticComplexity', 'MethodSize')
    $messagePart = if ($Code -in $aggregateRules) { '' } else { $Message.Trim() }
    return [string]::Join([string][char]31, [string[]]@($RepositoryPath.Replace('\', '/'),
        $Code, $MethodIdentity, $messagePart))
}

function Get-AflRuleMetadata {
    param([Parameter(Mandatory = $true)][string]$RuleKey, [hashtable]$RuleMetadata)

    if ($RuleMetadata.ContainsKey($RuleKey)) { return $RuleMetadata[$RuleKey] }
    return $null
}

function Get-CommentTitle {
    param([string]$RuleKey, [string]$RuleName, [string]$Message)

    if (-not [string]::IsNullOrWhiteSpace($RuleName)) { return $RuleName.Trim() }
    $titles = @{
        'bsl-language-server:CompilationDirectiveLost' = 'Не указана директива компиляции'
        'bsl-language-server:IfElseIfEndsWithElse' = 'В цепочке «Если / ИначеЕсли» отсутствует ветвь «Иначе»'
        'bsl-language-server:LogicalOrInTheWhereSectionOfQuery' = 'Логическое «ИЛИ» в секции «ГДЕ» запроса'
    }
    if ($titles.ContainsKey($RuleKey)) { return $titles[$RuleKey] }
    if (-not [string]::IsNullOrWhiteSpace($Message)) { return ($Message.Trim() -replace '[.!?]+$', '') }
    return 'Замечание статического анализа'
}

function Format-ReviewComment {
    param(
        [Parameter(Mandatory = $true)][string]$Severity,
        [Parameter(Mandatory = $true)][string]$RuleKey,
        [Parameter(Mandatory = $true)][string]$Title,
        [string]$Message
    )

    $body = "**[$Severity] $Title**"
    if (-not [string]::IsNullOrWhiteSpace($Message) -and $Message.Trim() -ne $Title.Trim()) {
        $body += "`n`n$($Message.Trim())"
    }
    $body += "`n`nПравило AFL: ``$RuleKey``"
    return $body
}

function ConvertTo-ProjectRelativePath {
    param([Parameter(Mandatory = $true)][string]$RepositoryPath)

    $normalized = $RepositoryPath.Replace('\', '/')
    $knownPrefix = 'src/afl_uh_conf/'
    if ($normalized.StartsWith($knownPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        $relative = $normalized.Substring($knownPrefix.Length)
    }
    elseif ($normalized.StartsWith('src/', [StringComparison]::OrdinalIgnoreCase)) {
        $relative = $normalized
    }
    else {
        return $null
    }

    $segments = $relative.Split('/')
    if ($segments -contains '..' -or [IO.Path]::IsPathRooted($relative)) {
        throw "Unsafe repository path in GitLab response: $RepositoryPath"
    }
    if (-not $relative.StartsWith('src/', [StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    return $relative.Replace('/', [IO.Path]::DirectorySeparatorChar)
}

function Get-FileUriPath {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }
    try {
        $uriValue = [Uri]$Value
        if ($uriValue.IsFile) {
            return [IO.Path]::GetFullPath($uriValue.LocalPath)
        }
    }
    catch {
    }
    if ([IO.Path]::IsPathRooted($Value)) {
        return [IO.Path]::GetFullPath($Value)
    }
    return $null
}

function Escape-MarkdownCell {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) {
        return ''
    }
    return (($Value -replace '[\r\n]+', ' ') -replace '\|', '\|')
}

$mrUri = $null
try {
    $mrUri = [Uri]$MergeRequestUrl
}
catch {
    throw 'Pass a complete GitLab merge request URL.'
}
$axiomaGitLabUrl = [string]$env:AXIOMA_MR_AXIOMA_GITLAB_URL
$axiomaGitLabUri = $null
if (-not [Uri]::TryCreate($axiomaGitLabUrl, [UriKind]::Absolute, [ref]$axiomaGitLabUri)) {
    throw 'Set AXIOMA_MR_AXIOMA_GITLAB_URL in the Windows user environment.'
}
if ($mrUri.Host -ne $axiomaGitLabUri.Host -or $mrUri.Port -ne $axiomaGitLabUri.Port) {
    throw 'The MR URL host does not match the configured Axioma GitLab URL.'
}
if ($mrUri.AbsolutePath -notmatch '^(?<project>/.+)/-/merge_requests/(?<iid>\d+)(?:/.*)?$') {
    throw 'The URL must point to a merge request in the configured GitLab project.'
}
$projectPath = $Matches.project.Trim('/')
$configuredProjectPath = ([string]$env:AXIOMA_MR_AXIOMA_PROJECT_PATH).Trim('/')
if ($configuredProjectPath -and $projectPath -ne $configuredProjectPath) {
    throw 'The MR URL project path does not match the project configured in MR Guard.'
}
if ($mrUri.Scheme -notin @('http', 'https')) {
    throw 'Only HTTP or HTTPS GitLab URLs are supported.'
}
$mrIid = [int]$Matches.iid
$script:reviewMrIid = [string]$mrIid

if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
    throw "Bundled BSL LS profile not found next to the review runner: $configPath"
}
if (-not $javaPath -or -not (Test-Path -LiteralPath $javaPath -PathType Leaf)) {
    throw 'Java runtime was not found; pass -JavaPath to a supported Java executable.'
}
$javaVersion = (& $javaPath -version 2>&1 | Out-String)
$versionMatch = [regex]::Match($javaVersion, 'version "(?<major>\d+)')
if (-not $versionMatch.Success -or [int]$versionMatch.Groups['major'].Value -lt 21) {
    throw 'BSL Language Server requires Java 21 or newer. Pass a compatible executable with -JavaPath.'
}
if (-not (Test-Path -LiteralPath $bslJarPath -PathType Leaf)) {
    throw "BSL Language Server jar not found: $bslJarPath"
}

$token = Get-UserGitLabToken
$script:gitLabHeaders = @{ 'PRIVATE-TOKEN' = $token }
$apiRoot = $mrUri.GetLeftPart([UriPartial]::Authority) + '/api/v4'
$mrApi = "$apiRoot/projects/$projectId/merge_requests/$mrIid"

Write-Host "Reading MR !$mrIid from GitLab (GET only)..."
$mr = Invoke-GitLabGet -Uri $mrApi
Stop-ReviewIfCancelled
$changesResponse = Invoke-GitLabGet -Uri "$mrApi/changes"
Stop-ReviewIfCancelled
if ($changesResponse.PSObject.Properties.Name -contains 'overflow' -and $changesResponse.overflow) {
    throw 'GitLab reports an overflowed diff. Review is stopped to avoid analyzing an incomplete change set.'
}

# Some GitLab versions return an empty `diff` from /changes while the dedicated
# /diffs endpoint still has the patch. Recover those patches before falling
# back to local blob comparison later in the review.
$emptyDiffChanges = @($changesResponse.changes | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.diff) })
if ($emptyDiffChanges.Count -gt 0) {
    try {
        $diffEntries = [System.Collections.Generic.List[object]]::new()
        $diffPage = 1
        do {
            $pageEntries = @(Invoke-GitLabGet -Uri "$mrApi/diffs?per_page=100&page=$diffPage")
            foreach ($entry in $pageEntries) { $diffEntries.Add($entry) }
            $diffPage++
        } while ($pageEntries.Count -eq 100)

        $diffByPath = @{}
        foreach ($entry in $diffEntries) {
            if (-not [string]::IsNullOrWhiteSpace([string]$entry.new_path)) {
                $diffByPath[[string]$entry.new_path] = $entry
            }
        }
        $recoveredDiffCount = 0
        foreach ($change in $emptyDiffChanges) {
            $path = [string]$change.new_path
            if ($diffByPath.ContainsKey($path) -and -not [string]::IsNullOrWhiteSpace([string]$diffByPath[$path].diff)) {
                $change.diff = [string]$diffByPath[$path].diff
                $recoveredDiffCount++
            }
        }
        if ($recoveredDiffCount -gt 0) {
            Write-Host "Recovered omitted diff for $recoveredDiffCount file(s) from GitLab /diffs API."
        }
    }
    catch {
        Write-Warning "GitLab /diffs API did not recover omitted patches; using safe local diff reconstruction where possible. $($_.Exception.Message)"
    }
}

$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$runSuffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$outputDir = Join-Path $OutputRoot ("MR-{0}-{1}-{2}" -f $mrIid, $timestamp, $runSuffix)
$script:reviewOutputRoot = $OutputRoot
$script:reviewOutputDir = $outputDir
$tempRoot = [IO.Path]::GetFullPath($env:TEMP)
$workspace = Join-Path $tempRoot ("AFL-MR-Review-{0}-{1}" -f $mrIid, $runSuffix)
$script:reviewWorkspace = $workspace
$sourceDir = Join-Path $workspace 'src'
$analysisOutputDir = Join-Path $workspace 'analysis'
New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
New-Item -ItemType Directory -Path $analysisOutputDir -Force | Out-Null
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
Copy-Item -LiteralPath $configPath -Destination (Join-Path $workspace '.bsl-language-server.json')

$lineMaps = @{}
$lineMapsByRepositoryPath = @{}
$fileRecords = [System.Collections.Generic.List[object]]::new()
$formMetadataRecords = [System.Collections.Generic.List[object]]::new()
$skippedFiles = [System.Collections.Generic.List[string]]::new()
$nonBslFiles = [System.Collections.Generic.List[string]]::new()
$effectiveDiffByRepositoryPath = @{}
$baselineBlobByRepositoryPath = @{}
$diffFallbackRecords = [System.Collections.Generic.List[object]]::new()
$downloadedCount = 0

foreach ($change in $changesResponse.changes) {
    Stop-ReviewIfCancelled
    $newPath = [string]$change.new_path
    $oldPath = [string]$change.old_path
    $isDeleted = [bool]$change.deleted_file
    $candidatePath = if ($isDeleted) { $oldPath } else { $newPath }

    if ($candidatePath -notmatch '\.bsl$') {
        $nonBslFiles.Add($candidatePath)
        if ($isDeleted -or $candidatePath -notmatch '(?i)(?:^|/)Forms/[^/]+/Form\.form$') { continue }

        $relativeFormPath = ConvertTo-ProjectRelativePath -RepositoryPath $candidatePath
        if (-not $relativeFormPath) {
            $skippedFiles.Add($candidatePath)
            continue
        }
        $formLocalPath = Join-Path (Join-Path $workspace 'form-metadata') $relativeFormPath
        $sourceRef = [string]$mr.diff_refs.head_sha
        if ([string]::IsNullOrWhiteSpace($sourceRef)) { $sourceRef = [string]$mr.source_branch }
        Save-GitLabRepositoryBlob -RepositoryPath $candidatePath -Ref $sourceRef -DestinationPath $formLocalPath | Out-Null
        $formLineSets = Get-DiffLineSets -DiffText ([string]$change.diff)
        $formMetadataRecords.Add([PSCustomObject]@{
            RepositoryPath = $candidatePath
            LocalPath = [IO.Path]::GetFullPath($formLocalPath)
            LineSets = $formLineSets
            Change = $change
        })
        $lineMapsByRepositoryPath[$candidatePath.Replace('\', '/')] = $formLineSets
        continue
    }
    if ($isDeleted) {
        $fileRecords.Add([PSCustomObject]@{
            RepositoryPath = $candidatePath
            LocalPath = $null
            Status = 'deleted; not analyzed'
            AddedLineCount = 0
            HunkLineCount = 0
        })
        continue
    }

    $relativePath = ConvertTo-ProjectRelativePath -RepositoryPath $candidatePath
    if (-not $relativePath) {
        $skippedFiles.Add($candidatePath)
        continue
    }

    $localPath = Join-Path $sourceDir $relativePath
    $localDirectory = Split-Path -Parent $localPath
    New-Item -ItemType Directory -Path $localDirectory -Force | Out-Null
    $sourceRef = [string]$mr.diff_refs.head_sha
    if ([string]::IsNullOrWhiteSpace($sourceRef)) { $sourceRef = [string]$mr.source_branch }
    $parentPath = (Split-Path -Parent $candidatePath).Replace('\', '/')
    $encodedParentPath = [Uri]::EscapeDataString($parentPath)
    $encodedRef = [Uri]::EscapeDataString($sourceRef)
    $treeUri = "$apiRoot/projects/$projectId/repository/tree?path=$encodedParentPath&ref=$encodedRef&per_page=100"
    $treeEntries = Invoke-GitLabGet -Uri $treeUri
    $fileName = Split-Path -Leaf $candidatePath
    $blobEntry = $treeEntries | Where-Object { $_.name -eq $fileName -and $_.type -eq 'blob' } | Select-Object -First 1
    if (-not $blobEntry) { throw "Could not find changed file $candidatePath in repository tree at $sourceRef." }
    $blobUri = "$apiRoot/projects/$projectId/repository/blobs/$($blobEntry.id)/raw"

    try {
        Invoke-WebRequest -Uri $blobUri -Headers $script:gitLabHeaders -Method Get -TimeoutSec 60 -OutFile $localPath -SkipCertificateCheck
    }
    catch {
        throw "Could not download changed file $candidatePath from source ref $sourceRef."
    }
    $lineSets = Get-DiffLineSets -DiffText ([string]$change.diff)
    $effectiveDiffByRepositoryPath[$candidatePath.Replace('\', '/')] = [string]$change.diff
    $lineMaps[[IO.Path]::GetFullPath($localPath)] = $lineSets
    $lineMapsByRepositoryPath[$candidatePath.Replace('\', '/')] = $lineSets
    $fileRecords.Add([PSCustomObject]@{
        RepositoryPath = $candidatePath
        LocalPath = [IO.Path]::GetFullPath($localPath)
        Status = if ($change.new_file) { 'added' } elseif ($change.renamed_file) { "renamed from $oldPath" } else { 'modified' }
        AddedLineCount = $lineSets.Added.Count
        HunkLineCount = $lineSets.Hunk.Count
    })
    $downloadedCount++
}

# GitLab can return an empty diff for a changed large file. Verify the blob at
# base_sha before treating that as an unchanged file, then reconstruct a unified
# diff locally so diagnostics can still be attributed to the actual changed lines.
$baselineRefForDiff = [string]$mr.diff_refs.base_sha
foreach ($change in $changesResponse.changes) {
    $repositoryPath = [string]$change.new_path
    $normalizedRepositoryPath = $repositoryPath.Replace('\', '/')
    $sourceRecord = $fileRecords | Where-Object { $_.RepositoryPath -eq $repositoryPath } | Select-Object -First 1
    if (-not $sourceRecord) {
        $sourceRecord = $formMetadataRecords | Where-Object { $_.RepositoryPath -eq $repositoryPath } | Select-Object -First 1
    }
    if (-not $sourceRecord -or -not [string]::IsNullOrWhiteSpace([string]$change.diff)) {
        if ($sourceRecord) { $effectiveDiffByRepositoryPath[$normalizedRepositoryPath] = [string]$change.diff }
        continue
    }
    if ([string]::IsNullOrWhiteSpace($baselineRefForDiff)) {
        throw "GitLab returned an empty diff for $repositoryPath and the MR has no base revision. Review is stopped instead of treating it as unchanged."
    }

    $baselineCheckPath = Join-Path (Join-Path $workspace 'baseline-diff') (ConvertTo-ProjectRelativePath -RepositoryPath ([string]$change.old_path))
    if ([bool]$change.new_file) {
        # GitLab explicitly says the path does not exist at the MR base. An
        # empty file is therefore the safe baseline for reconstructing a new
        # file when GitLab omits its diff (as it does for large Form.form files).
        $baselineDirectory = Split-Path -Parent $baselineCheckPath
        New-Item -ItemType Directory -Path $baselineDirectory -Force | Out-Null
        [IO.File]::WriteAllText($baselineCheckPath, '')
        $baselinePath = [IO.Path]::GetFullPath($baselineCheckPath)
    } else {
        $baselinePath = Save-GitLabRepositoryBlob -RepositoryPath ([string]$change.old_path) `
            -Ref $baselineRefForDiff -DestinationPath $baselineCheckPath
    }
    $baselineBlobByRepositoryPath[$normalizedRepositoryPath] = $baselinePath
    $sourceText = [IO.File]::ReadAllText([string]$sourceRecord.LocalPath)
    $baselineText = [IO.File]::ReadAllText($baselinePath)
    $normalizedSourceText = $sourceText -replace "`r`n?", "`n"
    $normalizedBaselineText = $baselineText -replace "`r`n?", "`n"
    if ([string]::Equals($normalizedSourceText, $normalizedBaselineText, [StringComparison]::Ordinal)) {
        $effectiveDiffByRepositoryPath[$normalizedRepositoryPath] = ''
        continue
    }

    $gitCommand = Get-Command git -ErrorAction SilentlyContinue
    if (-not $gitCommand) { throw "Git is required to reconstruct the omitted diff for $repositoryPath." }
    $reconstructedDiff = @(& $gitCommand.Source -C $ProjectRoot diff --no-index --no-ext-diff --unified=3 -- $baselinePath ([string]$sourceRecord.LocalPath) 2>$null)
    $gitDiffExitCode = $LASTEXITCODE
    if ($gitDiffExitCode -notin @(0, 1) -or $reconstructedDiff.Count -eq 0) {
        throw "Could not reconstruct the omitted GitLab diff for $repositoryPath (git exit code $gitDiffExitCode)."
    }
    $effectiveDiffText = [string]::Join("`n", [string[]]$reconstructedDiff)
    $effectiveDiffByRepositoryPath[$normalizedRepositoryPath] = $effectiveDiffText
    $lineSets = Get-DiffLineSets -DiffText $effectiveDiffText
    $lineMapsByRepositoryPath[$normalizedRepositoryPath] = $lineSets
    if ($sourceRecord.PSObject.Properties.Name -contains 'LineSets') {
        $sourceRecord.LineSets = $lineSets
    }
    if ($sourceRecord.PSObject.Properties.Name -contains 'AddedLineCount' -and $sourceRecord.LocalPath) {
        $lineMaps[[IO.Path]::GetFullPath([string]$sourceRecord.LocalPath)] = $lineSets
        $sourceRecord.AddedLineCount = $lineSets.Added.Count
        $sourceRecord.HunkLineCount = $lineSets.Hunk.Count
        $sourceRecord.Status = if ([bool]$change.new_file) {
            'added; GitLab diff omitted, reconstructed from empty baseline'
        } else {
            'modified; GitLab diff omitted, reconstructed from base/head blobs'
        }
    }
    $diffFallbackRecords.Add([PSCustomObject]@{ File = $repositoryPath; AddedLineCount = $lineSets.Added.Count; HunkLineCount = $lineSets.Hunk.Count })
}

$analyzerJsonPath = $null
$diagnostics = @()
$sourceLinesByFile = @{}
$analysisLogPath = Join-Path $outputDir 'bsl-ls.log'
if ($downloadedCount -gt 0) {
    Write-Host "Downloaded $downloadedCount changed BSL file(s). Running BSL LS 1.1.0-rc.9..."
    $javaArguments = @(
        '-jar', $bslJarPath,
        'analyze',
        '--workspaceDir', $workspace,
        '--srcDir', $sourceDir,
        '--configuration', $configPath,
        '--outputDir', $analysisOutputDir,
        '--reporter', 'json'
    )
    $analysisExitCode = Invoke-CancellableProcess -FilePath $javaPath -Arguments $javaArguments -LogPath $analysisLogPath
    $jsonCandidates = @(Get-ChildItem -LiteralPath $analysisOutputDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    if ($jsonCandidates.Count -eq 0) {
        throw "BSL LS did not produce a JSON report (exit code $analysisExitCode). See $analysisLogPath"
    }
    $analyzerJsonPath = $jsonCandidates[0].FullName
    Copy-Item -LiteralPath $analyzerJsonPath -Destination (Join-Path $outputDir 'bsl-ls.json')
    $analysis = Get-Content -LiteralPath $analyzerJsonPath -Raw | ConvertFrom-Json

    foreach ($fileInfo in $analysis.fileinfos) {
            Stop-ReviewIfCancelled
        $analyzedPath = Get-FileUriPath -Value ([string]$fileInfo.mdoRef)
        if (-not $analyzedPath) {
            $analyzedPath = Get-FileUriPath -Value ([string]$fileInfo.path)
        }
        $fileKey = if ($analyzedPath) { [IO.Path]::GetFullPath($analyzedPath) } else { $null }
        $lineSets = if ($fileKey -and $lineMaps.ContainsKey($fileKey)) { $lineMaps[$fileKey] } else { $null }

        foreach ($diagnostic in $fileInfo.diagnostics) {
            $startLine = [int]$diagnostic.range.start.line + 1
            $endLine = [int]$diagnostic.range.end.line + 1
            $addedAnchorLine = $null
            $hunkAnchorLine = $null
            if ($lineSets) {
                for ($lineNumber = $startLine; $lineNumber -le $endLine; $lineNumber++) {
                    if ($null -eq $addedAnchorLine -and $lineSets.Added.Contains($lineNumber)) { $addedAnchorLine = $lineNumber }
                    if ($null -eq $hunkAnchorLine -and $lineSets.Hunk.Contains($lineNumber) -and
                        ($lineSets.Added.Contains($lineNumber) -or $lineSets.ContextOldByNew.ContainsKey($lineNumber))) {
                        $hunkAnchorLine = $lineNumber
                    }
                }
            }
            $anchorLine = if ($null -ne $addedAnchorLine) { $addedAnchorLine } else { $hunkAnchorLine }
            $ruleKey = "bsl-language-server:$([string]$diagnostic.code)"
            $ruleMetadata = Get-AflRuleMetadata -RuleKey $ruleKey -RuleMetadata $aflRuleMetadata
            $fileRecord = $fileRecords | Where-Object { $_.LocalPath -and $_.LocalPath -eq $fileKey } | Select-Object -First 1
            if ($fileKey -and $fileRecord -and -not $sourceLinesByFile.ContainsKey($fileKey)) {
                $sourceLinesByFile[$fileKey] = @(Get-Content -LiteralPath $fileKey)
            }
            $repositoryPath = if ($fileRecord) { [string]$fileRecord.RepositoryPath } else { [string]$fileInfo.path }
            $suppressionReason = if ($fileKey -and $fileRecord) {
                Get-ReviewSuppressionReason -Code ([string]$diagnostic.code) `
                    -RepositoryPath $repositoryPath -Line $startLine -Message ([string]$diagnostic.message) `
                    -SourceLines $sourceLinesByFile[$fileKey]
            } else { $null }
            $methodIdentity = if ($fileRecord) {
                Get-MethodIdentity -SourceLines $sourceLinesByFile[$fileKey] -Line $startLine
            } else { '<module>' }
            $diagnostics += [PSCustomObject]@{
                Code = [string]$diagnostic.code
                AnalyzerSeverity = [string]$diagnostic.severity
                Severity = if ($ruleMetadata) { [string]$ruleMetadata.Severity } else { [string]$diagnostic.severity }
                RuleKey = $ruleKey
                RuleType = if ($ruleMetadata) { [string]$ruleMetadata.Type } else { '' }
                Title = Get-CommentTitle -RuleKey $ruleKey -Message ([string]$diagnostic.message)
                Message = [string]$diagnostic.message
                File = $repositoryPath
                LocalPath = $fileKey
                Identity = Get-DiagnosticIdentity -RepositoryPath $repositoryPath `
                    -Code ([string]$diagnostic.code) -MethodIdentity $methodIdentity `
                    -Message ([string]$diagnostic.message)
                Line = $startLine
                EndLine = $endLine
                AnchorLine = $anchorLine
                AnchorOldLine = if ($null -ne $anchorLine -and $lineSets.ContextOldByNew.ContainsKey([int]$anchorLine)) { [int]$lineSets.ContextOldByNew[[int]$anchorLine] } else { $null }
                OnAddedLine = $null -ne $addedAnchorLine
                InDiffHunk = $null -ne $anchorLine
                SuppressionReason = $suppressionReason
                BaselineSuppressionReason = $null
                RelatedAddedLine = $false
                IsNewFromBaseline = $false
            }
        }
    }
}

$functionalFindings = [System.Collections.Generic.List[object]]::new()
$functionalCheckWarnings = [System.Collections.Generic.List[string]]::new()

# Cross-check changed form event bindings against the matching MR form module.
foreach ($formRecord in $formMetadataRecords) {
    $modulePath = $formRecord.RepositoryPath -replace '(?i)Form\.form$', 'Module.bsl'
    $moduleRecord = $fileRecords | Where-Object { $_.RepositoryPath -eq $modulePath } | Select-Object -First 1
    $moduleLocalPath = if ($moduleRecord) { [string]$moduleRecord.LocalPath } else { $null }
    if (-not $moduleLocalPath) {
        $relativeModulePath = ConvertTo-ProjectRelativePath -RepositoryPath $modulePath
        if (-not $relativeModulePath) {
            $functionalCheckWarnings.Add("Не удалось сопоставить форму $($formRecord.RepositoryPath) с модулем формы.")
            continue
        }
        $moduleLocalPath = Join-Path (Join-Path $workspace 'form-modules') $relativeModulePath
        try {
            Save-GitLabRepositoryBlob -RepositoryPath $modulePath -Ref ([string]$mr.diff_refs.head_sha) `
                -DestinationPath $moduleLocalPath | Out-Null
        } catch {
            $functionalCheckWarnings.Add("Не удалось скачать модуль формы $modulePath для проверки обработчиков: $($_.Exception.Message)")
            continue
        }
    }

    $lineSets = $lineMapsByRepositoryPath[$formRecord.RepositoryPath.Replace('\', '/')]
    if (-not $lineSets -or $lineSets.Added.Count -eq 0) { continue }
    $moduleSourceLines = @(Get-Content -LiteralPath $moduleLocalPath)
    $declaredMethods = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sourceLine in $moduleSourceLines) {
        $declaration = [regex]::Match([string]$sourceLine, '^\s*(?:Асинх\s+)?(?:Процедура|Функция)\s+(?<name>[А-Яа-яA-Za-z0-9_]+)\s*\(')
        if ($declaration.Success) { [void]$declaredMethods.Add($declaration.Groups['name'].Value) }
    }
    try {
        foreach ($binding in (Get-FormHandlerBindings -FormPath $formRecord.LocalPath)) {
            if (-not $lineSets.Added.Contains([int]$binding.Line) -or $declaredMethods.Contains([string]$binding.Name)) { continue }
            $functionalFindings.Add([PSCustomObject]@{
                RuleKey = 'functional:FormHandlerMissing'
                Severity = 'MAJOR'
                AnalyzerSeverity = 'Static cross-check'
                File = [string]$formRecord.RepositoryPath
                Line = [int]$binding.Line
                Title = 'Не найден обработчик события формы'
                Message = "Form.form связывает событие '$($binding.Event)' с методом '$($binding.Name)', но такой процедуры или функции нет в $modulePath на head MR."
                References = @()
            })
        }
    } catch {
        $functionalCheckWarnings.Add("Не удалось разобрать обработчики в $($formRecord.RepositoryPath): $($_.Exception.Message)")
    }
}

# Detect explicit callers left behind when an exported common-module method is
# removed or renamed. Search the immutable MR head commit, never the active checkout.
$headShaForFunctionalScan = [string]$mr.diff_refs.head_sha
$gitCommandForFunctionalScan = Get-Command git -ErrorAction SilentlyContinue
$headCommitAvailable = $false
$exportReferenceScanPerformed = $false
if ($gitCommandForFunctionalScan -and -not [string]::IsNullOrWhiteSpace($headShaForFunctionalScan)) {
    & $gitCommandForFunctionalScan.Source -C $ProjectRoot cat-file -e "$headShaForFunctionalScan^{commit}" 2>$null
    $headCommitAvailable = $LASTEXITCODE -eq 0
}
if (-not $headCommitAvailable) {
    $functionalCheckWarnings.Add('Проверку вызовов удалённых экспортных методов пропустили: head MR отсутствует в локальном Git-объектном хранилище.')
} else {
    $exportReferenceScanPerformed = $true
    foreach ($change in $changesResponse.changes) {
        $repositoryPath = [string]$change.new_path
        if ($repositoryPath -notmatch '(?i)(?:^|/)CommonModules/(?<module>[^/]+)/Module\.bsl$') { continue }
        $effectiveDiff = if ($effectiveDiffByRepositoryPath.ContainsKey($repositoryPath.Replace('\', '/'))) {
            [string]$effectiveDiffByRepositoryPath[$repositoryPath.Replace('\', '/')]
        } else { [string]$change.diff }
        if ([string]::IsNullOrWhiteSpace($effectiveDiff)) { continue }
        $moduleName = $Matches.module
        $moduleRecord = $fileRecords | Where-Object { $_.RepositoryPath -eq $repositoryPath } | Select-Object -First 1
        if (-not $moduleRecord) { continue }
        $currentModuleLines = @(Get-Content -LiteralPath $moduleRecord.LocalPath)
        $removedExports = [regex]::Matches($effectiveDiff,
            '(?m)^-\s*(?:Асинх\s+)?(?:Процедура|Функция)\s+(?<name>[А-Яа-яA-Za-z0-9_]+)\s*\([^\r\n]*\bЭкспорт\b')
        foreach ($removedExport in $removedExports) {
            $oldMethodName = $removedExport.Groups['name'].Value
            $stillDeclared = $false
            foreach ($sourceLine in $currentModuleLines) {
                if ($sourceLine -match ('^\s*(?:Асинх\s+)?(?:Процедура|Функция)\s+' + [regex]::Escape($oldMethodName) + '\s*\(')) {
                    $stillDeclared = $true
                    break
                }
            }
            if ($stillDeclared) { continue }

            $searchOutput = @(& $gitCommandForFunctionalScan.Source -C $ProjectRoot grep -n -F $oldMethodName `
                $headShaForFunctionalScan -- '*.bsl' 2>$null)
            $grepExitCode = $LASTEXITCODE
            if ($grepExitCode -gt 1) {
                $functionalCheckWarnings.Add("Не удалось выполнить repo-wide поиск вызовов метода $moduleName.$oldMethodName в head MR.")
                continue
            }
            $callReferences = [System.Collections.Generic.List[object]]::new()
            $qualifiedCallPattern = '(?i)\b' + [regex]::Escape($moduleName) + '\s*\.\s*' + [regex]::Escape($oldMethodName) + '\s*\('
            foreach ($searchLine in $searchOutput) {
                $match = [regex]::Match([string]$searchLine, '^[^:]+:(?<path>.+?):(?<line>\d+):(?<text>.*)$')
                if (-not $match.Success -or $match.Groups['text'].Value -match '^\s*//' -or
                    $match.Groups['text'].Value -notmatch $qualifiedCallPattern) { continue }
                $callReferences.Add([PSCustomObject]@{
                    File = $match.Groups['path'].Value
                    Line = [int]$match.Groups['line'].Value
                    Text = $match.Groups['text'].Value.Trim()
                })
            }
            if ($callReferences.Count -eq 0) { continue }
            $referenceSummary = @($callReferences | ForEach-Object { "$($_.File):$($_.Line)" })
            $functionalFindings.Add([PSCustomObject]@{
                RuleKey = 'functional:StaleExportedMethodReference'
                Severity = 'MAJOR'
                AnalyzerSeverity = 'Static cross-check'
                File = $repositoryPath
                Line = $null
                Title = 'Остались вызовы удалённого экспортного метода'
                Message = "Экспортный метод '$moduleName.$oldMethodName' удалён или переименован, но на head MR остались явные вызовы: $($referenceSummary -join ', '). При выполнении этих путей будет вызвано отсутствующее имя метода."
                References = @($callReferences)
            })
        }
    }
}

$baselineIssueCounts = @{}
$baselineRepositoryPaths = @{}
$baselineAnalyzedCount = 0
$diagnosticsForReview = @($diagnostics | Where-Object { [string]::IsNullOrWhiteSpace($_.SuppressionReason) })
$ignoredDiagnostics = @($diagnostics | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SuppressionReason) })
$outsideCandidateFiles = @($diagnosticsForReview | Where-Object { -not $_.InDiffHunk } |
    Select-Object -ExpandProperty File -Unique)
$baselineParameterFiles = @($diagnosticsForReview | Where-Object {
    $_.Code -eq 'UnusedParameters' -and $_.InDiffHunk -and -not $_.OnAddedLine
} | Select-Object -ExpandProperty File -Unique)
$outsideCandidateFiles = @($outsideCandidateFiles + $baselineParameterFiles | Select-Object -Unique)
if ($outsideCandidateFiles.Count -gt 0) {
    $baselineRef = [string]$mr.diff_refs.base_sha
    if ([string]::IsNullOrWhiteSpace($baselineRef)) {
        throw 'MR diff has no base SHA; diagnostics outside diff cannot be compared safely.'
    }
    $baselineWorkspace = Join-Path $workspace 'baseline'
    $baselineSourceDir = Join-Path $baselineWorkspace 'src'
    $baselineAnalysisDir = Join-Path $baselineWorkspace 'analysis'
    New-Item -ItemType Directory -Path $baselineSourceDir -Force | Out-Null
    New-Item -ItemType Directory -Path $baselineAnalysisDir -Force | Out-Null
    Copy-Item -LiteralPath $configPath -Destination (Join-Path $baselineWorkspace '.bsl-language-server.json')
    $baselinePathToRepository = @{}

    foreach ($fileRecord in $fileRecords) {
        if (-not $fileRecord.LocalPath) { continue }
        $repositoryPath = [string]$fileRecord.RepositoryPath
        $change = $changesResponse.changes | Where-Object { $_.new_path -eq $repositoryPath } |
            Select-Object -First 1
        if (-not $change -or $change.new_file -or $change.deleted_file) { continue }
        $relativePath = ConvertTo-ProjectRelativePath -RepositoryPath $repositoryPath
        if (-not $relativePath) { continue }
        $baselinePath = Join-Path $baselineSourceDir $relativePath
        New-Item -ItemType Directory -Path (Split-Path -Parent $baselinePath) -Force | Out-Null
        $oldPath = [string]$change.old_path
        $normalizedRepositoryPath = $repositoryPath.Replace('\', '/')
        if ($baselineBlobByRepositoryPath.ContainsKey($normalizedRepositoryPath)) {
            Copy-Item -LiteralPath ([string]$baselineBlobByRepositoryPath[$normalizedRepositoryPath]) -Destination $baselinePath -Force
        } else {
            Save-GitLabRepositoryBlob -RepositoryPath $oldPath -Ref $baselineRef -DestinationPath $baselinePath | Out-Null
        }
        $baselinePathToRepository[[IO.Path]::GetFullPath($baselinePath)] = $repositoryPath
        $baselineRepositoryPaths[$repositoryPath] = $true
        $baselineAnalyzedCount++
    }

    if ($baselineAnalyzedCount -gt 0) {
        Write-Host "Comparing diagnostics with $baselineAnalyzedCount BSL file(s) at base $baselineRef..."
        $baselineLogPath = Join-Path $outputDir 'bsl-ls-baseline.log'
        $baselineArguments = @(
            '-jar', $bslJarPath, 'analyze',
            '--workspaceDir', $baselineWorkspace,
            '--srcDir', $baselineSourceDir,
            '--configuration', $configPath,
            '--outputDir', $baselineAnalysisDir,
            '--reporter', 'json'
        )
        $baselineExitCode = Invoke-CancellableProcess -FilePath $javaPath -Arguments $baselineArguments -LogPath $baselineLogPath
        $baselineJsonCandidates = @(Get-ChildItem -LiteralPath $baselineAnalysisDir -Filter '*.json' -File)
        if ($baselineJsonCandidates.Count -eq 0) {
            throw "BSL LS did not produce a baseline JSON report. See $baselineLogPath"
        }
        $baselineJsonPath = $baselineJsonCandidates[0].FullName
        Copy-Item -LiteralPath $baselineJsonPath -Destination (Join-Path $outputDir 'bsl-ls-baseline.json')
        $baselineAnalysis = Get-Content -LiteralPath $baselineJsonPath -Raw | ConvertFrom-Json
        foreach ($fileInfo in $baselineAnalysis.fileinfos) {
            $analyzedPath = Get-FileUriPath -Value ([string]$fileInfo.mdoRef)
            if (-not $analyzedPath) { $analyzedPath = Get-FileUriPath -Value ([string]$fileInfo.path) }
            $fileKey = if ($analyzedPath) { [IO.Path]::GetFullPath($analyzedPath) } else { $null }
            if (-not $fileKey -or -not $baselinePathToRepository.ContainsKey($fileKey)) { continue }
            $repositoryPath = [string]$baselinePathToRepository[$fileKey]
            $sourceLines = @(Get-Content -LiteralPath $fileKey)
            foreach ($diagnostic in $fileInfo.diagnostics) {
                $methodIdentity = Get-MethodIdentity -SourceLines $sourceLines `
                    -Line ([int]$diagnostic.range.start.line + 1)
                $identity = Get-DiagnosticIdentity -RepositoryPath $repositoryPath `
                    -Code ([string]$diagnostic.code) -MethodIdentity $methodIdentity `
                    -Message ([string]$diagnostic.message)
                if (-not $baselineIssueCounts.ContainsKey($identity)) { $baselineIssueCounts[$identity] = 0 }
                $baselineIssueCounts[$identity]++
            }
        }
    }
}

$sourceIssueCounts = @{}
$shownIssueCounts = @{}
$promotedIssueCounts = @{}
foreach ($finding in $diagnosticsForReview) {
    if (-not $sourceIssueCounts.ContainsKey($finding.Identity)) { $sourceIssueCounts[$finding.Identity] = 0 }
    $sourceIssueCounts[$finding.Identity]++
    if ($finding.InDiffHunk) {
        if (-not $shownIssueCounts.ContainsKey($finding.Identity)) { $shownIssueCounts[$finding.Identity] = 0 }
        $shownIssueCounts[$finding.Identity]++
    }
}
foreach ($finding in $diagnosticsForReview) {
    if ($finding.InDiffHunk -or -not $baselineRepositoryPaths.ContainsKey($finding.File)) { continue }
    $baselineCount = if ($baselineIssueCounts.ContainsKey($finding.Identity)) {
        [int]$baselineIssueCounts[$finding.Identity]
    } else { 0 }
    $newCount = [int]$sourceIssueCounts[$finding.Identity] - $baselineCount
    $shownCount = if ($shownIssueCounts.ContainsKey($finding.Identity)) {
        [int]$shownIssueCounts[$finding.Identity]
    } else { 0 }
    $promotedCount = if ($promotedIssueCounts.ContainsKey($finding.Identity)) {
        [int]$promotedIssueCounts[$finding.Identity]
    } else { 0 }
    if ($newCount -le $shownCount + $promotedCount) { continue }

    $finding.IsNewFromBaseline = $true
    $promotedIssueCounts[$finding.Identity] = $promotedCount + 1
    if ($finding.Code -eq 'DuplicateStringLiteral' -and $finding.LocalPath -and
        $lineMaps.ContainsKey($finding.LocalPath) -and $sourceLinesByFile.ContainsKey($finding.LocalPath)) {
        $relatedLine = Find-AddedDuplicateLiteralLine -DiagnosticLine $finding.Line `
            -Message $finding.Message -LineSets $lineMaps[$finding.LocalPath] `
            -SourceLines $sourceLinesByFile[$finding.LocalPath]
        if ($null -ne $relatedLine) {
            $finding.AnchorLine = $relatedLine
            $finding.AnchorOldLine = $null
            $finding.OnAddedLine = $true
            $finding.InDiffHunk = $true
            $finding.RelatedAddedLine = $true
        }
    }
}

# A diagnostic on an unchanged declaration can fall inside a hunk because the
# method body changed. Do not recommend removing an unused parameter when the
# same method/parameter was already diagnosed at the MR base.
$baselineExistingDiagnostics = @()
$matchedBaselineParameterCounts = @{}
foreach ($finding in ($diagnosticsForReview | Sort-Object File, Line, Code)) {
    if ($finding.Code -ne 'UnusedParameters' -or -not $finding.InDiffHunk -or $finding.OnAddedLine -or
        -not $baselineRepositoryPaths.ContainsKey($finding.File)) { continue }
    $baselineCount = if ($baselineIssueCounts.ContainsKey($finding.Identity)) { [int]$baselineIssueCounts[$finding.Identity] } else { 0 }
    $matchedCount = if ($matchedBaselineParameterCounts.ContainsKey($finding.Identity)) { [int]$matchedBaselineParameterCounts[$finding.Identity] } else { 0 }
    if ($matchedCount -ge $baselineCount) { continue }
    $finding.BaselineSuppressionReason = 'Неиспользуемый параметр уже диагностировался на базе MR; сигнатура метода не добавлена и не изменена в diff.'
    $baselineExistingDiagnostics += $finding
    $matchedBaselineParameterCounts[$finding.Identity] = $matchedCount + 1
}
if ($baselineExistingDiagnostics.Count -gt 0) {
    $diagnosticsForReview = @($diagnosticsForReview | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.BaselineSuppressionReason) })
}

$edtReview = $null
$edtError = $null
if (-not $SkipEdt) {
    Write-Host "Running EDT validation for changed objects through the existing AFLT workspace..."
    try {
        $edtReview = Invoke-AflEdtMrReview -MergeRequest $mr -Changes @($changesResponse.changes) -ProjectRoot $ProjectRoot -GitLabToken $token -RulesPath $edtRulesPath -OutputDirectory $outputDir -ConfirmEdtReview:$ConfirmEdtReview
    }
    catch {
        $edtError = $_.Exception.Message
        if (Test-ReviewCancellationRequested) {
            if ($edtError -match '(?i)Files changed during EDT validation|Could not restore|Original branch .* moved|refusing automatic branch switch') {
                Write-Host "Cancellation requested, but the original branch could not be restored safely: $edtError"
                Stop-ReviewIfCancelled -ExitCode 131
            }
            Stop-ReviewIfCancelled
        }
        Write-Warning "EDT review was not completed: $edtError"
    }
    Stop-ReviewIfCancelled
}

# Collapse only analyzer pairs whose equivalence was confirmed. A match requires
# the exact repository path and line, so unrelated findings at nearby lines stay separate.
$crossAnalyzerBslCodeByEdtRule = @{
    'EDT-206' = 'ConsecutiveEmptyLines'
}
$crossAnalyzerBslKeys = @{}
$crossAnalyzerEdtKeys = @{}
if ($edtReview) {
    foreach ($edtFinding in @($edtReview.findings)) {
        $edtCode = [string]$edtFinding.RuleKey
        if (-not $crossAnalyzerBslCodeByEdtRule.ContainsKey($edtCode) -or -not $edtFinding.LocationIsExact) { continue }
        $locationMatch = [regex]::Match([string]$edtFinding.Location, '(?i)(?:строка|line)\s*(\d+)')
        $findingPaths = @($edtFinding.Paths)
        if (-not $locationMatch.Success -or $findingPaths.Count -eq 0) { continue }
        $edtPath = ([string]$findingPaths[0]).Replace('\', '/')
        $edtLine = [int]$locationMatch.Groups[1].Value
        $bslCode = [string]$crossAnalyzerBslCodeByEdtRule[$edtCode]
        $matches = @($diagnosticsForReview | Where-Object {
            [string]$_.Code -ceq $bslCode -and
            ([string]$_.File).Replace('\', '/') -ceq $edtPath -and
            [int]$_.AnchorLine -eq $edtLine
        })
        foreach ($bslFinding in $matches) {
            $bslKey = '{0}|{1}|{2}' -f $bslFinding.File, $bslFinding.AnchorLine, $bslFinding.Code
            $crossAnalyzerBslKeys[$bslKey] = $edtCode
            $edtKey = '{0}|{1}|{2}' -f $edtPath, $edtLine, $edtCode
            $crossAnalyzerEdtKeys[$edtKey] = $bslCode
        }
    }
}

$changedFindings = @($diagnosticsForReview | Where-Object { $_.InDiffHunk })
$addedLineFindings = @($diagnosticsForReview | Where-Object { $_.OnAddedLine })
$baselineNewOutsideFindings = @($diagnosticsForReview | Where-Object {
    $_.IsNewFromBaseline -and -not $_.InDiffHunk
})
$outsideFindings = @($diagnosticsForReview | Where-Object {
    -not $_.InDiffHunk -and -not $_.IsNewFromBaseline
})
$fallbackDiffPathSet = @{}
foreach ($fallbackRecord in $diffFallbackRecords) {
    $fallbackDiffPathSet[[string]$fallbackRecord.File.Replace('\', '/')] = $true
}
$inlineAnnotations = @(
    foreach ($finding in $changedFindings) {
        $duplicateKey = '{0}|{1}|{2}' -f $finding.File, $finding.AnchorLine, $finding.Code
        if ($crossAnalyzerBslKeys.ContainsKey($duplicateKey)) { continue }
        $change = $changesResponse.changes | Where-Object { $_.new_path -eq $finding.File } | Select-Object -First 1
        if (-not $change) { continue }
        $ruleKey = [string]$finding.RuleKey
        $title = [string]$finding.Title
        $body = Format-ReviewComment -Severity ([string]$finding.Severity) -RuleKey $ruleKey -Title $title -Message ([string]$finding.Message)
        $serverHasInlineDiff = -not $fallbackDiffPathSet.ContainsKey(([string]$finding.File).Replace('\', '/'))
        if ($finding.RelatedAddedLine) {
            $body += "`n`nАнализатор указал на первое вхождение вне diff; новый повтор находится на добавленной строке $($finding.AnchorLine)."
        }
        if (-not $serverHasInlineDiff) {
            $body += "`n`nЛокально восстановленный diff указывает строку $($finding.AnchorLine), но GitLab не вернул diff этого файла; комментарий подготовлен как общее обсуждение без inline-позиции."
        }
        $position = [ordered]@{
            position_type = 'text'
            base_sha = [string]$mr.diff_refs.base_sha
            start_sha = [string]$mr.diff_refs.start_sha
            head_sha = [string]$mr.diff_refs.head_sha
            old_path = [string]$change.old_path
            new_path = [string]$change.new_path
        }
        if ($null -ne $finding.AnchorOldLine) {
            $position.old_line = [int]$finding.AnchorOldLine
            $position.new_line = [int]$finding.AnchorLine
        }
        else {
            $position.new_line = [int]$finding.AnchorLine
        }
        [PSCustomObject]@{
            type = if ($serverHasInlineDiff) { 'diff_note' } else { 'mr_note' }
            rule = $ruleKey
            severity = [string]$finding.Severity
            analyzerSeverity = [string]$finding.AnalyzerSeverity
            file = [string]$finding.File
            line = [int]$finding.AnchorLine
            uploadEligible = $true
            body = $body
            position = if ($serverHasInlineDiff) { [PSCustomObject]$position } else { $null }
        }
    }
)
$summaryAnnotations = @(
    foreach ($finding in $baselineNewOutsideFindings) {
        $body = Format-ReviewComment -Severity ([string]$finding.Severity) `
            -RuleKey ([string]$finding.RuleKey) -Title ([string]$finding.Title) `
            -Message ([string]$finding.Message)
        $body += "`n`nДиагностика появилась относительно базы MR, но её строка вне diff. " +
            "Файл: ``$($finding.File)``; строка: $($finding.Line)."
        [PSCustomObject]@{
            type = 'mr_note'
            rule = [string]$finding.RuleKey
            severity = [string]$finding.Severity
            analyzerSeverity = [string]$finding.AnalyzerSeverity
            file = [string]$finding.File
            line = [int]$finding.Line
            uploadEligible = $true
            body = $body
            position = $null
        }
    }
    foreach ($finding in $functionalFindings) {
        $body = Format-ReviewComment -Severity ([string]$finding.Severity) `
            -RuleKey ([string]$finding.RuleKey) -Title ([string]$finding.Title) `
            -Message ([string]$finding.Message)
        if ($finding.Line) { $body += "`n`nФайл: ``$($finding.File)``; строка: $($finding.Line)." }
        [PSCustomObject]@{
            type = 'mr_note'
            rule = [string]$finding.RuleKey
            severity = [string]$finding.Severity
            analyzerSeverity = [string]$finding.AnalyzerSeverity
            file = [string]$finding.File
            line = $finding.Line
            uploadEligible = $true
            body = $body
            position = $null
        }
    }
    if ($edtReview) {
        foreach ($finding in @($edtReview.findings)) {
            $profileLimit = [regex]::Match([string]$finding.RuleName, 'более\s+чем\s+(\d+)', 'IgnoreCase')
            $runtimeLimit = [regex]::Match([string]$finding.Message, 'более\s+чем\s+(\d+)', 'IgnoreCase')
            $thresholdMismatch = $profileLimit.Success -and $runtimeLimit.Success -and $profileLimit.Groups[1].Value -ne $runtimeLimit.Groups[1].Value
            $thresholdWarning = if ($thresholdMismatch) { "`n`n⚠️ Порог в профиле Sonar ($($profileLimit.Groups[1].Value)) отличается от порога диагностики EDT ($($runtimeLimit.Groups[1].Value)); не публиковать до сверки настройки." } else { '' }
            $ruleKey = "edt-rules:$($finding.RuleKey)"
            $title = Get-CommentTitle -RuleKey $ruleKey -RuleName ([string]$finding.RuleName) -Message ([string]$finding.Message)
            $commentMessage = [string]$finding.Message + $thresholdWarning
            $findingPaths = @($finding.Paths)
            $locationMatch = [regex]::Match([string]$finding.Location, '(?i)(?:строка|line)\s*(\d+)')
            if ($finding.LocationIsExact -and $locationMatch.Success -and $findingPaths.Count -gt 0) {
                $duplicateKey = '{0}|{1}|{2}' -f ([string]$findingPaths[0]).Replace('\', '/'), [int]$locationMatch.Groups[1].Value, [string]$finding.RuleKey
                if ($crossAnalyzerEdtKeys.ContainsKey($duplicateKey)) {
                    $commentMessage += " Это же место отмечено BSL LS правилом ``bsl-language-server:$($crossAnalyzerEdtKeys[$duplicateKey])``; оставлено одно общее замечание от EDT."
                }
            }
            $body = Format-ReviewComment -Severity ([string]$finding.Severity) -RuleKey $ruleKey -Title $title -Message $commentMessage
            $file = if ($findingPaths.Count -gt 0) { [string]$findingPaths[0] } else { $null }
            $line = if ($locationMatch.Success) { [int]$locationMatch.Groups[1].Value } else { $null }
            $lineSets = if ($file -and $lineMapsByRepositoryPath.ContainsKey($file.Replace('\', '/'))) { $lineMapsByRepositoryPath[$file.Replace('\', '/')] } else { $null }
            $change = if ($file) { $changesResponse.changes | Where-Object { $_.new_path -eq $file } | Select-Object -First 1 } else { $null }
            $inlineLine = $finding.LocationIsExact -and $null -ne $line -and $lineSets -and
                -not $fallbackDiffPathSet.ContainsKey(([string]$file).Replace('\', '/')) -and
                ($lineSets.Added.Contains([int]$line) -or $lineSets.ContextOldByNew.ContainsKey([int]$line))
            $position = $null
            if ($inlineLine -and $change) {
                $position = [ordered]@{
                    position_type = 'text'
                    base_sha = [string]$mr.diff_refs.base_sha
                    start_sha = [string]$mr.diff_refs.start_sha
                    head_sha = [string]$mr.diff_refs.head_sha
                    old_path = [string]$change.old_path
                    new_path = [string]$change.new_path
                }
                if ($lineSets.ContextOldByNew.ContainsKey([int]$line)) {
                    $position.old_line = [int]$lineSets.ContextOldByNew[[int]$line]
                    $position.new_line = [int]$line
                }
                else {
                    $position.new_line = [int]$line
                }
            }
            if (-not $position) {
                $locationText = if ($finding.LocationIsExact) { [string]$finding.Location } else { 'точное место не удалось однозначно сопоставить' }
                $body += "`n`nОбъект: $($finding.ObjectName); файл: ``$file``; место: $locationText."
            }
            if ([int]$finding.Count -gt 1) {
                $body += "`n`nКоличество новых срабатываний: $([int]$finding.Count)."
            }
            [PSCustomObject]@{
                type = if ($position) { 'diff_note' } else { 'mr_note' }
                rule = $ruleKey
                severity = [string]$finding.Severity
                file = $file
                line = $line
                uploadEligible = -not $thresholdMismatch
                body = $body
                position = if ($position) { [PSCustomObject]$position } else { $null }
            }
        }
    }
)
foreach ($note in (@($inlineAnnotations) + @($summaryAnnotations))) {
    if ($note.type -ne 'diff_note' -or [string]::IsNullOrWhiteSpace([string]$note.file)) { continue }
    $repositoryPath = ([string]$note.file).Replace('\', '/')
    if (-not $effectiveDiffByRepositoryPath.ContainsKey($repositoryPath)) { continue }
    $excerpt = Get-DiffExcerpt -DiffText ([string]$effectiveDiffByRepositoryPath[$repositoryPath]) -TargetLine ([int]$note.line)
    if ($excerpt) { $note | Add-Member -NotePropertyName diffExcerpt -NotePropertyValue $excerpt -Force }
}
$annotationExport = [PSCustomObject]@{
    schemaVersion = 1
    project = $projectPath
    mergeRequest = [PSCustomObject]@{
        iid = [int]$mrIid
        url = [string]$MergeRequestUrl
        title = [string]$mr.title
        state = [string]$mr.state
        sourceBranch = [string]$mr.source_branch
        targetBranch = [string]$mr.target_branch
        baseSha = [string]$mr.diff_refs.base_sha
        startSha = [string]$mr.diff_refs.start_sha
        headSha = [string]$mr.diff_refs.head_sha
        stateFingerprint = ''
    }
    analysis = [PSCustomObject]@{
        bslLs = 'completed'
        edt = if ($SkipEdt) { 'skipped' } elseif ($edtError) { 'failed' } else { 'completed' }
        edtError = $edtError
    }
    diffNotes = @($inlineAnnotations | Where-Object { $_.type -eq 'diff_note' }) + @($summaryAnnotations | Where-Object { $_.type -eq 'diff_note' })
    mrNotes = @($inlineAnnotations | Where-Object { $_.type -ne 'diff_note' }) + @($summaryAnnotations | Where-Object { $_.type -ne 'diff_note' })
}
$stateParts = @(
    [string]$projectPath
    [string]$mrIid
    [string]$mr.state
    [string]$mr.source_branch
    [string]$mr.target_branch
    [string]$mr.diff_refs.base_sha
    [string]$mr.diff_refs.start_sha
    [string]$mr.diff_refs.head_sha
)
$stateBytes = [Text.Encoding]::UTF8.GetBytes([string]::Join("`n", [string[]]$stateParts))
$annotationExport.mergeRequest.stateFingerprint = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stateBytes)).ToLowerInvariant()
$annotationsPath = Join-Path $outputDir 'gitlab-annotations.json'
$annotationExport | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $annotationsPath -Encoding UTF8
$mrTitle = Escape-MarkdownCell ([string]$mr.title)
$reportLines = [System.Collections.Generic.List[string]]::new()
$reportLines.Add("# Локальное ревью МР !$mrIid - $mrTitle")
$reportLines.Add('')
$reportLines.Add("- URL: $MergeRequestUrl")
$reportLines.Add("- Состояние MR (SHA-256): $($annotationExport.mergeRequest.stateFingerprint)")
$reportLines.Add("- Автор: $((Escape-MarkdownCell ([string]$mr.author.name)))")
$reportLines.Add("- Source → target: $((Escape-MarkdownCell ([string]$mr.source_branch))) → $((Escape-MarkdownCell ([string]$mr.target_branch)))")
$reportLines.Add("- Состояние: $((Escape-MarkdownCell ([string]$mr.state)))")
$reportLines.Add("- HEAD source branch: $([string]$mr.diff_refs.head_sha)")
$reportLines.Add("- Режим: только чтение; комментарии, статусы, метки и исполнители не изменялись.")
$reportLines.Add('')
$reportLines.Add('## Изменённые BSL-файлы')
if ($fileRecords.Count -eq 0) {
    $reportLines.Add('Изменённых BSL-файлов в diff нет.')
}
else {
    foreach ($record in $fileRecords) {
        $reportLines.Add(("- {0} ({1}; +{2} строк, {3} строк в контексте diff)" -f $record.RepositoryPath, $record.Status, $record.AddedLineCount, $record.HunkLineCount))
    }
}
if ($nonBslFiles.Count -gt 0) {
    $reportLines.Add('')
$reportLines.Add('## Другие изменённые файлы')
    foreach ($path in $nonBslFiles) {
        $reportLines.Add(("- {0} (не анализируется BSL LS)" -f $path))
    }
}
foreach ($skipped in $skippedFiles) {
    $reportLines.Add("- Не удалось сопоставить с локальным проектом, пропущен: $skipped")
}
$reportLines.Add('')
if ($diffFallbackRecords.Count -gt 0) {
    $reportLines.Add('## Файлы с восстановленным diff')
    foreach ($record in $diffFallbackRecords) {
        $reportLines.Add(("- {0}: GitLab вернул пустой diff, локально восстановлено по blobs base/head; +{1} строк, {2} строк в контексте." -f $record.File, $record.AddedLineCount, $record.HunkLineCount))
    }
    $reportLines.Add('')
}
if ($formMetadataRecords.Count -gt 0 -or $functionalFindings.Count -gt 0 -or $functionalCheckWarnings.Count -gt 0) {
    $reportLines.Add('## Функциональные перекрёстные проверки')
    $reportLines.Add("- Проверка изменённых обработчиков Form.form по модулю формы MR head выполнена; найдено отсутствующих обработчиков: $(@($functionalFindings | Where-Object { $_.RuleKey -eq 'functional:FormHandlerMissing' }).Count).")
    $exportScanStatus = if ($exportReferenceScanPerformed) { 'выполнена' } else { 'пропущена' }
    $reportLines.Add("- Проверка вызовов удалённых экспортных методов по Git-дереву MR head $exportScanStatus; найдено оставшихся вызовов: $(@($functionalFindings | Where-Object { $_.RuleKey -eq 'functional:StaleExportedMethodReference' }).Count).")
    foreach ($finding in $functionalFindings) {
        $location = if ($finding.Line) { "$($finding.File):$($finding.Line)" } else { [string]$finding.File }
        $reportLines.Add(("- [{0}] {1} — {2}" -f $finding.Severity, $finding.Message, $location))
    }
    foreach ($warning in $functionalCheckWarnings) { $reportLines.Add("- Ограничение проверки: $warning") }
    $reportLines.Add('')
}
$reportLines.Add('## BSL Language Server')
if ($downloadedCount -eq 0) {
$reportLines.Add('Анализ не запускался: изменённых BSL-файлов нет. Остальные типы файлов этим скриптом не анализируются.')
}
else {
    $reportLines.Add("- Запущен BSL LS 1.1.0-rc.9 с профилем приложения runner/bsl-language-server.json.")
    $reportLines.Add("- Всего диагностик в скачанных файлах: $($diagnostics.Count).")
    $reportLines.Add("- Рассматриваются как замечания: $($diagnosticsForReview.Count); распознано корректных контекстных исключений: $($ignoredDiagnostics.Count).")
    $reportLines.Add("- С базой MR сравнено BSL-файлов: $baselineAnalyzedCount; новых диагностик со строкой вне diff: $($baselineNewOutsideFindings.Count).")
    $reportLines.Add("- На добавленных строках: $($addedLineFindings.Count); в контексте изменённых hunks: $($changedFindings.Count).")
    $reportLines.Add("- Требуют разбора до передачи: $($addedLineFindings.Count + $baselineNewOutsideFindings.Count) новых или привязанных к добавленным строкам диагностик; каждую нужно исправить или мотивированно отклонить.")
    $reportLines.Add("- Старых диагностик вне diff: $($outsideFindings.Count). Они показаны только в сыром JSON.")
    $reportLines.Add("- Замечаний UnusedParameters на неизменённых сигнатурах, уже существовавших на базе MR: $($baselineExistingDiagnostics.Count); они не включены в рекомендации.")
    $reportLines.Add('- BSL LS покрывает BSL-часть профиля; ниже отдельно приведён результат EDT.')
    $reportLines.Add('')
    $reportLines.Add('### Диагностики, пересекающие diff')
    if ($changedFindings.Count -eq 0) {
        $reportLines.Add('Нет диагностик, пересекающих изменённые строки или контекст diff.')
    }
    else {
        foreach ($finding in ($changedFindings | Sort-Object File, Line, Code)) {
            $message = Escape-MarkdownCell $finding.Message
            $lineLabel = if ($finding.AnchorLine -eq $finding.EndLine) { "$($finding.AnchorLine)" } else { "$($finding.AnchorLine) (диагностика: $($finding.Line)-$($finding.EndLine))" }
            $where = if ($finding.RelatedAddedLine) { "новый повтор; первое вхождение: $($finding.Line)" } elseif ($finding.OnAddedLine) { 'added' } else { 'diff context' }
            $duplicateKey = '{0}|{1}|{2}' -f $finding.File, $finding.AnchorLine, $finding.Code
            $duplicateNote = if ($crossAnalyzerBslKeys.ContainsKey($duplicateKey)) { " (то же замечание EDT-$($crossAnalyzerBslKeys[$duplicateKey]); общий комментарий выведен в разделе EDT)" } else { '' }
            $reportLines.Add(("- [{0}] {1} — {2}:{3} ({4}){5}" -f $finding.Severity, $finding.Title, $finding.File, $lineLabel, $where, $duplicateNote))
            $reportLines.Add(('  Правило AFL: `{0}`' -f $finding.RuleKey))
            $reportLines.Add(("  {0}" -f $message))
        }
    }
    if ($outsideFindings.Count -gt 0) {
        $reportLines.Add('')
        $reportLines.Add('### Диагностики вне diff по кодам')
        foreach ($group in ($outsideFindings | Group-Object { "$($_.Code) [$($_.Severity)]" } | Sort-Object Name)) {
            $reportLines.Add(("- {0}: {1}" -f $group.Name, $group.Count))
        }
    }
}
$reportLines.Add('')
$reportLines.Add('## EDT — профиль AFL with EDT')
if ($SkipEdt) {
    $reportLines.Add('EDT-прогон пропущен параметром -SkipEdt.')
}
elseif ($edtError) {
    $reportLines.Add("- EDT-прогон не завершён: $((Escape-MarkdownCell $edtError))")
}
elseif ($edtReview) {
    $reportLines.Add("- Запущена валидация EDT в существующем проекте; профиль содержит $($edtReview.activeRuleCount) активных правил EDT.")
    $reportLines.Add("- Сверены исходный код МР $($edtReview.headSha) и база $($edtReview.baselineSha); новых маркеров в изменённых объектах: $(@($edtReview.findings).Count).")
    $reportLines.Add("- Проверено объектов: $(@($edtReview.objectsChecked).Count); несопоставленных маркеров source: $($edtReview.sourceUnmappedMarkers).")
    if (@($edtReview.filteredFindings).Count -gt 0) {
        $reportLines.Add("- Отфильтровано подозрительных EDT-23: $(@($edtReview.filteredFindings).Count); для них не найдено изменения исходного файла или упоминания метода в строках diff.")
        foreach ($filteredFinding in $edtReview.filteredFindings) {
            $filteredPath = @($filteredFinding.Paths | Select-Object -First 1)
            $reportLines.Add(("  - {0}: {1} — {2}" -f $filteredFinding.ObjectName, (Escape-MarkdownCell $filteredFinding.Message), $filteredPath))
            $reportLines.Add(("    Причина: {0}" -f (Escape-MarkdownCell $filteredFinding.Reason)))
            if ($filteredFinding.Verification -and $filteredFinding.Verification.State -ne 'not_checked') {
                $reportLines.Add(("    Доп.проверка: {0}. {1}" -f $filteredFinding.Verification.State, (Escape-MarkdownCell $filteredFinding.Verification.Details)))
            }
        }
    }
    $verifiedFindings = @($edtReview.findings | Where-Object { $_.Verification -and $_.Verification.State -ne 'not_checked' })
    if ($verifiedFindings.Count -gt 0) {
        $reportLines.Add('')
        $reportLines.Add('### Дополнительные проверки сомнительных EDT-замечаний')
        $reportLines.Add('Раннер сверил отдельные выводы с исходниками и метаданными МР; это помогает обнаруживать ссылки, привязки обработчиков и расхождения с моделью формы.')
        foreach ($verifiedFinding in ($verifiedFindings | Sort-Object RuleKey, ObjectName, Location, Message)) {
            $reportLines.Add(("- EDT-{0} / {1}: {2}" -f $verifiedFinding.RuleKey, (Escape-MarkdownCell $verifiedFinding.ObjectName), (Escape-MarkdownCell $verifiedFinding.Verification.State)))
            $reportLines.Add(("  {0}" -f (Escape-MarkdownCell $verifiedFinding.Verification.Details)))
        }
    }
    $reportLines.Add('- EDT-маркеры сопоставляются с GitLab diff по пути и номеру строки, если позиция точна. Для маркера вне diff или с неоднозначным местом публикуется комментарий к МР с указанием объекта/файла.')
    if (@($edtReview.findings).Count -eq 0) {
        $reportLines.Add('Новых замечаний профиля AFL EDT по затронутым объектам не обнаружено.')
    }
    else {
        $reportLines.Add('')
        $reportLines.Add('| Важность | Ключ правила AFL | Объект | Место | Замечание |')
        $reportLines.Add('| --- | --- | --- | --- | --- |')
        foreach ($finding in ($edtReview.findings | Sort-Object Severity, RuleKey, ObjectName, Location, Message)) {
            $reportLines.Add(('| {0} | edt-rules:{1} — {2} | {3} | {4} | {5} |' -f $finding.Severity, $finding.RuleKey, (Escape-MarkdownCell $finding.RuleName), (Escape-MarkdownCell $finding.ObjectName), (Escape-MarkdownCell $finding.Location), (Escape-MarkdownCell $finding.Message)))
            $profileLimit = [regex]::Match([string]$finding.RuleName, 'более\s+чем\s+(\d+)', 'IgnoreCase')
            $runtimeLimit = [regex]::Match([string]$finding.Message, 'более\s+чем\s+(\d+)', 'IgnoreCase')
            if ($profileLimit.Success -and $runtimeLimit.Success -and $profileLimit.Groups[1].Value -ne $runtimeLimit.Groups[1].Value) {
                $reportLines.Add(("  ⚠ Порог AFL/Sonar ({0}) отличается от порога диагностики EDT ({1}); это правило требует сверки настройки и не включено в безопасную загрузку." -f $profileLimit.Groups[1].Value, $runtimeLimit.Groups[1].Value))
            }
        }
    }
    if ($baselineNewOutsideFindings.Count -gt 0) {
        $reportLines.Add('')
        $reportLines.Add('### Новые относительно базы MR диагностики вне diff')
        foreach ($finding in ($baselineNewOutsideFindings | Sort-Object File, Line, Code)) {
            $reportLines.Add(("- [{0}] {1} — {2}:{3}" -f $finding.Severity,
                (Escape-MarkdownCell $finding.Title), $finding.File, $finding.Line))
            $reportLines.Add(('  Правило AFL: `{0}`' -f $finding.RuleKey))
        }
    }
    if ($ignoredDiagnostics.Count -gt 0) {
        $reportLines.Add('')
        $reportLines.Add('### Распознанные контекстные исключения')
        foreach ($group in ($ignoredDiagnostics | Group-Object File, Code, SuppressionReason | Sort-Object Name)) {
            $firstFinding = $group.Group[0]
            $ignoredLines = @($group.Group | Select-Object -ExpandProperty Line -Unique | Sort-Object { [int]$_ })
            $lineList = [string]::Join(', ', [string[]]$ignoredLines)
            $reportLines.Add(("- {0} — {1} (случаев: {2}; строки: {3})." -f $firstFinding.RuleKey,
                $firstFinding.File, $group.Count, $lineList))
            $reportLines.Add(("  Причина: {0}" -f (Escape-MarkdownCell $firstFinding.SuppressionReason)))
        }
    }
    if ($baselineExistingDiagnostics.Count -gt 0) {
        $reportLines.Add('')
        $reportLines.Add('### Старые диагностики на неизменённых сигнатурах')
        foreach ($finding in $baselineExistingDiagnostics) {
            $reportLines.Add(("- {0}:{1} — {2}" -f $finding.File, $finding.Line, (Escape-MarkdownCell $finding.Message)))
            $reportLines.Add(("  Исключено из рекомендаций: {0}" -f $finding.BaselineSuppressionReason))
        }
    }
}
if ($changesResponse.PSObject.Properties.Name -contains 'overflow' -and $changesResponse.overflow) {
    $reportLines.Add('')
    $reportLines.Add('ВНИМАНИЕ: GitLab сообщает об усечённом diff; автоматический анализ остановлен бы до выдачи отчёта.')
}
$reportPath = Join-Path $outputDir 'review.md'
Stop-ReviewIfCancelled
Set-Content -LiteralPath $reportPath -Value $reportLines -Encoding UTF8

Write-Host ''
Write-Host "MR !${mrIid}: $($mr.title)"
Write-Host "Changed BSL files analyzed: $downloadedCount"
Write-Host "Diagnostics on added lines: $($addedLineFindings.Count)"
$reviewRequiredCount = $addedLineFindings.Count + $baselineNewOutsideFindings.Count
if ($reviewRequiredCount -gt 0) {
    Write-Warning "MR !$mrIid has $reviewRequiredCount new or added-line BSL diagnostics. Review every finding before transfer."
}
Write-Host "Diagnostics intersecting diff hunks: $($changedFindings.Count)"
Write-Host "Local report: $reportPath"
Write-Host "Annotation export: $annotationsPath"
if ($downloadedCount -gt 0) {
    Write-Host "Raw BSL LS report: $(Join-Path $outputDir 'bsl-ls.json')"
}
if ($edtReview) {
    Write-Host "New EDT findings: $(@($edtReview.findings).Count)"
    Write-Host "Raw EDT report: $(Join-Path $outputDir 'edt-review.json')"
}

$workspaceFull = [IO.Path]::GetFullPath($workspace)
$tempRootFull = $tempRoot.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
if ($workspaceFull.StartsWith($tempRootFull, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path -Leaf $workspaceFull).StartsWith('AFL-MR-Review-', [StringComparison]::OrdinalIgnoreCase)) {
    Remove-Item -LiteralPath $workspaceFull -Recurse -Force
}
