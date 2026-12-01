@echo off
setlocal

cd /d "%~dp0"
set "PYTHONPATH=%~dp0src"

where pyw >nul 2>nul
if not errorlevel 1 (
    start "" pyw -3 -m mr_guard.gui --config "%~dp0config.toml"
    exit /b 0
)

where pythonw >nul 2>nul
if not errorlevel 1 (
    start "" pythonw -m mr_guard.gui --config "%~dp0config.toml"
    exit /b 0
)

echo Не найден pyw.exe или pythonw.exe. Установите Python 3.11+ для Windows.
pause

endlocal
