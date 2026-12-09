@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-AxiomaMRGuard.ps1"
if errorlevel 1 (
    echo.
    echo Установка завершилась с ошибкой. Скопируйте текст выше для администратора.
    pause
)
endlocal
