[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$AnnotationFile,

    [switch]$Apply,
    [switch]$InlineOnly,
    [switch]$ConfirmUpload
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding

$export = Get-Content -LiteralPath $AnnotationFile -Raw | ConvertFrom-Json
if ([int]$export.schemaVersion -ne 1) { throw 'Unsupported annotation export schemaVersion.' }
if (-not $export.project -or -not $export.mergeRequest.iid -or -not $export.mergeRequest.headSha) {
    throw 'Annotation export is missing project or merge request identity.'
}
$allNotes = if ($InlineOnly) { @($export.diffNotes) } else { @(@($export.diffNotes) + @($export.mrNotes)) }
if ($allNotes.Count -eq 0) {
    if ($InlineOnly) { Write-Host 'No inline diff annotations in export. Nothing to upload.' }
    else { Write-Host 'No annotations in export. Nothing to upload.' }
    return
}
$blockedNotes = @($allNotes | Where-Object {
    $_.PSObject.Properties.Name -contains 'uploadEligible' -and -not $_.uploadEligible
})
$blockedCount = $blockedNotes.Count
$notes = @($allNotes | Where-Object {
    $_.PSObject.Properties.Name -notcontains 'uploadEligible' -or $_.uploadEligible
})
if ($notes.Count -eq 0) {
    Write-Host "No eligible annotations to upload; skipped $blockedCount finding(s) requiring rule review."
    return
}

$mrUri = [Uri]$export.mergeRequest.url
$apiRoot = $mrUri.GetLeftPart([UriPartial]::Authority) + '/api/v4'
$axiomaUrl = [string]$env:AXIOMA_MR_AXIOMA_GITLAB_URL
$axiomaUri = $null
$isAxioma = [Uri]::TryCreate($axiomaUrl, [UriKind]::Absolute, [ref]$axiomaUri) -and
    $mrUri.Host -eq $axiomaUri.Host -and $mrUri.Port -eq $axiomaUri.Port
$configuredProjectId = [string]$env:AXIOMA_MR_AXIOMA_PROJECT_ID
$apiProject = if ($isAxioma -and $configuredProjectId) { $configuredProjectId } else { [string]$export.project }
$projectId = [Uri]::EscapeDataString($apiProject)
$mrApi = "$apiRoot/projects/$projectId/merge_requests/$([int]$export.mergeRequest.iid)"
if ($isAxioma) {
    $readToken = $env:GITLAB_AXIOMA_API_TOKEN
    if ([string]::IsNullOrWhiteSpace($readToken)) { $readToken = [Environment]::GetEnvironmentVariable('GITLAB_AXIOMA_API_TOKEN', 'User') }
    if ([string]::IsNullOrWhiteSpace($readToken)) { throw 'GITLAB_AXIOMA_API_TOKEN is required for Axioma MR API calls.' }
} else {
    $readToken = $env:GITLAB_TOKEN
    if ([string]::IsNullOrWhiteSpace($readToken)) { $readToken = [Environment]::GetEnvironmentVariable('GITLAB_TOKEN', 'User') }
    if ([string]::IsNullOrWhiteSpace($readToken)) { throw 'GITLAB_TOKEN with read_api scope is required to verify the MR head.' }
}
$readHeaders = @{ 'PRIVATE-TOKEN' = $readToken }

function Invoke-AflReviewApi {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][ValidateSet('Get','Post')][string]$Method,
        [AllowNull()][hashtable]$Body,
        [switch]$SkipCertificateCheck
    )
    $parameters = @{ Uri = $Uri; Headers = $Headers; Method = $Method; TimeoutSec = 60 }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.Body = $Body
        $parameters.ContentType = 'application/x-www-form-urlencoded'
    }
    if ($SkipCertificateCheck) { $parameters.SkipCertificateCheck = $true }
    try {
        Invoke-RestMethod @parameters
    }
    catch {
        $caughtError = $_.Exception
        $statusCode = $null
        $responseBody = ''
        try {
            $response = $caughtError.Response
            if ($response -is [System.Net.Http.HttpResponseMessage]) {
                $statusCode = [int]$response.StatusCode
                $responseBody = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
            elseif ($response) {
                $statusCode = [int]$response.StatusCode
                $reader = [IO.StreamReader]::new($response.GetResponseStream())
                try { $responseBody = $reader.ReadToEnd() } finally { $reader.Dispose() }
            }
        }
        catch { }
        $statusText = if ($statusCode) { "HTTP $statusCode" } else { 'HTTP request failed' }
        if ($responseBody.Length -gt 1200) { $responseBody = $responseBody.Substring(0, 1200) }
        throw "GitLab $Method $statusText for $Uri. $($caughtError.Message) $responseBody"
    }
}

