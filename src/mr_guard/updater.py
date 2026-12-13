from __future__ import annotations

import argparse
import ctypes
import json
import logging
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from PySide6.QtCore import QObject, Property, Signal, Slot

LOGGER = logging.getLogger("mr_guard.updater")
DEFAULT_REPOSITORY = "https://github.com/l1pa88/axioma-mr-guard.git"
DEFAULT_BRANCH = "main"


def _remove_update_dir(path: Path) -> None:
    def retry_readonly(remove, name, exc_info) -> None:
        if os.name == "nt" and isinstance(exc_info[1], PermissionError) and Path(name).is_file():
            os.chmod(name, stat.S_IWRITE)
            remove(name)
        else:
            raise exc_info[1]

    try:
        shutil.rmtree(path, onerror=retry_readonly)
    except FileNotFoundError:
        pass
    except OSError:
        LOGGER.warning("Could not clean update directory %s", path, exc_info=True)


class GitUpdater(QObject):
    changed = Signal()
    restartRequested = Signal()

    def __init__(self, install_root: Path, config_path: Path) -> None:
        super().__init__()
        self.install_root = install_root.resolve()
        self.config_path = config_path.resolve()
        self.manifest_path = self.install_root / "build-info.json"
        self._manifest = self._read_manifest()
        self._available = False
        self._checking = False
        self._installing = False
        self._status = self._initial_status()
        self._remote_sha = ""
        self._last_check = 0.0
        self._lock = threading.Lock()

    @Property(bool, notify=changed)
    def updateAvailable(self) -> bool:
        return self._available

    @Property(bool, notify=changed)
    def checking(self) -> bool:
        return self._checking

    @Property(bool, notify=changed)
    def installing(self) -> bool:
        return self._installing

    @Property(bool, notify=changed)
    def buttonEnabled(self) -> bool:
        return bool(self._manifest.get("managed")) and not self._checking and not self._installing

    @Property(str, notify=changed)
    def statusText(self) -> str:
        return self._status

    @Property(str, notify=changed)
    def buttonText(self) -> str:
        if self._installing:
            return "Установка…"
        if self._checking:
            return "Проверяем Git…"
        if self._available:
            latest = self._remote_sha[:8]
            return f"Обновить · {latest}"
        return "Проверить обновления"

    def _read_manifest(self) -> dict[str, object]:
        try:
            data = json.loads(self.manifest_path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
        except (OSError, json.JSONDecodeError):
            pass
        return {}

    def _initial_status(self) -> str:
        if not self._manifest.get("managed"):
            if self._manifest:
                return "Автообновление выключено: сборка не совпадает с опубликованным коммитом Git"
            return "Автообновление недоступно: в сборке нет build-info.json"
        version = str(self._manifest.get("version") or "неизвестна")
        commit = str(self._manifest.get("commit") or "")
        return f"Версия {version} · {commit[:8] if commit else 'нет SHA сборки'} · проверка обновлений…"

    @Slot()
    def checkNow(self) -> None:
        if not self._manifest.get("managed"):
            self._set_state(status="Автообновление доступно только для установленной сборки")
            return
        if self._checking or self._installing:
            return
        self._set_state(checking=True, status=f"Проверяю ветку {self._branch()}…")
        threading.Thread(target=self._check_worker, daemon=True, name="mr-guard-update-check").start()

    @Slot()
    def applyUpdate(self) -> None:
        if not self._available or self._installing or self._checking:
            return
        self._set_state(installing=True, status="Загружаю обновление и готовлю замену…")
        threading.Thread(target=self._prepare_update_worker, daemon=True, name="mr-guard-update-download").start()

    def _repository(self) -> str:
        return os.environ.get("AXIOMA_MR_UPDATE_REPOSITORY", str(self._manifest.get("repository") or DEFAULT_REPOSITORY)).strip()

    def _branch(self) -> str:
        # Builds may be cut from a prerelease branch while installed clients
        # always follow the stable branch. Keep these two branch identities
        # separate in build-info.json.
        return os.environ.get(
            "AXIOMA_MR_UPDATE_BRANCH",
            str(self._manifest.get("update_branch") or DEFAULT_BRANCH),
        ).strip()

    def _git(self, args: list[str], *, timeout: int = 45) -> subprocess.CompletedProcess[str]:
        git = os.environ.get("AXIOMA_MR_GIT_PATH", "").strip() or shutil.which("git")
        local_install = self.install_root / "Install-LocalRuntime.ps1"
        if local_install.is_file():
            git = str(self.install_root / "tools" / "git" / "cmd" / "git.exe")
        if not git:
            raise RuntimeError("Git не найден. Восстановите локальный runtime через установщик MR Guard.")
        if not Path(git).is_file():
            raise RuntimeError("Локальный Git MR Guard отсутствует. Восстановите runtime через установщик MR Guard.")
        env = os.environ.copy()
        env["GIT_TERMINAL_PROMPT"] = "0"
        try:
            return subprocess.run(
                [git, *args], capture_output=True, text=True, encoding="utf-8", errors="replace",
                timeout=timeout, check=False, env=env,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0,
            )
        except subprocess.TimeoutExpired as error:
            raise RuntimeError(f"Git не ответил за {timeout} секунд. Проверьте сеть/VPN и повторите проверку.") from error

    def _check_worker(self) -> None:
        try:
            repository = self._repository()
            branch = self._branch()
            result = self._git(["ls-remote", "--heads", repository, f"refs/heads/{branch}"])
            if result.returncode:
                detail = (result.stderr or result.stdout).strip()
                raise RuntimeError(self._git_failure(detail))
            remote_sha = next((line.split()[0] for line in result.stdout.splitlines() if line.strip()), "")
            if not re.fullmatch(r"[0-9a-fA-F]{40,64}", remote_sha):
                raise RuntimeError(f"В Git не найдена ветка {branch!r} репозитория {repository}.")
            local_sha = str(self._manifest.get("commit") or "")
            dirty = bool(self._manifest.get("dirty"))
            available = dirty or remote_sha.casefold() != local_sha.casefold()
            version = str(self._manifest.get("version") or "неизвестна")
            if available:
                status = f"Доступно обновление · сейчас {version} ({local_sha[:8] or 'неизвестно'}), Git {remote_sha[:8]}"
            else:
                status = f"Установлена последняя версия {version} ({remote_sha[:8]})"
            with self._lock:
                self._remote_sha = remote_sha
                self._last_check = time.monotonic()
            self._set_state(checking=False, available=available, status=status)
        except Exception as error:
            self._set_state(checking=False, status=f"Не удалось проверить обновление: {error}")

    @staticmethod
    def _git_failure(detail: str) -> str:
        lowered = detail.casefold()
        if "authentication" in lowered or "permission denied" in lowered or "repository not found" in lowered:
            return "GitHub не дал доступ к репозиторию. Проверьте доступ Git Credential Manager к репозиторию Axioma MR Guard и повторите попытку."
        if "could not resolve" in lowered or "connection" in lowered or "timed out" in lowered or "network" in lowered:
            return "Не удалось подключиться к GitHub. Проверьте интернет/VPN, прокси и повторите попытку."
        return f"Git не смог прочитать ветку обновлений. Проверьте адрес репозитория и доступ к нему.\n{detail or 'Git не вернул подробностей.'}"

    def _prepare_update_worker(self) -> None:
        stage: Path | None = None
        try:
            repository = self._repository()
            branch = self._branch()
            parent = self.install_root.parent
            stage = Path(tempfile.mkdtemp(prefix=".axioma-mr-update-", dir=parent))
            self._set_state(status=f"Клонирую {branch} из Git…")
            clone = self._git(["clone", "--depth", "1", "--branch", branch, repository, str(stage)], timeout=600)
            if clone.returncode:
                detail = (clone.stderr or clone.stdout).strip()
                raise RuntimeError(self._git_failure(detail))
            stage_repo = stage
            source_package = stage_repo / "src" / "mr_guard"
            source_runner = stage_repo / "runner"
            if not (source_package / "qt_gui.py").is_file() or not (source_package / "qml" / "main.qml").is_file():
                raise RuntimeError("В выбранной Git-ветке нет Qt Quick приложения. Обновление не применено.")
            if not (source_runner / "review-mr-axioma.ps1").is_file():
                raise RuntimeError("В выбранной Git-ветке не найден runner/review-mr-axioma.ps1. Обновление не применено.")
            if not (source_runner / "bsl-language-server.json").is_file():
                raise RuntimeError("В выбранной Git-ветке отсутствует встроенный профиль BSL LS runner/bsl-language-server.json. Обновление не применено.")
            revision = self._git(["-C", str(stage_repo), "rev-parse", "HEAD"])
            if revision.returncode:
                raise RuntimeError("Git склонировал ветку, но не смог определить SHA новой сборки.")
            commit = revision.stdout.strip()
            pyproject = (stage_repo / "pyproject.toml").read_text(encoding="utf-8")
            version_match = re.search(r'(?m)^version\s*=\s*"([^"]+)"', pyproject)
            if not version_match:
                raise RuntimeError("В pyproject.toml новой версии не задан номер версии.")
            manifest = {
                "version": version_match.group(1), "commit": commit, "branch": branch,
                "update_branch": branch,
                "repository": repository, "dirty": False, "managed": True,
            }
            (stage_repo / "build-info.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            venv_python = self.install_root / "venv" / "Scripts" / "python.exe"
            if not venv_python.is_file() or not venv_python.with_name("pythonw.exe").is_file():
                raise RuntimeError("Восстановите локальное окружение Python через мастер установки.")
            # Run the helper outside the package it will replace.
            helper_script = stage / "apply-update.py"
            shutil.copyfile(__file__, helper_script)
            helper = [
                str(venv_python), str(helper_script), "--apply", str(stage_repo),
                str(self.install_root), str(os.getpid()), str(self.config_path),
            ]
            env = os.environ.copy()
            env["PYTHONPATH"] = str(self.install_root)
            env["PYTHONIOENCODING"] = "utf-8"
            flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0
            probe = subprocess.run(
                [str(venv_python), "-c", "import PySide6.QtQuick, PySide6.QtQml"],
                cwd=self.install_root, env=env, capture_output=True, timeout=30, creationflags=flags,
            )
            if probe.returncode:
                raise RuntimeError("Qt Quick недоступен. Восстановите локальное окружение приложения.")
            with (parent / "AxiomaMRGuard-update.log").open("a", encoding="utf-8") as log:
                log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} Prepared update to {commit}.\n")
                log.flush()
                subprocess.Popen(helper, cwd=self.install_root, env=env, stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=subprocess.STDOUT, creationflags=flags)
            self._set_state(installing=True, available=False, status=f"Обновление до {version_match.group(1)} подготовлено. Закрываю приложение для замены файлов и перезапуска…")
            self.restartRequested.emit()
        except Exception as error:
            if stage and stage.exists():
                _remove_update_dir(stage)
            self._set_state(installing=False, available=True, status=f"Не удалось подготовить обновление: {error}")

    def _set_state(self, *, status: str | None = None, checking: bool | None = None, installing: bool | None = None, available: bool | None = None) -> None:
        if status is not None:
            self._status = status
        if checking is not None:
            self._checking = checking
        if installing is not None:
            self._installing = installing
        if available is not None:
            self._available = available
        self.changed.emit()


def _wait_for_process(pid: int) -> None:
    if os.name == "nt":
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
        kernel.OpenProcess.restype = ctypes.c_void_p
        kernel.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        kernel.WaitForSingleObject.restype = ctypes.c_uint32
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
        if handle:
            try:
                if kernel.WaitForSingleObject(handle, 30_000) != 0:
                    raise RuntimeError("Прежний процесс приложения не завершился за 30 секунд.")
                return
            finally:
                kernel.CloseHandle(handle)
        if ctypes.get_last_error() == 87:  # ERROR_INVALID_PARAMETER: PID no longer exists
            return
        raise ctypes.WinError(ctypes.get_last_error())
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            return
        time.sleep(0.5)
    raise RuntimeError("Прежний процесс приложения не завершился за 30 секунд.")


def _apply_update(stage: Path, install_root: Path, parent_pid: int, config_path: Path) -> int:
    stage = stage.resolve()
    install_root = install_root.resolve()
    stage_package = stage / "src" / "mr_guard"
    stage_runner = stage / "runner"
    stage_manifest = stage / "build-info.json"
    live_package = install_root / "mr_guard"
    live_runner = install_root / "runner"
    live_manifest = install_root / "build-info.json"
    backup_root = install_root.parent / f".{install_root.name}.backup-{uuid.uuid4().hex}"
    paths = ((live_package, backup_root / "mr_guard"), (live_runner, backup_root / "runner"), (live_manifest, backup_root / "build-info.json"))
    moved_old: list[tuple[Path, Path]] = []
    moved_new: list[tuple[Path, Path]] = []
    log_path = install_root.parent / "AxiomaMRGuard-update.log"
    ready_file = stage / "gui-ready"
    restarted: subprocess.Popen | None = None
    parent_exited = False

    def launch(*extra: str) -> subprocess.Popen:
        pythonw = install_root / "venv" / "Scripts" / "pythonw.exe"
        env = os.environ.copy()
        env["PYTHONPATH"] = str(install_root)
        env["PYTHONIOENCODING"] = "utf-8"
        with log_path.open("a", encoding="utf-8") as stream:
            return subprocess.Popen(
                [str(pythonw), "-m", "mr_guard.qt_gui", "--config", str(config_path), *extra],
                cwd=install_root, env=env, stdin=subprocess.DEVNULL,
                stdout=stream, stderr=subprocess.STDOUT,
            )

    def log(message: str) -> None:
        with log_path.open("a", encoding="utf-8") as stream:
            stream.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {message}\n")

    try:
        _wait_for_process(parent_pid)
        parent_exited = True
        if not stage_package.is_dir() or not stage_runner.is_dir() or not stage_manifest.is_file():
            raise RuntimeError("Временная копия Git неполная; установленные файлы оставлены без изменений.")
        backup_root.mkdir(parents=True, exist_ok=False)
        for live_path, backup_path in paths:
            if live_path.exists():
                os.replace(live_path, backup_path)
                moved_old.append((live_path, backup_path))
        for source, target in ((stage_package, live_package), (stage_runner, live_runner), (stage_manifest, live_manifest)):
            os.replace(source, target)
            moved_new.append((target, source))
        restarted = launch("--update-ready-file", str(ready_file))
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if restarted.poll() is not None:
                raise RuntimeError(f"Обновлённое приложение завершилось сразу после запуска (код {restarted.returncode}). Предыдущая версия будет восстановлена.")
            if ready_file.is_file():
                break
            time.sleep(0.25)
        else:
            raise RuntimeError("Окно обновлённого приложения не загрузилось за 30 секунд.")
        log("Update files installed; application restarted.")
        _remove_update_dir(backup_root)
        _remove_update_dir(stage)
        return 0
    except Exception as error:
        log(f"Update failed: {type(error).__name__}: {error}")
        try:
            if restarted is not None and restarted.poll() is None:
                restarted.kill()
                restarted.wait(timeout=10)
            for live_path, source in reversed(moved_new):
                os.replace(live_path, source)
            for live_path, backup_path in reversed(moved_old):
                os.replace(backup_path, live_path)
        except (OSError, subprocess.SubprocessError) as rollback_error:
            log(f"Rollback failed: {rollback_error}")
            _show_update_error(f"{error}\nОшибка восстановления: {rollback_error}\nРезервная копия: {backup_root}", log_path)
            return 1
        _remove_update_dir(backup_root)
        _remove_update_dir(stage)
        if parent_exited:
            try:
                launch()
            except OSError as restart_error:
                log(f"Could not restart previous build: {restart_error}")
        _show_update_error(str(error), log_path)
        return 1


def _show_update_error(message: str, log_path: Path) -> None:
    text = f"Axioma MR Guard не удалось обновить.\n\nПричина: {message}\n\nЖурнал: {log_path}"
    if os.name == "nt":
        ctypes.windll.user32.MessageBoxW(None, text, "Ошибка обновления Axioma MR Guard", 0x10)
    else:
        print(text, file=sys.stderr)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--apply", nargs=4, metavar=("STAGE", "INSTALL_ROOT", "PARENT_PID", "CONFIG"))
    args = parser.parse_args()
    if not args.apply:
        parser.error("The updater helper requires --apply")
    stage, install_root, parent_pid, config_path = args.apply
    raise SystemExit(_apply_update(Path(stage), Path(install_root), int(parent_pid), Path(config_path)))


if __name__ == "__main__":
    main()
