[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [switch]$KeepUserData
)

$ErrorActionPreference = 'Stop'

$localAppData = [Environment]::GetFolderPath('LocalApplicationData')
$roamingAppData = [Environment]::GetFolderPath('ApplicationData')
if ([string]::IsNullOrWhiteSpace($localAppData) -or [string]::IsNullOrWhiteSpace($roamingAppData)) {
    throw 'Windows не вернул пути профиля пользователя; удаление остановлено.'
}

$installRoot = [IO.Path]::GetFullPath((Join-Path $localAppData 'Programs\AxiomaMRGuard')).TrimEnd('\')
$configRoot = [IO.Path]::GetFullPath((Join-Path $roamingAppData 'AxiomaMRGuard')).TrimEnd('\')
$dataRoot = [IO.Path]::GetFullPath((Join-Path $localAppData 'AxiomaMRGuard')).TrimEnd('\')
$expectedInstallRoot = [IO.Path]::GetFullPath((Join-Path $localAppData 'Programs\AxiomaMRGuard')).TrimEnd('\')

# Keep removal bounded to the app's documented per-user locations. Never accept
# paths from environment variables or from a config file as deletion targets.
if (-not [string]::Equals($installRoot, $expectedInstallRoot, [StringComparison]::OrdinalIgnoreCase) -or
    $installRoot -eq [IO.Path]::GetPathRoot($installRoot).TrimEnd('\')) {
    throw "Небезопасный путь установки; удаление остановлено: $installRoot"
}

Write-Host 'Будут удалены только локальные данные Axioma MR Guard:' -ForegroundColor Cyan
Write-Host "  Программа и встроенные зависимости: $installRoot"
if (-not $KeepUserData) {
    Write-Host "  Конфигурация приложения:            $configRoot"
    Write-Host "  База и локальные журналы:           $dataRoot"
} else {
    Write-Host '  Конфигурация, база и локальные журналы будут сохранены.' -ForegroundColor Yellow
}
Write-Host 'Переменные Windows, токены, внешние Git/Java/PowerShell/Python, EDT/MCP и папка отчётов не изменяются.' -ForegroundColor DarkGray

$ownedProcesses = @()
try {
    $ownedProcesses = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
        $_.ExecutablePath -and $_.ExecutablePath.StartsWith($installRoot + '\', [StringComparison]::OrdinalIgnoreCase)
    })
} catch {
    Write-Host "Не удалось проверить запущенные процессы приложения: $($_.Exception.Message)" -ForegroundColor Yellow
}
if ($ownedProcesses.Count -gt 0) {
    $ids = ($ownedProcesses | ForEach-Object { $_.ProcessId }) -join ', '
    throw "Сначала закройте Axioma MR Guard и его локальные процессы (PID: $ids), затем запустите деинсталлятор повторно. Никакие файлы не удалены."
}

if (-not $PSCmdlet.ShouldProcess('Axioma MR Guard и его изолированные данные', 'Удалить')) { return }

# Do not keep the application directory as the current working directory while
# removing it (Windows does not allow deleting the current directory).
Set-Location -LiteralPath $env:TEMP

$shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Axioma MR Guard.lnk'
if (Test-Path -LiteralPath $shortcutPath -PathType Leaf) {
    try {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcutTarget = [IO.Path]::GetFullPath([string]$shortcut.TargetPath)
        if ($shortcutTarget.StartsWith($installRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $shortcutPath -Force
        }
    } catch {
        Write-Host "Ярлык не удалён: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

$targets = @($installRoot)
if (-not $KeepUserData) { $targets += @($configRoot, $dataRoot) }
foreach ($target in $targets) {
    if (-not (Test-Path -LiteralPath $target)) { continue }
    $resolvedTarget = [IO.Path]::GetFullPath($target).TrimEnd('\')
    if ($resolvedTarget -notin @($installRoot, $configRoot, $dataRoot)) {
        throw "Путь не входит в список изолированных каталогов приложения; пропуск: $resolvedTarget"
    }
    Remove-Item -LiteralPath $resolvedTarget -Recurse -Force
}

Write-Host 'Axioma MR Guard удалён. Внешние зависимости и системные настройки сохранены.' -ForegroundColor Green
