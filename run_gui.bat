@echo off
chcp 65001 >nul
setlocal

cd /d "%~dp0"
set "PYTHONPATH=%~dp0src"

where py >nul 2>nul
if not errorlevel 1 (
    set "PYTHON_LAUNCHER=py -3"
    goto check_python
)

where python >nul 2>nul
if not errorlevel 1 (
    set "PYTHON_LAUNCHER=python"
    goto check_python
)

echo Не найден Python. Установите Python 3.11+ или запустите installer\Install.bat.
goto failed

:check_python
%PYTHON_LAUNCHER% -c "import sys; raise SystemExit(sys.version_info < (3, 11))"
if errorlevel 1 (
    echo Нужен Python 3.11 или новее.
    goto failed
)

%PYTHON_LAUNCHER% -c "import PySide6.QtQuick" >nul 2>nul
if errorlevel 1 (
    echo Qt Quick / PySide6 отсутствует. Устанавливаю зависимости проекта...
    %PYTHON_LAUNCHER% -m pip install --disable-pip-version-check -e "%~dp0."
    if errorlevel 1 (
        echo Не удалось установить зависимости. Проверьте доступ к PyPI и повторите запуск.
        goto failed
    )
)

where pyw >nul 2>nul
if not errorlevel 1 (
    start "" pyw -3 -m mr_guard.qt_gui --config "%~dp0config.toml"
    goto done
)

where pythonw >nul 2>nul
if not errorlevel 1 (
    start "" pythonw -m mr_guard.qt_gui --config "%~dp0config.toml"
    goto done
)

echo GUI-запускатель Python не найден. Запускаю с консолью для диагностики.
%PYTHON_LAUNCHER% -m mr_guard.qt_gui --config "%~dp0config.toml"
if errorlevel 1 (
    echo.
    echo Axioma MR Guard завершился с ошибкой. См. data\mr_guard.log и текст выше.
    goto failed
)
goto done

:failed
echo.
pause

:done

endlocal
