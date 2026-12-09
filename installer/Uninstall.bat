@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Uninstall-AxiomaMRGuard.ps1"
if errorlevel 1 (
    echo.
    echo Удаление не завершено. Проверьте сообщение выше.
    pause
)
endlocal
