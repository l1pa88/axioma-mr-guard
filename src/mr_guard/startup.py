from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import threading
import urllib.request
from PySide6.QtCore import QObject, Property, Signal, Slot

from .config import ServiceConfig, get_project_token, load_config
from .yandex_tracker import YandexTrackerClient, tracker_error_hint

BSL_VERSION = "1.1.0-rc.9"
BSL_SHA256 = "9d93da9964cc2e17eb1c790512666e1684ba12a396f1aac6b7fc3ec7ec25f227"
BSL_URL = f"https://github.com/1c-syntax/bsl-language-server/releases/download/v{BSL_VERSION}/bsl-language-server-{BSL_VERSION}-exec.jar"
SECRET_NAMES = {"GITLAB_AXIOMA_API_TOKEN", "GITLAB_TOKEN", "SONARQUBE_API_TOKEN", "YANDEX_TRACKER_TOKEN"}


class StartupEnvironment(QObject):
    changed = Signal()
    checked = Signal()

    def __init__(self, app_dir: Path, config_path: Path) -> None:
        super().__init__()
        self.app_dir = app_dir
        self.config_path = config_path
        self._checking = False
        self._repair_running = False
        self._repair_log = ""
        self._repair_step = ""
        self._summary = "Проверяю окружение…"
        self._details = ""
        self._tracker_check = ""
        self._missing_secrets: list[str] = []
        self._missing_settings: list[dict[str, str]] = []
        self._issues: list[str] = []
        self._repair_available = self._runtime_installer_path() is not None
        self._sync_user_environment()
        self._configure_detected_defaults([])
        self._prepend_local_runtime_path()

    @Property(bool, notify=changed)
    def checking(self) -> bool:
        return self._checking

    @Property(bool, notify=changed)
    def repairRunning(self) -> bool:
        return self._repair_running

    @Property(str, notify=changed)
    def repairLog(self) -> str:
        return self._repair_log

    @Property(str, notify=changed)
    def repairStep(self) -> str:
        return self._repair_step

    @Property(bool, notify=changed)
    def hasIssues(self) -> bool:
        return bool(self._issues)

    @Property(bool, notify=changed)
    def repairAvailable(self) -> bool:
        return self._repair_available

    @Property(str, notify=changed)
    def summary(self) -> str:
        return self._summary

    @Property(str, notify=changed)
    def details(self) -> str:
        return self._details

    @Property(str, notify=changed)
    def trackerCheck(self) -> str:
        return self._tracker_check

    @Property("QVariantList", notify=changed)
    def missingSecrets(self) -> list[str]:
        return list(self._missing_secrets)

    @Property("QVariantList", notify=changed)
    def missingSettings(self) -> list[dict[str, str]]:
        return list(self._missing_settings)

    @Slot()
    def checkNow(self) -> None:
        if self._checking or self._repair_running:
            return
        self._checking = True
        self._summary = "Проверяю Python, Git, PowerShell, Java, раннер и настройки…"
        self._tracker_check = "Проверяю доступ к Yandex Tracker…"
        self.changed.emit()
        threading.Thread(target=self._check_worker_safe, daemon=True, name="mr-guard-startup-check").start()

    @Slot()
    def repair(self) -> None:
        if self._repair_running:
            return
        self._repair_running = True
        self._repair_log = ""
        self._repair_step = "Подготовка локального установщика…"
        self._summary = "Устанавливаю отсутствующие зависимости…"
        self.changed.emit()
        threading.Thread(target=self._repair_worker, daemon=True, name="mr-guard-environment-repair").start()

    @Slot(str, str)
    def saveSecret(self, name: str, value: str) -> None:
        name = name.strip()
        if name not in SECRET_NAMES or name not in self._missing_secrets:
            self._set_status("Для этой переменной нельзя сохранить секрет через окно настройки.")
            return
        if not value.strip():
            self._set_status(f"Введите значение {name}; секрет не записан.")
            return
        try:
            self._set_user_environment(name, value.strip())
        except OSError as error:
            self._set_status(f"Не удалось сохранить {name} в переменные текущего пользователя: {error}")
            return
        self._missing_secrets = [item for item in self._missing_secrets if item != name]
        self._set_status(f"{name} сохранён в переменных текущего пользователя. Значение не показывается и не записывается в конфигурацию.")
        self.checkNow()

    @Slot(str, str)
    def saveSetting(self, name: str, value: str) -> None:
        allowed = {"AXIOMA_MR_PROJECT_ROOT", "AXIOMA_EDT_MCP_ENDPOINT", "AXIOMA_EDT_PROJECT_NAME", "AXIOMA_MR_OUTPUT_ROOT"}
        if name not in allowed:
            self._set_status("Эту настройку нельзя изменить из стартового окна.")
            return
        if not value.strip():
            self._set_status(f"Укажите значение {name}.")
            return
        normalized = value.strip().strip('"')
        if name == "AXIOMA_MR_PROJECT_ROOT":
            project = Path(os.path.expandvars(normalized)).expanduser()
            if project.name.lower() == ".git":
                project = project.parent
            if not project.is_dir() or not self._is_git_checkout(project):
                self._set_status("Укажите папку проекта, открытого в EDT. Для вложенного проекта выберите его подпапку, а не корень монорепозитория.")
                return
            normalized = str(project.resolve())
        if name == "AXIOMA_EDT_MCP_ENDPOINT":
            normalized = normalized.rstrip("/")
            if not normalized.endswith("/mcp"):
                self._set_status("Адрес EDT Companion должен оканчиваться на /mcp.")
                return
        try:
            self._set_user_environment(name, normalized)
            if name == "AXIOMA_EDT_MCP_ENDPOINT":
                self._set_user_environment("AXIOMA_EDT_MCP_HEALTH_URL", normalized.removesuffix("/mcp") + "/health")
        except OSError as error:
            self._set_status(f"Не удалось сохранить настройку: {error}")
            return
        self.checkNow()

    @staticmethod
    def _is_git_checkout(project: Path) -> bool:
        try:
            result = subprocess.run(
                ["git", "-C", str(project), "rev-parse", "--show-toplevel"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0,
            )
        except (OSError, subprocess.TimeoutExpired):
            result = None
        if result is not None and result.returncode == 0:
            return True
        current = project.resolve()
        while True:
            if (current / ".git").exists():
                return True
            if current.parent == current:
                return False
            current = current.parent

    def _check_worker_safe(self) -> None:
        try:
            self._check_worker()
        except Exception as error:
            self._checking = False
            self._issues = [f"Проверка окружения завершилась ошибкой: {type(error).__name__}: {error}"]
            self._summary = "Проверка окружения не завершилась"
            self._details = self._issues[0]
            self._tracker_check = "Проверка доступа не завершилась."
            self.changed.emit()
            self.checked.emit()

    def _check_worker(self) -> None:
        self._sync_user_environment()
        self._create_config_if_missing()
        issues: list[str] = []
        missing_secrets: list[str] = []
        missing_settings: list[dict[str, str]] = []
        self._configure_detected_defaults(issues)
        config: ServiceConfig | None = None
        try:
            config = load_config(self.config_path)
        except Exception as error:
            issues.append(f"Конфигурация: {type(error).__name__}: {error}. Откройте config.toml и исправьте настройки.")

        if config:
            for project in config.projects:
                try:
                    get_project_token(project)
                except RuntimeError:
                    missing_secrets.append(project.token_env)
                    issues.append(f"Не задан токен GitLab для проекта «{project.name}»: {project.token_env}.")
            if config.linked_gitlab:
                try:
                    get_project_token(config.linked_gitlab)
                except RuntimeError:
                    missing_secrets.append(config.linked_gitlab.token_env)
                    issues.append(f"Не задан токен связанного GitLab: {config.linked_gitlab.token_env}.")
            checks = config.checks_enabled or {}
            if (checks.get("sonar_gate") or checks.get("sonar_issues")) and not self._has_user_value("SONARQUBE_API_TOKEN"):
                missing_secrets.append("SONARQUBE_API_TOKEN")
                issues.append("Включены проверки SonarQube, но SONARQUBE_API_TOKEN не задан.")
        tracker = config.tracker if config else None
        tracker_check = "Интеграция не настроена. Для работы со статусом 7 заполните вкладки «Yandex Tracker» и «Токены»."
        if tracker:
            missing = []
            if not os.environ.get(tracker.token_env, "").strip():
                missing.append(f"OAuth-токен {tracker.token_env} во вкладке «Токены»")
                if tracker.token_env in SECRET_NAMES:
                    missing_secrets.append(tracker.token_env)
            if not tracker.organization_id.strip():
                missing.append("ID организации во вкладке «Yandex Tracker»")
            if missing:
                tracker_check = f"Укажите {', '.join(missing)}."
            else:
                try:
                    YandexTrackerClient(tracker, timeout_seconds=5).check_access()
                except Exception as error:
                    tracker_check = f"{error}. {tracker_error_hint(error, tracker.token_env)}"
                else:
                    tracker_check = "Доступ к API подтверждён. Права на изменение задач проверяются при выполнении команды."
        elif config is None:
            tracker_check = "Сначала исправьте конфигурацию приложения."

        for label, executable in (("Git для обновлений", self._find_git()), ("PowerShell 7 для ревью", self._find_pwsh()), ("Java 21+ для BSL LS", self._find_java21())):
            if not executable:
                issues.append(f"Не найдена зависимость: {label}.")
        jar = self._find_bsl_jar()
        if not jar:
            issues.append("Не найден BSL Language Server JAR 1.1.0-rc.9.")
        runner = self._runner_script()
        if not runner:
            issues.append("Не найден review-mr-axioma.ps1 в приложении или AXIOMA_MR_REVIEW_SCRIPT.")
        elif not (self.app_dir / "runner" / "bsl-language-server.json").is_file():
            issues.append("В приложении не найден встроенный профиль BSL LS: runner/bsl-language-server.json.")

        project_path = os.environ.get("AXIOMA_MR_PROJECT_ROOT", "").strip()
        project = Path(os.path.expandvars(project_path)).expanduser() if project_path else self._default_project()
        if project and project.name.lower() == ".git":
            project = project.parent
        if project and project.is_dir() and self._is_git_checkout(project):
            normalized_project = str(project.resolve())
            if not project_path:
                self._persist_default("AXIOMA_MR_PROJECT_ROOT", str(project.resolve()))
            elif normalized_project != str(Path(os.path.expandvars(project_path)).expanduser().resolve()):
                self._set_user_environment("AXIOMA_MR_PROJECT_ROOT", normalized_project)
                project_path = normalized_project
        else:
            missing_settings.append({"name": "AXIOMA_MR_PROJECT_ROOT", "value": "", "hint": "Папка самого проекта, открытого в EDT. Если он вложен в монорепозиторий, выберите его подпапку (например, <репозиторий>/src/<проект>), а не корень репозитория."})
            issues.append("Не настроен путь AXIOMA_MR_PROJECT_ROOT. BSL LS сможет запуститься, но EDT-ревью не будет готово.")

        endpoint = os.environ.get("AXIOMA_EDT_MCP_ENDPOINT", "http://127.0.0.1:6868/mcp").strip()
        health_url = os.environ.get("AXIOMA_EDT_MCP_HEALTH_URL", endpoint.removesuffix("/mcp") + "/health")
        self._persist_default("AXIOMA_EDT_MCP_ENDPOINT", endpoint)
        self._persist_default("AXIOMA_EDT_MCP_HEALTH_URL", health_url)
        edt_project_name = os.environ.get("AXIOMA_EDT_PROJECT_NAME", "").strip()
        self._persist_default("AXIOMA_MR_OUTPUT_ROOT", str(Path.home() / "Documents" / "AFL-MR-Reviews"))
        edt_ready, edt_detail = self._check_edt(health_url, edt_project_name) if edt_project_name else (False, "Не задано имя проекта EDT")
        if not edt_ready:
            issues.append(f"EDT Companion не готов: {edt_detail}. Проверьте запуск 1C:EDT, плагин и workspace.")
            missing_settings.extend((
                {"name": "AXIOMA_EDT_MCP_ENDPOINT", "value": endpoint, "hint": "URL локального EDT Companion вида http://127.0.0.1:6868/mcp."},
                {"name": "AXIOMA_EDT_PROJECT_NAME", "value": edt_project_name, "hint": "Имя проекта, открытого в workspace EDT."},
            ))

        output_root = Path(os.path.expandvars(os.environ.get("AXIOMA_MR_OUTPUT_ROOT", str(Path.home() / "Documents" / "AFL-MR-Reviews")))).expanduser()
        try:
            output_root.mkdir(parents=True, exist_ok=True)
            probe = output_root / ".mr-guard-write-check"
            probe.touch(exist_ok=True)
            probe.unlink(missing_ok=True)
        except OSError as error:
            issues.append(f"Папка отчётов недоступна для записи ({output_root}): {error}.")
            missing_settings.append({"name": "AXIOMA_MR_OUTPUT_ROOT", "value": str(output_root), "hint": "Укажите доступную для записи папку отчётов."})

        if config and not self.config_path.is_file():
            issues.append("Не удалось создать config.toml.")
        self._missing_secrets = list(dict.fromkeys(missing_secrets))
        self._missing_settings = missing_settings
        self._issues = issues
        self._tracker_check = tracker_check
        self._repair_available = self._runtime_installer_path() is not None
        self._checking = False
        self._summary = "Окружение готово" if not issues else f"Нужно настроить: {len(issues)} пункт(а/ов)"
        self._details = "\n".join(f"• {item}" for item in issues) if issues else "Все обязательные зависимости и настройки найдены."
        self.changed.emit()
        self.checked.emit()

    def _repair_worker(self) -> None:
        errors: list[str] = []
        try:
            runtime_installer = self._runtime_installer_path()
            if runtime_installer is None:
                errors.append("В дистрибутиве не найден локальный установщик runtime. Запустите установщик MR Guard повторно.")
            else:
                powershell = self._find_pwsh() or shutil.which("powershell.exe") or shutil.which("powershell")
                if not powershell:
                    errors.append("Не найден Windows PowerShell для восстановления runtime.")
                else:
                    self._set_status("Восстанавливаю локальные Python, Qt, Git, PowerShell, Java и BSL LS…")
                    process = subprocess.Popen(
                        [powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(runtime_installer), "-Root", str(self.app_dir)],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        text=True, encoding="utf-8", errors="replace", bufsize=1,
                        env=self._runtime_environment(),
                        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0,
                    )
                    timed_out = threading.Event()

                    def stop_after_timeout() -> None:
                        timed_out.set()
                        if process.poll() is None:
                            try:
                                process.kill()
                            except OSError:
                                pass

                    timeout_timer = threading.Timer(1800, stop_after_timeout)
                    timeout_timer.daemon = True
                    timeout_timer.start()
                    try:
                        if process.stdout is not None:
                            for line in process.stdout:
                                self._append_repair_line(line)
                    finally:
                        timeout_timer.cancel()
                    return_code = process.wait()
                    if timed_out.is_set():
                        errors.append("Восстановление остановлено по тайм-ауту (30 минут). Последние сообщения установки показаны выше.")
                    elif return_code:
                        errors.append(f"Восстановление локального runtime завершилось с кодом {return_code}.")
            jar = self._find_bsl_jar()
            if not jar:
                errors.append("BSL Language Server не восстановлен.")
            self._sync_user_environment()
            self._configure_detected_defaults(errors)
        except Exception as error:
            errors.append(f"Автоматическая настройка не завершена: {type(error).__name__}: {error}")
        finally:
            self._repair_running = False
            if errors:
                self._set_status("Некоторые компоненты не установлены автоматически:\n" + "\n".join(errors))
            self.changed.emit()
            self.checkNow()

    def _configure_detected_defaults(self, issues: list[str]) -> None:
        runtime = self.app_dir / "tools"
        git = runtime / "git" / "cmd" / "git.exe"
        if git.is_file():
            os.environ.setdefault("AXIOMA_MR_GIT_PATH", str(git))
        pwsh = self._find_pwsh()
        if pwsh:
            os.environ.setdefault("AXIOMA_MR_POWERSHELL", pwsh)
        java = self._find_java21()
        if java:
            os.environ.setdefault("AXIOMA_MR_JAVA_PATH", java)
        jar = self._find_bsl_jar()
        if jar:
            os.environ.setdefault("AXIOMA_MR_BSL_JAR", str(jar))

    def _prepend_local_runtime_path(self) -> None:
        tools = self.app_dir / "tools"
        java_bins = [path.parent for path in tools.glob("java/**/bin/java.exe")]
        candidates = [
            tools / "git" / "cmd",
            tools / "powershell",
            *java_bins,
            self.app_dir / "venv" / "Scripts",
        ]
        additions = [str(path) for path in candidates if path.is_dir()]
        current = os.environ.get("PATH", "")
        existing = {part.casefold().rstrip("\\/") for part in current.split(os.pathsep) if part}
        additions = [path for path in additions if path.casefold().rstrip("\\/") not in existing]
        if additions:
            os.environ["PATH"] = os.pathsep.join([*additions, current])

    def _runtime_installer_path(self) -> Path | None:
        candidates = (
            self.app_dir / "Install-LocalRuntime.ps1",
            self.app_dir / "installer" / "Install-LocalRuntime.ps1",
        )
        return next((path for path in candidates if path.is_file()), None)

    def _append_repair_line(self, value: str) -> None:
        line = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", value).replace("\r", "").strip()
        if not line:
            return
        self._repair_step = line[:240]
        self._repair_log = (self._repair_log + line + "\n")[-24000:]
        self.changed.emit()
        runner = self._runner_script()
        if runner:
            os.environ.setdefault("AXIOMA_MR_REVIEW_SCRIPT", str(runner))
        annotation_script = self.app_dir / "runner" / "upload-mr-annotations.ps1"
        if annotation_script.is_file():
            os.environ.setdefault("AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT", str(annotation_script))

    def _create_config_if_missing(self) -> None:
        if self.config_path.exists():
            return
        template = self.app_dir / "config.example.toml"
        if not template.is_file():
            return
        self.config_path.parent.mkdir(parents=True, exist_ok=True)
        text = template.read_text(encoding="utf-8")
        db_path = (self.app_dir / "data" / "mr_guard.sqlite3").as_posix()
        text = text.replace('database_path = "./data/mr_guard.sqlite3"', f'database_path = "{db_path}"')
        self.config_path.write_text(text, encoding="utf-8")

    def _sync_user_environment(self) -> None:
        if os.name != "nt":
            return
        try:
            import winreg

            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                index = 0
                while True:
                    try:
                        name, value, _kind = winreg.EnumValue(key, index)
                    except OSError:
                        break
                    index += 1
                    if not isinstance(value, str) or not value:
                        continue
                    expanded = os.path.expandvars(value)
                    if name.casefold() == "path":
                        current = os.environ.get("PATH", "")
                        existing = {part.casefold().rstrip("\\/") for part in current.split(os.pathsep) if part}
                        additions = [part for part in expanded.split(os.pathsep) if part and part.casefold().rstrip("\\/") not in existing]
                        if additions:
                            os.environ["PATH"] = os.pathsep.join([*additions, current])
                    elif not os.environ.get(name):
                        os.environ[name] = expanded
        except OSError:
            return

    @staticmethod
    def _has_user_value(name: str) -> bool:
        if os.environ.get(name, "").strip():
            return True
        if os.name == "nt":
            try:
                import winreg

                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                    value, _kind = winreg.QueryValueEx(key, name)
                return isinstance(value, str) and bool(value.strip())
            except OSError:
                return False
        return False

    @staticmethod
    def _set_user_environment(name: str, value: str) -> None:
        os.environ[name] = value
        if os.name != "nt" or os.environ.get("AXIOMA_MR_GUARD_TEST_MODE") == "1":
            return
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_SET_VALUE) as key:
            winreg.SetValueEx(key, name, 0, winreg.REG_EXPAND_SZ if "%" in value else winreg.REG_SZ, value)

    def _persist_default(self, name: str, value: str) -> None:
        if os.environ.get(name, "").strip():
            return
        if os.environ.get("AXIOMA_MR_GUARD_TEST_MODE") == "1":
            os.environ[name] = value
            return
        self._set_user_environment(name, value)

    def _runtime_environment(self) -> dict[str, str]:
        env = os.environ.copy()
        tools = self.app_dir / "tools"
        java_bins = [str(path.parent) for path in tools.glob("java/**/bin/java.exe")]
        additions = [
            str(tools / "git" / "cmd"), str(tools / "powershell"),
            *java_bins, str(self.app_dir / "venv" / "Scripts"),
        ]
        env["PATH"] = os.pathsep.join([item for item in additions if Path(item).is_dir()] + [env.get("PATH", "")])
        env["AXIOMA_MR_GUARD_TEST_MODE"] = "1" if os.environ.get("AXIOMA_MR_GUARD_TEST_MODE") == "1" else "0"
        return env

    def _find_pwsh(self) -> str | None:
        local = self.app_dir / "tools" / "powershell" / "pwsh.exe"
        if self._runtime_installer_path() is not None:
            return str(local) if local.is_file() else None
        candidates = [os.environ.get("AXIOMA_MR_POWERSHELL", "").strip(), shutil.which("pwsh") or ""]
        candidates.extend((
            str(Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "PowerShell/7/pwsh.exe"),
            str(Path(os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData/Local"))) / "Programs/PowerShell/7/pwsh.exe"),
        ))
        return next((candidate for candidate in candidates if candidate and Path(candidate).is_file()), None)

    def _find_java21(self) -> str | None:
        local_java = [str(path) for path in (self.app_dir / "tools" / "java").glob("**/bin/java.exe")]
        if self._runtime_installer_path() is not None:
            candidates = local_java
        else:
            candidates = [*local_java, os.environ.get("AXIOMA_MR_JAVA_PATH", "").strip(), shutil.which("java") or ""]
            java_home = os.environ.get("JAVA_HOME", "").strip()
            if java_home:
                candidates.append(str(Path(java_home) / "bin" / "java.exe"))
            candidates.extend(str(path) for root in (
                Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Microsoft",
                Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Eclipse Adoptium",
            ) for path in root.glob("jdk-21*/bin/java.exe"))
        for candidate in dict.fromkeys(item for item in candidates if item):
            if not Path(candidate).is_file():
                continue
            try:
                probe = subprocess.run(
                    [candidate, "-version"], capture_output=True, text=True, timeout=8, check=False,
                    creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0,
                )
            except (OSError, subprocess.TimeoutExpired):
                continue
            match = re.search(r'version\s+"(?P<major>\d+)', probe.stdout + probe.stderr)
            if match and int(match.group("major")) >= 21:
                return candidate
        return None

    def _find_git(self) -> str | None:
        local = self.app_dir / "tools" / "git" / "cmd" / "git.exe"
        if self._runtime_installer_path() is not None:
            return str(local) if local.is_file() else None
        return os.environ.get("AXIOMA_MR_GIT_PATH", "").strip() or shutil.which("git")

    def _find_bsl_jar(self) -> Path | None:
        local_jar = str(self.app_dir / "dependencies" / f"bsl-language-server-{BSL_VERSION}-exec.jar")
        if self._runtime_installer_path() is not None:
            paths = [local_jar]
        else:
            paths = [local_jar, os.environ.get("AXIOMA_MR_BSL_JAR", "").strip(), str(Path.home() / "AppData/Roaming/Code/User/globalStorage/1c-syntax.language-1c-bsl" / f"bsl-language-server/v{BSL_VERSION}/bsl-language-server/app/bsl-language-server-{BSL_VERSION}-exec.jar")]
        for value in paths:
            if not value:
                continue
            path = Path(os.path.expandvars(value)).expanduser()
            if not path.is_file():
                continue
            if path.stat().st_size < 1_000_000:
                continue
            try:
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
            except OSError:
                continue
            if digest.lower() == BSL_SHA256:
                return path
        return None

    def _runner_script(self) -> Path | None:
        local_runner = str(self.app_dir / "runner" / "review-mr-axioma.ps1")
        if self._runtime_installer_path() is not None:
            values = [local_runner]
        else:
            values = [local_runner, os.environ.get("AXIOMA_MR_REVIEW_SCRIPT", "").strip(), str(Path.home() / "Scripts" / "review-mr-axioma.ps1")]
        return next((Path(os.path.expandvars(value)).expanduser() for value in values if value and Path(os.path.expandvars(value)).expanduser().is_file()), None)

    @staticmethod
    def _default_project() -> Path | None:
        candidates = [os.environ.get("AXIOMA_MR_PROJECT_ROOT", "").strip()]
        for value in candidates:
            if not value:
                continue
            path = Path(os.path.expandvars(value)).expanduser()
            if path.is_dir() and StartupEnvironment._is_git_checkout(path):
                return path
        return None

    def _install_bsl_jar(self) -> None:
        target = self.app_dir / "dependencies" / f"bsl-language-server-{BSL_VERSION}-exec.jar"
        target.parent.mkdir(parents=True, exist_ok=True)
        temporary = target.with_suffix(target.suffix + ".download")
        try:
            request = urllib.request.Request(BSL_URL, headers={"User-Agent": "AxiomaMRGuard"})
            digest = hashlib.sha256()
            with urllib.request.urlopen(request, timeout=60) as response, temporary.open("wb") as stream:
                while chunk := response.read(1024 * 1024):
                    stream.write(chunk)
                    digest.update(chunk)
            if digest.hexdigest().lower() != BSL_SHA256:
                raise RuntimeError("SHA-256 не совпал с опубликованным релизом; скачанный файл удалён.")
            os.replace(temporary, target)
        finally:
            temporary.unlink(missing_ok=True)

    def _check_edt(self, health_url: str, project_name: str) -> tuple[bool, str]:
        try:
            request = urllib.request.Request(health_url, headers={"User-Agent": "AxiomaMRGuard"})
            with urllib.request.urlopen(request, timeout=3) as response:
                import json

                health = json.loads(response.read().decode("utf-8"))
            if health.get("status") != "ok":
                return False, "EDT MCP вернул состояние, отличное от ok"
            projects = health.get("projects") or []
            if project_name not in projects:
                return False, f"проект {project_name!r} не загружен в workspace {health.get('workspaceName', '')!r}"
            return True, ""
        except Exception as error:
            return False, str(error)

    def _set_status(self, summary: str) -> None:
        self._summary = summary
        self.changed.emit()