function Get-AnnotationMarker {
    param($Note)
    $stable = "$($export.mergeRequest.headSha)|$($Note.rule)|$($Note.file)|$($Note.line)|$($Note.body)"
    $bytes = [Text.Encoding]::UTF8.GetBytes($stable)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).Substring(0, 20).ToLowerInvariant()
    return "<!-- afl-review:$hash -->"
}

function Get-MergeRequestFileLink {
    param([Parameter(Mandatory = $true)][string]$FilePath)

    # GitLab's Changes view identifies each file with the SHA-1 of its path.
    # The anchor opens that file within this merge request's diff.
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try {
        $pathBytes = [Text.Encoding]::UTF8.GetBytes($FilePath.Replace('\', '/'))
        $fileHash = ([BitConverter]::ToString($sha1.ComputeHash($pathBytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha1.Dispose()
    }

    $mrWebUrl = $mrUri.GetLeftPart([UriPartial]::Path).TrimEnd('/')
    return "$mrWebUrl/diffs#diff-content-$fileHash"
}

function ConvertTo-MarkdownLabel {
    param([Parameter(Mandatory = $true)][string]$Value)
    return ($Value -replace '\\', '\\\\' -replace '\[', '\[' -replace '\]', '\]')
}

Write-Host "Annotation upload preview for MR !$($export.mergeRequest.iid)"
Write-Host "Current export HEAD: $($export.mergeRequest.headSha)"
Write-Host "Analysis status: BSL LS=$($export.analysis.bslLs), EDT=$($export.analysis.edt)"
for ($i = 0; $i -lt $notes.Count; $i++) {
    $note = $notes[$i]
    $kind = if ($note.type -eq 'diff_note') { 'inline diff discussion' } else { 'general MR discussion' }
    $eligibility = 'к публикации'
    $location = if ($note.type -eq 'diff_note') {
        $positionLine = if ($note.position.PSObject.Properties.Name -contains 'old_line') { "$($note.position.old_line) → $($note.position.new_line)" } else { [string]$note.position.new_line }
        "$($note.file):$positionLine"
    }
    elseif ($note.file -and $note.line) { "$($note.file):$($note.line)" }
    else { 'МР целиком' }
    Write-Host ("[{0}] {1}; {2}; {3}; {4}" -f ($i + 1), $kind, $note.rule, $location, $eligibility)
    if ($note.file) {
        $fileLink = Get-MergeRequestFileLink -FilePath ([string]$note.file)
        Write-Host "Файл в diff: $fileLink"
    }
    Write-Host ([string]$note.body)
}
Write-Host "Eligible annotations: $($notes.Count); skipped for rule review: $blockedCount."
if ($blockedCount -gt 0) {
    Write-Warning "$blockedCount finding(s) were excluded because EDT and Sonar rule thresholds differ."
}
if (-not $Apply) {
    Write-Host 'Dry run only. No GitLab write request was made.'
    return
}
if ($isAxioma) {
    $writeToken = $env:GITLAB_AXIOMA_API_TOKEN
    if ([string]::IsNullOrWhiteSpace($writeToken)) { $writeToken = [Environment]::GetEnvironmentVariable('GITLAB_AXIOMA_API_TOKEN', 'User') }
    if ([string]::IsNullOrWhiteSpace($writeToken)) { throw 'Apply requires GITLAB_AXIOMA_API_TOKEN with api scope to create Axioma MR discussions.' }
} else {
    $writeToken = $env:GITLAB_WRITE_TOKEN
    if ([string]::IsNullOrWhiteSpace($writeToken)) { throw 'Apply requires a separate GITLAB_WRITE_TOKEN with permission to create MR discussions.' }
}
$currentMr = Invoke-AflReviewApi -Uri $mrApi -Headers $readHeaders -Method Get -SkipCertificateCheck:$isAxioma
if ([string]$currentMr.diff_refs.head_sha -ne [string]$export.mergeRequest.headSha) {
    throw 'MR HEAD has changed since analysis. Regenerate the review and annotation export before uploading.'
}
if ([string]$currentMr.diff_refs.base_sha -ne [string]$export.mergeRequest.baseSha -or
    [string]$currentMr.diff_refs.start_sha -ne [string]$export.mergeRequest.startSha) {
    throw 'MR diff version has changed since analysis. Regenerate the review and annotation export before uploading.'
}
if (-not $ConfirmUpload) {
    $confirmation = Read-Host "This will create $($notes.Count) eligible GitLab discussion(s) on MR !$($export.mergeRequest.iid); skip $blockedCount requiring review. Type UPLOAD $($export.mergeRequest.iid)"
    if ($confirmation -cne "UPLOAD $($export.mergeRequest.iid)") { throw 'Upload cancelled; no GitLab writes were made.' }
}

$writeHeaders = @{ 'PRIVATE-TOKEN' = $writeToken }
$discussionsUri = "$mrApi/discussions"
$existing = @(Invoke-AflReviewApi -Uri "${discussionsUri}?per_page=100" -Headers $readHeaders -Method Get -SkipCertificateCheck:$isAxioma)
$existingBodies = @($existing | ForEach-Object { $_.notes | ForEach-Object { [string]$_.body } })
foreach ($note in $notes) {
    $marker = Get-AnnotationMarker -Note $note
    if (@($existingBodies | Where-Object { $_.Contains($marker) }).Count -gt 0) {
        Write-Host "Skipped duplicate annotation $marker"
        continue
    }
    $body = [string]$note.body
    if (-not [string]::IsNullOrWhiteSpace([string]$note.file)) {
        $fileLabel = ConvertTo-MarkdownLabel -Value ([string]$note.file)
        $fileLink = Get-MergeRequestFileLink -FilePath ([string]$note.file)
        $lineSuffix = if ($note.line) { ":$($note.line)" } else { '' }
        $body += "`n`n[Файл в diff MR: ``$fileLabel$lineSuffix``]($fileLink)"
    }
    $body += "`n`n$marker"
    $form = @{ body = $body }
    if ($note.type -eq 'diff_note') {
    foreach ($name in @('position_type','base_sha','start_sha','head_sha','old_path','new_path')) {
        $value = $note.position.$name
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { throw "Diff note is missing position.$name" }
        $form["position[$name]"] = [string]$value
    }
    if ($note.position.PSObject.Properties.Name -contains 'new_line') {
        $form['position[new_line]'] = [string]$note.position.new_line
    }
    if ($note.position.PSObject.Properties.Name -contains 'old_line') {
        $form['position[old_line]'] = [string]$note.position.old_line
    }
    if (-not $form.ContainsKey('position[new_line]') -and -not $form.ContainsKey('position[old_line]')) {
        throw 'Diff note must include position.new_line or position.old_line.'
    }
    }
    $created = Invoke-AflReviewApi -Uri $discussionsUri -Headers $writeHeaders -Method Post -Body $form -SkipCertificateCheck:$isAxioma
    $kind = if ($note.type -eq 'diff_note') { 'inline diff discussion' } else { 'general MR discussion' }
    Write-Host "Created $kind $($created.id)"
}
