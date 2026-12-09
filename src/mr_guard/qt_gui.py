from __future__ import annotations

import argparse
import logging
from logging.handlers import RotatingFileHandler
import os
import queue
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

try:
    from PySide6.QtCore import QAbstractListModel, QByteArray, QModelIndex, QObject, Property, QTimer, QUrl, Qt, Signal, Slot
    from PySide6.QtGui import QDesktopServices, QGuiApplication
    from PySide6.QtQml import QQmlApplicationEngine
except ModuleNotFoundError as error:
    if error.name and error.name.startswith("PySide6"):
        raise SystemExit("Для Qt Quick не установлен PySide6. В активном Python выполните: python -m pip install 'PySide6>=6.8,<7'.") from error
    raise

from .code_matcher import evaluate_linked_code_similarity, find_code_matches, limit_completed_candidates
from .config import ServiceConfig, get_project_token, load_config
from .gitlab import GitLabClient
from .service import PollingService
from .startup import StartupEnvironment
from .tracker_automation import apply_manual_tracker_fields
from .updater import GitUpdater
from .yandex_tracker import YandexTrackerClient

_PACKAGE_DIR = Path(__file__).resolve().parent
_INSTALL_ROOT = _PACKAGE_DIR.parent
APP_DIR = _INSTALL_ROOT if (_INSTALL_ROOT / "Install-LocalRuntime.ps1").is_file() else _PACKAGE_DIR.parent.parent
DEFAULT_CONFIG = APP_DIR / "config.toml"
LOGGER = logging.getLogger("mr_guard.qt_gui")
SECRET_NAMES = {"GITLAB_AXIOMA_API_TOKEN", "GITLAB_TOKEN", "SONARQUBE_API_TOKEN", "YANDEX_TRACKER_TOKEN"}
CHECK_NAMES = ("mr_title", "branch_name", "milestone", "pipeline", "tested_after_change", "sonar_gate", "sonar_issues", "discussions", "rebase", "squash", "tracker")
ROLE_NAMES = {
    "iid": Qt.ItemDataRole.UserRole + 1,
    "task": Qt.ItemDataRole.UserRole + 2,
    "title": Qt.ItemDataRole.UserRole + 3,
    "author": Qt.ItemDataRole.UserRole + 4,
    "stage": Qt.ItemDataRole.UserRole + 5,
    "gitlabState": Qt.ItemDataRole.UserRole + 6,
    "project": Qt.ItemDataRole.UserRole + 7,
    "branch": Qt.ItemDataRole.UserRole + 8,
    "url": Qt.ItemDataRole.UserRole + 9,
    "searchText": Qt.ItemDataRole.UserRole + 10,
    "stateKey": Qt.ItemDataRole.UserRole + 11,
    "pipeline": Qt.ItemDataRole.UserRole + 12,
    "sonar": Qt.ItemDataRole.UserRole + 13,
    "rowColor": Qt.ItemDataRole.UserRole + 14,
    "textColor": Qt.ItemDataRole.UserRole + 15,
    "category": Qt.ItemDataRole.UserRole + 16,
    "labels": Qt.ItemDataRole.UserRole + 17,
    "status": Qt.ItemDataRole.UserRole + 18,
    "check": Qt.ItemDataRole.UserRole + 19,
    "pipelineColor": Qt.ItemDataRole.UserRole + 20,
    "sonarColor": Qt.ItemDataRole.UserRole + 21,
    "sonarUrl": Qt.ItemDataRole.UserRole + 22,
    "linked": Qt.ItemDataRole.UserRole + 23,
    "linkText": Qt.ItemDataRole.UserRole + 24,
    "labelStyles": Qt.ItemDataRole.UserRole + 25,
    "linkedLabelStyles": Qt.ItemDataRole.UserRole + 26,
    "doubtfulLink": Qt.ItemDataRole.UserRole + 27,
    "ownLabelColor": Qt.ItemDataRole.UserRole + 28,
    "pipelineUrl": Qt.ItemDataRole.UserRole + 29,
}


class MergeRequestModel(QAbstractListModel):
    filtersChanged = Signal()

    def __init__(self) -> None:
        super().__init__()
        self._rows: list[dict[str, Any]] = []
        self._query = ""
        self._state_filters: set[str] = set()
        self._stage_filters: set[str] = set()
        self._author_filters: set[str] = set()
        self._sort_column = ""
        self._sort_descending = False

    def roleNames(self) -> dict[int, QByteArray]:
        return {int(role): QByteArray(name.encode("utf-8")) for name, role in ROLE_NAMES.items()}

    def rowCount(self, parent: QModelIndex = QModelIndex()) -> int:
        return 0 if parent.isValid() else len(self._visible_rows())

    def data(self, index: QModelIndex, role: int = Qt.ItemDataRole.DisplayRole) -> Any:
        visible = self._visible_rows()
        if not index.isValid() or index.row() < 0 or index.row() >= len(visible):
            return None
        row = visible[index.row()]
        for name, value in ROLE_NAMES.items():
            if int(value) == int(role):
                return row.get(name, "")
        return None

    def replace(self, rows: list[dict[str, Any]]) -> None:
        self.beginResetModel()
        self._rows = rows
        self.endResetModel()
        self.filtersChanged.emit()

    @Slot(int, result="QVariant")
    def row(self, index: int) -> dict[str, Any] | None:
        visible = self._visible_rows()
        return visible[index] if 0 <= index < len(visible) else None

    def _visible_rows(self) -> list[dict[str, Any]]:
        query = self._query.casefold().strip()
        rows = [
            row for row in self._rows
            if (not query or query in str(row.get("searchText", "")).casefold())
            and (not self._state_filters or row.get("gitlabState") in self._state_filters)
            and (not self._stage_filters or row.get("stage") in self._stage_filters)
            and (not self._author_filters or row.get("author") in self._author_filters)
        ]
        if self._sort_column:
            rows.sort(key=lambda row: self._sort_value(row.get(self._sort_column, "")), reverse=self._sort_descending)
        return rows

    @staticmethod
    def _sort_value(value: Any) -> Any:
        text = str(value or "").casefold()
        match = re.search(r"\d+(?:\.\d+)?", text)
        return (0, float(match.group())) if match and (text.startswith(("!", "0", "1", "2", "3", "4", "5", "6", "7")) or text[0].isdigit()) else (1, text)

    @Slot(str)
    def sortBy(self, column: str) -> None:
        if self._sort_column == column:
            self._sort_descending = not self._sort_descending
        else:
            self._sort_column = column
            self._sort_descending = False
        self.beginResetModel()
        self.endResetModel()
        self.filtersChanged.emit()

    @Property(str, notify=filtersChanged)
    def sortColumn(self) -> str:
        return self._sort_column

    @Property(bool, notify=filtersChanged)
    def sortDescending(self) -> bool:
        return self._sort_descending

    def stage_options(self) -> list[dict[str, str]]:
        colors: dict[str, str] = {}
        for row in self._rows:
            for style in row.get("labelStyles", ()):
                name = str(style.get("name", ""))
                if name:
                    colors.setdefault(name, str(style.get("background") or "#a1aab8"))
        stages = sorted(
            {str(row.get("stage", "")) for row in self._rows if row.get("stage")} | self._stage_filters,
            key=str.casefold,
        )
        return [
            {"label": "Все этапы", "markerColor": "#a1aab8"},
            *({"label": stage, "markerColor": colors.get(stage, "#a1aab8")} for stage in stages),
        ]

    def author_options(self) -> list[str]:
        authors = sorted(
            {str(row.get("author", "")).strip() for row in self._rows if str(row.get("author", "")).strip()}
            | self._author_filters,
            key=str.casefold,
        )
        return ["Все авторы", *authors]

    @staticmethod
    def _filter_summary(all_text: str, values: set[str]) -> str:
        if not values:
            return all_text
        if len(values) == 1:
            return next(iter(values))
        return f"Выбрано: {len(values)}"

    @Property("QVariantList", notify=filtersChanged)
    def stateFilterValues(self) -> list[str]:
        return sorted(self._state_filters, key=str.casefold)

    @Property("QVariantList", notify=filtersChanged)
    def stageFilterValues(self) -> list[str]:
        return sorted(self._stage_filters, key=str.casefold)

    @Property("QVariantList", notify=filtersChanged)
    def authorFilterValues(self) -> list[str]:
        return sorted(self._author_filters, key=str.casefold)

    @Property(str, notify=filtersChanged)
    def stateFilterSummary(self) -> str:
        return self._filter_summary("Все состояния", self._state_filters)

    @Property(str, notify=filtersChanged)
    def stageFilterSummary(self) -> str:
        return self._filter_summary("Все этапы", self._stage_filters)

    @Property(str, notify=filtersChanged)
    def authorFilterSummary(self) -> str:
        return self._filter_summary("Все авторы", self._author_filters)

    def _toggle_filter(self, attribute: str, value: str) -> None:
        current = set(getattr(self, attribute))
        if value in current:
            current.remove(value)
        else:
            current.add(value)
        if current == getattr(self, attribute):
            return
        self.beginResetModel()
        setattr(self, attribute, current)
        self.endResetModel()
        self.filtersChanged.emit()

    @Slot(str)
    def setSearch(self, value: str) -> None:
        if value == self._query:
            return
        self.beginResetModel()
        self._query = value
        self.endResetModel()
        self.filtersChanged.emit()

    @Slot(str)
    def toggleStateFilter(self, value: str) -> None:
        if value == "Все состояния":
            self._clear_filter("_state_filters")
            return
        self._toggle_filter("_state_filters", value)

    @Slot(str)
    def toggleStageFilter(self, value: str) -> None:
        if value == "Все этапы":
            self._clear_filter("_stage_filters")
            return
        self._toggle_filter("_stage_filters", value)

    @Slot(str)
    def toggleAuthorFilter(self, value: str) -> None:
        if value == "Все авторы":
            self._clear_filter("_author_filters")
            return
        self._toggle_filter("_author_filters", value)

    def _clear_filter(self, attribute: str) -> None:
        if not getattr(self, attribute):
            return
        self.beginResetModel()
        setattr(self, attribute, set())
        self.endResetModel()
        self.filtersChanged.emit()


class MrGuardBridge(QObject):
    statusChanged = Signal()
    countChanged = Signal()
    statusOptionsChanged = Signal()
    runnerChanged = Signal()
    selectionChanged = Signal()
    eventSignal = Signal(str, object)
    settingsChanged = Signal()

    def __init__(self, config_path: Path) -> None:
        super().__init__()
        self.config_path = config_path
        self.model = MergeRequestModel()
        self.afl_model = MergeRequestModel()
        self.events: queue.Queue[tuple[str, dict[str, Any]]] = queue.Queue()
        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self.worker: threading.Thread | None = None
        self.config: ServiceConfig | None = None
        self._status = "Остановлен"
        self._detail = "Нажмите «Обновить», чтобы загрузить список MR."
        self._last_cycle_errors: list[str] = []
        self._primary: list[dict[str, Any]] = []
        self._linked: list[dict[str, Any]] = []
        self._pending_primary: list[dict[str, Any]] | None = None
        self._pending_linked: list[dict[str, Any]] | None = None
        self._link_match_cache: dict[tuple[str, str, str, str], dict[str, Any]] = {}
        self._code_match_info: dict[str, dict[str, Any]] = {}
        self._link_similarity: dict[tuple[str, str], dict[str, Any]] = {}
        self._code_match_thread: threading.Thread | None = None
        self._code_match_rerun_requested = False
        self._cycle_complete = False
        self._runner_status = "Раннер не запускался"
        self._runner_error = ""
        self._runner_log = ""
        self._runner_running = False
        self._relation_text = "Выберите MR, чтобы увидеть связь между репозиториями"
        self._relation_url = ""
        self._selected_label_styles: list[dict[str, str]] = []
        self._related_label_styles: list[dict[str, str]] = []
        self._related_label_caption = "Метки связанного MR"
        self._selected_side = ""
        self._selected_link_key = ""
        self._timer = QTimer(self)
        self._timer.setInterval(100)
        self._timer.timeout.connect(self._drain_events)
        self._timer.start()
        self.model.filtersChanged.connect(self.countChanged.emit)

    @Property(str, notify=statusChanged)
    def status(self) -> str:
        return self._status

    @Property(str, notify=statusChanged)
    def detail(self) -> str:
        return self._detail

    @Property(int, notify=countChanged)
    def count(self) -> int:
        return self.model.rowCount()

    @Property("QVariantList", notify=statusOptionsChanged)
    def stageOptions(self) -> list[dict[str, str]]:
        return self.model.stage_options()

    @Property("QVariantList", notify=statusOptionsChanged)
    def authorOptions(self) -> list[str]:
        return self.model.author_options()

    @Property(str, notify=runnerChanged)
    def runnerStatus(self) -> str:
        return self._runner_status

    @Property(str, notify=runnerChanged)
    def runnerError(self) -> str:
        return self._runner_error

    @Property(str, notify=runnerChanged)
    def runnerLog(self) -> str:
        return self._runner_log

    @Property(bool, notify=runnerChanged)
    def runnerRunning(self) -> bool:
        return self._runner_running

    @Property(str, notify=selectionChanged)
    def relationText(self) -> str:
        return self._relation_text

    @Property(str, notify=selectionChanged)
    def relationUrl(self) -> str:
        return self._relation_url

    @Property("QVariantList", notify=selectionChanged)
    def selectedLabelStyles(self) -> list[dict[str, str]]:
        return self._selected_label_styles

    @Property("QVariantList", notify=selectionChanged)
    def relatedLabelStyles(self) -> list[dict[str, str]]:
        return self._related_label_styles

    @Property(str, notify=selectionChanged)
    def relatedLabelCaption(self) -> str:
        return self._related_label_caption

    @Slot()
    def refresh(self) -> None:
        if self.worker and self.worker.is_alive():
            self.wake_event.set()
            return
        self._start_worker(once=True)

    @Slot()
    def startPolling(self) -> None:
        if self.worker and self.worker.is_alive():
            return
        self._start_worker(once=False)

    @Slot()
    def stopPolling(self) -> None:
        if self.worker and self.worker.is_alive():
            self.stop_event.set()
            self.wake_event.set()
            self._set_status("Остановка", "Прерываю цикл после текущего запроса…")

    @Slot()
    def openConfig(self) -> None:
        if not self.config_path.exists():
            self._set_status("Нет конфигурации", f"Не найден файл настроек: {self.config_path}")
            return
        QDesktopServices.openUrl(QUrl.fromLocalFile(str(self.config_path)))

    @Slot(str, result=QUrl)
    def directoryUrl(self, path: str) -> QUrl:
        candidate = Path(path).expanduser() if path.strip() else Path.home()
        if not candidate.is_dir():
            candidate = Path.home()
        return QUrl.fromLocalFile(str(candidate.resolve()))

    @Slot(QUrl, result=str)
    def localPathFromUrl(self, url: QUrl) -> str:
        return str(Path(url.toLocalFile()).resolve()) if url.isLocalFile() else ""

    @Slot(result="QVariantMap")
    def loadSettings(self) -> dict[str, Any]:
        try:
            import tomllib
            raw = tomllib.loads(self.config_path.read_text(encoding="utf-8"))
        except Exception as error:
            self._set_status("Ошибка конфигурации", f"Не удалось прочитать настройки: {error}")
            return {}
        primary = (raw.get("gitlab_projects") or [{}])[0]
        linked = raw.get("linked_gitlab") or {}
        tracker = raw.get("tracker") or {}
        result: dict[str, Any] = {
            "poll_interval": str(raw.get("service", {}).get("poll_interval_seconds", 120)),
            "log_level": str(raw.get("service", {}).get("log_level", "INFO")),
            "database_path": str(raw.get("service", {}).get("database_path", "./data/mr_guard.sqlite3")),
            "axioma_name": str(primary.get("name", "axioma-uh")),
            "axioma_url": str(primary.get("base_url", "")),
            "axioma_project_id": str(primary.get("project_id", "1")),
            "axioma_project_path": str(primary.get("project_path", "")),
            "audit_labels": ", ".join(primary.get("audit_labels", [])),
            "extension_label": str(primary.get("extension_label", "!Расширение")),
            "failure_label": str(primary.get("failure_label", "3- Аудит не пройден")),
            "display_status_limit": str(primary.get("display_status_limit", 6.5)),
            "title_pattern": str(primary.get("title_pattern", "^feature/AFLT-[0-9]+_.+$")),
            "title_error_message": str(primary.get("title_error_message", "")),
            "afl_enabled": bool(linked.get("base_url") and linked.get("project_id")),
            "afl_name": str(linked.get("name", "customer-kaz")),
            "afl_source_project_id": str(linked.get("source_project_id", primary.get("project_id", "1"))),
            "afl_url": str(linked.get("base_url", "")),
            "afl_project_id": str(linked.get("project_id", "")),
            "afl_label": str(linked.get("label", "ФН КАЗ")),
            "tracker_org_id": str(tracker.get("organization_id", "")),
            "tracker_org_header": str(tracker.get("organization_header", "X-Org-ID")),
            "tracker_branch_field": str(tracker.get("branch_task_field", "taskBranch")),
            "tracker_expected_status": str(tracker.get("expected_status", "Код-ревью")),
            "tracker_atp_field": str(tracker.get("atp_field_id", "66fa68cc2cb88d0a1c87c931--atp")),
            "tracker_release_field": str(tracker.get("release_field_id", "releaseVersion")),
            "tracker_release_pattern": str(tracker.get("release_label_pattern", r"(?:^|\D)(\d{3})$")),
            "tracker_auto_atp": bool(tracker.get("auto_set_atp", False)),
            "tracker_auto_release": bool(tracker.get("auto_set_release", False)),
            "notify_afl_stage3": bool(raw.get("notifications", {}).get("afl_stage3", True)),
            "notify_afl_needs_attention": bool(raw.get("notifications", {}).get("afl_needs_attention", True)),
            "runner_project_root": self._environment_value("AXIOMA_MR_PROJECT_ROOT"),
            "runner_edt_project": self._environment_value("AXIOMA_EDT_PROJECT_NAME", "afl_uh_conf"),
            "runner_mcp_url": self._environment_value("AXIOMA_EDT_MCP_ENDPOINT", "http://127.0.0.1:6868/mcp"),
            "runner_report_root": self._environment_value("AXIOMA_MR_OUTPUT_ROOT", str(Path.home() / "Documents" / "AFL-MR-Reviews")),
        }
        for check in CHECK_NAMES:
            result[f"check_{check}"] = bool(raw.get("checks", {}).get(check, False))
        for name in SECRET_NAMES:
            result[f"secret_{name}_set"] = bool(self._environment_value(name))
        return result

    @staticmethod
    def _environment_value(name: str, default: str = "") -> str:
        value = os.environ.get(name, "").strip()
        if value:
            return value
        if os.name == "nt":
            try:
                import winreg
                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                    value, _ = winreg.QueryValueEx(key, name)
                return str(value).strip()
            except OSError:
                pass
        return default

    @staticmethod
    def _toml_string(value: Any) -> str:
        text = str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\r", "\\r").replace("\n", "\\n")
        return f'"{text}"'

    @Slot("QVariantMap")
    def saveSettings(self, values: dict[str, Any]) -> None:
        try:
            poll = int(str(values.get("poll_interval", "120")))
            if poll < 10:
                raise ValueError("Интервал опроса должен быть не меньше 10 секунд.")
            axioma_url = str(values.get("axioma_url", "")).strip().rstrip("/")
            axioma_id = str(values.get("axioma_project_id", "")).strip()
            if not axioma_url or not axioma_id:
                raise ValueError("Для GitLab Аксиомы укажите URL и ID проекта.")
            status_limit = float(str(values.get("display_status_limit", "6.5")))
            if not 0 <= status_limit <= 7:
                raise ValueError("Этап отображения должен быть от 0 до 7.")
            labels = [part.strip() for part in re.split(r"[,;\n]", str(values.get("audit_labels", ""))) if part.strip()]
            if not labels:
                raise ValueError("Укажите хотя бы одну метку запуска аудита.")
            afl_enabled = bool(values.get("afl_enabled", False))
            afl_url = str(values.get("afl_url", "")).strip().rstrip("/")
            afl_id = str(values.get("afl_project_id", "")).strip()
            if afl_enabled and (not afl_url or not afl_id):
                raise ValueError("Для связанного GitLab укажите и URL, и ID проекта.")
            if not afl_enabled:
                afl_url = afl_id = ""
            checks = {name: bool(values.get(f"check_{name}", False)) for name in CHECK_NAMES}
            active = self._get_active_config()
            db_path = str(values.get("database_path", active.database_path if active else self.config_path.parent / "mr_guard.sqlite3")).strip()
            if not db_path:
                raise ValueError("Укажите путь к базе состояния.")
            s = self._toml_string
            rows = ["[service]", f"poll_interval_seconds = {poll}", f"database_path = {s(db_path)}", f"log_level = {s(str(values.get('log_level', 'INFO')).upper())}", "",
                "[[gitlab_projects]]", f"name = {s(values.get('axioma_name', 'axioma-uh'))}", f"base_url = {s(axioma_url)}", f"project_id = {s(axioma_id)}",
                f"project_path = {s(str(values.get('axioma_project_path', '')).strip().strip('/'))}", 'token_env = "GITLAB_AXIOMA_API_TOKEN"',
                "audit_labels = [" + ", ".join(s(label) for label in labels) + "]", f"extension_label = {s(values.get('extension_label', '!Расширение'))}",
                f"failure_label = {s(values.get('failure_label', '3- Аудит не пройден'))}", f"display_status_limit = {status_limit:g}",
                f"title_pattern = {s(values.get('title_pattern', '^feature/AFLT-[0-9]+_.+$'))}", f"title_error_message = {s(values.get('title_error_message', ''))}", ""]
            if afl_enabled:
                rows.extend(["[linked_gitlab]", f"name = {s(values.get('afl_name', 'customer-kaz'))}", f"source_project_id = {s(values.get('afl_source_project_id', axioma_id))}", f"base_url = {s(afl_url)}", f"project_id = {s(afl_id)}", 'token_env = "GITLAB_TOKEN"', f"label = {s(values.get('afl_label', 'ФН КАЗ'))}", ""])
            rows.extend(["[checks]", *[f"{name} = {'true' if enabled else 'false'}" for name, enabled in checks.items()], "",
                "[notifications]", f"afl_stage3 = {'true' if values.get('notify_afl_stage3') else 'false'}", f"afl_needs_attention = {'true' if values.get('notify_afl_needs_attention') else 'false'}", "",
                "[tracker]", 'token_env = "YANDEX_TRACKER_TOKEN"', f"organization_id = {s(values.get('tracker_org_id', ''))}", f"organization_header = {s(values.get('tracker_org_header', 'X-Org-ID'))}",
                f"branch_task_field = {s(values.get('tracker_branch_field', 'taskBranch'))}", f"expected_status = {s(values.get('tracker_expected_status', 'Код-ревью'))}",
                f"atp_field_id = {s(values.get('tracker_atp_field', '66fa68cc2cb88d0a1c87c931--atp'))}", f"release_field_id = {s(values.get('tracker_release_field', 'releaseVersion'))}",
                f"release_label_pattern = {s(values.get('tracker_release_pattern', r'(?:^|\D)(\d{3})$'))}", f"auto_set_atp = {'true' if values.get('tracker_auto_atp') else 'false'}", f"auto_set_release = {'true' if values.get('tracker_auto_release') else 'false'}", ""])
            temp_path = self.config_path.with_suffix(".toml.tmp")
            temp_path.write_text("\n".join(rows), encoding="utf-8")
            load_config(temp_path)
            self.config_path.parent.mkdir(parents=True, exist_ok=True)
            os.replace(temp_path, self.config_path)
            self.config = load_config(self.config_path)
            for name, key in (("AXIOMA_MR_PROJECT_ROOT", "runner_project_root"), ("AXIOMA_EDT_PROJECT_NAME", "runner_edt_project"), ("AXIOMA_EDT_MCP_ENDPOINT", "runner_mcp_url"), ("AXIOMA_MR_OUTPUT_ROOT", "runner_report_root")):
                value = str(values.get(key, "")).strip()
                if value:
                    StartupEnvironment._set_user_environment(name, value)
                    if name == "AXIOMA_EDT_MCP_ENDPOINT":
                        StartupEnvironment._set_user_environment("AXIOMA_EDT_MCP_HEALTH_URL", value.rstrip("/").removesuffix("/mcp") + "/health")
            for name in SECRET_NAMES:
                token = str(values.get(f"secret_{name}", "")).strip()
                if token:
                    StartupEnvironment._set_user_environment(name, token)
            self._set_status("Настройки сохранены", "Изменения записаны. Для работающего сервиса перезапустите опрос, чтобы применить сетевые параметры.")
            self.settingsChanged.emit()
        except Exception as error:
            self._set_status("Настройки не сохранены", str(error))

    @Slot(str)
    def openUrl(self, url: str) -> None:
        if url:
            QDesktopServices.openUrl(QUrl(url))

    @Slot(str, str)
    def copyMrLink(self, side: str, url: str) -> None:
        if not url:
            return
        QGuiApplication.clipboard().setText(url)
        self._set_status("Ссылка скопирована", url)

    def _get_active_config(self) -> ServiceConfig | None:
        if self.config is None and self.config_path.is_file():
            self.config = load_config(self.config_path)
        return self.config

    def _primary_merge_request(self, iid: str) -> dict[str, Any] | None:
        number = str(iid).lstrip("!")
        return next((row for row in self._primary if str(row.get("iid", "")).lstrip("!") == number), None)

    @Slot(str)
    def openTrackerTasks(self, iid: str) -> None:
        try:
            config = self._get_active_config()
        except Exception as error:
            self._set_status("Ошибка конфигурации", str(error))
            return
        mr = self._primary_merge_request(iid)
        if not mr:
            return
        if not config or not config.tracker:
            self._set_status("Требуется настройка Tracker", "Настройте подключение Yandex Tracker в файле конфигурации.")
            return
        # The source branch is the authoritative task reference. MR descriptions
        # can contain copied/template links, making the same unrelated task open
        # for every MR. Use the title only if the branch has no AFLT key.
        issue_keys = self._aflt_references(mr.get("branch", ""))
        if not issue_keys:
            issue_keys = self._aflt_references(mr.get("title", ""))
        keys = tuple(sorted(issue_keys))
        if not keys:
            self._set_status("Задачи не найдены", "В ветке или заголовке MR нет ключа AFLT-… .")
            return

        def resolve() -> None:
            try:
                related = YandexTrackerClient(config.tracker).related_issue_keys(keys)
                self.events.put(("context_tracker_tasks", {"keys": related}))
            except Exception as error:
                self.events.put(("context_action_error", {"error": f"Yandex Tracker: {error}"}))

        threading.Thread(target=resolve, daemon=True, name="mr-guard-context-tracker-open").start()

    @Slot(str)
    def updateMrTrackerMetadata(self, iid: str) -> None:
        try:
            config = self._get_active_config()
        except Exception as error:
            self._set_status("Ошибка конфигурации", str(error))
            return
        mr = self._primary_merge_request(iid)
        if not config or not mr:
            return
        source_project = next(
            (project for project in config.projects if project.project_id == str(mr.get("stateKey", ""))),
            None,
        )
        if source_project is None:
            self._set_status("GitLab: ошибка", "Не найдена конфигурация проекта выбранного MR.")
            return
        labels = tuple(value.strip() for value in str(mr.get("labels", "")).split(",") if value.strip())
        is_extension = source_project.extension_label in labels
        if is_extension:
            def update_extension() -> None:
                try:
                    client = GitLabClient(source_project, get_project_token(source_project), timeout_seconds=8, max_attempts=1)
                    transfer_label = client.find_status_label(7)
                    labels_to_apply = tuple(dict.fromkeys((transfer_label, source_project.extension_label)))
                    applied = client.replace_merge_request_labels(int(str(mr["iid"]).lstrip("!")), labels_to_apply)
                    self.events.put(("context_action_success", {"message": f"Метки MR !{str(mr['iid']).lstrip('!')} обновлены: {', '.join(applied)}. Tracker не изменялся для MR с меткой расширения."}))
                except Exception as error:
                    self.events.put(("context_action_error", {"error": str(error)}))

            threading.Thread(target=update_extension, daemon=True, name="mr-guard-context-extension-labels").start()
            return

        if not config.tracker:
            self._set_status("Требуется настройка Tracker", "Для обычного MR сначала настройте подключение Tracker.")
            return
        if not config.linked_gitlab:
            self._set_status("Связь с АФЛ не настроена", "Невозможно определить АТП и состояние связанного MR.")
            return
        task_keys = tuple(sorted(self._aflt_references(mr.get("branch", ""))))
        if not task_keys:
            self._set_status("Задача не найдена", "В имени ветки MR Аксиомы нет ключа AFLT-… .")
            return

        linked_mrs = {
            int(str(row.get("iid", "")).lstrip("!")): row
            for row in mr.get("linkedRows", ())
            if row.get("branch") and str(row.get("iid", "")).lstrip("!").isdigit()
        }
        if not linked_mrs:
            self._set_status("Связь с АФЛ не найдена", "Нет связанной ветки в АФЛ.")
            return
        branches = {str(row.get("branch", "")) for row in linked_mrs.values()}
        atp_values = {
            match.group(1).lower()
            for branch in branches
            if (match := re.search(r"(?:^|/)feature/(kaz-\d+)(?:[_-]|$)", branch, re.IGNORECASE))
        }
        if len(atp_values) != 1:
            message = "В связанной ветке АФЛ не найден код АТП вида kaz-<номер>." if not atp_values else "В связанных ветках АФЛ найдены разные коды АТП; задачи не изменены."
            self._set_status("АТП не определён", message)
            return
        states = {str(row.get("state", "")).lower() for row in linked_mrs.values()}
        if "merged" in states and any(state != "merged" for state in states):
            self._set_status("Состояния MR различаются", "Связанные MR АФЛ имеют разные состояния; задачи Tracker не изменены.")
            return
        afl_is_merged = states == {"merged"}
        if afl_is_merged and len(linked_mrs) != 1:
            self._set_status("Релиз не определён", "Для смерженного MR найдено несколько веток АФЛ.")
            return
        atp = next(iter(atp_values))
        target_status = "Готово к релизу" if afl_is_merged else "Открыт MR"
        branches_text = ", ".join(sorted(branches))
        afl_iid = next(iter(linked_mrs)) if afl_is_merged else None

        def update() -> None:
            try:
                axioma_client = GitLabClient(source_project, get_project_token(source_project), timeout_seconds=8, max_attempts=1)
                transfer_label = axioma_client.find_status_label(7)
                release_number = None
                if afl_is_merged:
                    afl_client = GitLabClient(config.linked_gitlab, get_project_token(config.linked_gitlab))
                    assert afl_iid is not None
                    release_number = afl_client.target_release_for_merged_mr(afl_iid, config.tracker.release_label_pattern)
                messages, failures = apply_manual_tracker_fields(
                    config.tracker, task_keys, atp, afl_is_merged, target_status, release_number
                )
                if failures:
                    self.events.put(("context_tracker_status_manual", {"keys": failures, "target_status": target_status}))
                try:
                    apply_labels = [transfer_label]
                    if source_project.extension_label in labels and source_project.extension_label != transfer_label:
                        apply_labels.append(source_project.extension_label)
                    applied = axioma_client.replace_merge_request_labels(int(str(mr["iid"]).lstrip("!")), tuple(apply_labels))
                except Exception as error:
                    self.events.put(("context_action_error", {"error": f"Поля Tracker обновлены, но метки MR не удалось заменить на статус 7: {error}"}))
                    return
                note = (
                    f"Ветка АФЛ: {branches_text}; АТП: {atp}; статус Tracker: {target_status}. "
                    f"Метки MR: {', '.join(applied)}. "
                    + (f"Целевой релиз: {release_number}. " if afl_is_merged else "Релиз не менялся — MR АФЛ ещё не смержен. ")
                    + " ".join(messages)
                )
                self.events.put(("context_action_success", {"message": note}))
            except Exception as error:
                self.events.put(("context_action_error", {"error": str(error)}))

        threading.Thread(target=update, daemon=True, name="mr-guard-context-tracker-update").start()

    @Slot(str, str)
    def runReview(self, url: str, title: str) -> None:
        if self._runner_running:
            self._set_runner("Ревью уже выполняется", "", self._runner_log)
            return
        try:
            command, env = self._runner_command(url)
        except RuntimeError as error:
            self._set_runner("Не удалось подготовить запуск", str(error), "")
            return
        self._runner_running = True
        self._set_runner(f"Запускаю ревью: {title}", "", "")
        thread = threading.Thread(target=self._run_runner_worker, args=(command, env), daemon=True, name="mr-guard-review-runner")
        thread.start()

    @Slot()
    def clearRunnerError(self) -> None:
        if self._runner_error:
            self._set_runner(self._runner_status, "", self._runner_log)

    def _start_worker(self, once: bool) -> None:
        try:
            if not self.config_path.is_file():
                raise FileNotFoundError(f"Не найден файл конфигурации: {self.config_path}")
            config = load_config(self.config_path)
        except Exception as error:
            self._set_status("Ошибка конфигурации", self._explain_config_error(error))
            return
        self.config = config
        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self._set_status("Подключение", "Начинаю опрос GitLab…")
        self.worker = threading.Thread(target=self._worker_loop, args=(config, once), daemon=True, name="mr-guard-poller")
        self.worker.start()

    def _worker_loop(self, config: ServiceConfig, once: bool) -> None:
        service: PollingService | None = None
        try:
            service = PollingService(config, event_callback=lambda name, payload: self.events.put((name, payload)), cancel_event=self.stop_event)
            while not self.stop_event.is_set():
                service.poll_once(raise_errors=once)
                if once:
                    break
                for _ in range(config.poll_interval_seconds):
                    if self.stop_event.is_set() or self.wake_event.wait(1):
                        self.wake_event.clear()
                        break
        except Exception as error:
            self.events.put(("worker_error", {"error": self._explain_service_error(error)}))
            LOGGER.exception("Polling worker failed")
        finally:
            if service:
                service.close()
            self.events.put(("worker_stopped", {}))

    @Slot()
    def _drain_events(self) -> None:
        while True:
            try:
                name, payload = self.events.get_nowait()
            except queue.Empty:
                break
            if name == "cycle_started":
                self._pending_primary = []
                self._pending_linked = None
                self._last_cycle_errors = []
                self._cycle_complete = False
                self._set_status("Обновление", "Получаю данные MR из GitLab…")
            elif name == "mr_result":
                row = self._primary_row(payload)
                if self._pending_primary is not None:
                    self._pending_primary.append(row)
            elif name == "linked_mrs":
                rows = [self._linked_row(self.config.linked_gitlab.name if self.config and self.config.linked_gitlab else "АФЛ", item) for item in payload.get("merge_requests", ())]
                if self._pending_primary is not None:
                    self._pending_linked = rows
                else:
                    self._linked = rows
                    self._rebuild_relations()
                    self.model.replace(self._primary)
                    self.afl_model.replace(self._linked)
            elif name == "project_error":
                error = str(payload.get("error", "Неизвестная ошибка"))
                self._last_cycle_errors.append(f"{payload.get('project', 'GitLab')}: {error}")
            elif name == "link_error":
                self._last_cycle_errors.append(f"Связанный проект: {payload.get('error', '')}")
            elif name == "cycle_finished":
                if self._pending_primary is not None:
                    self._primary = self._pending_primary
                if self._pending_linked is not None:
                    self._linked = self._pending_linked
                self._pending_primary = None
                self._pending_linked = None
                self._cycle_complete = True
                self._rebuild_relations()
                self.model.replace(self._primary)
                self.afl_model.replace(self._linked)
                self.countChanged.emit()
                self.statusOptionsChanged.emit()
                if self._last_cycle_errors:
                    self._set_status("Есть ошибки", "\n".join(self._last_cycle_errors))
                else:
                    self._set_status("Актуально", f"Загружено MR Аксиомы: {len(self._primary)}; MR АФЛ: {len(self._linked)}")
                self._start_code_matching()
            elif name == "code_matches":
                self._apply_code_matches(payload)
                self._rebuild_relations()
                self.model.replace(self._primary)
                self.afl_model.replace(self._linked)
            elif name == "link_similarity":
                self._apply_link_similarity(payload)
                self._rebuild_relations()
                self.model.replace(self._primary)
                self.afl_model.replace(self._linked)
            elif name == "code_match_error":
                LOGGER.warning("Background MR relation search failed: %s", payload.get("error", ""))
            elif name == "code_match_worker_finished":
                if self._code_match_rerun_requested:
                    QTimer.singleShot(100, self._restart_pending_code_match)
            elif name == "worker_error":
                self._set_status("Ошибка опроса", str(payload.get("error", "Неизвестная ошибка")))
            elif name == "context_tracker_tasks":
                keys = tuple(str(key) for key in payload.get("keys", ()))
                for key in keys:
                    QDesktopServices.openUrl(QUrl(f"https://tracker.yandex.ru/{key}"))
                if keys:
                    self._set_status("Задачи открыты", ", ".join(keys))
                else:
                    self._set_status("Задачи не найдены", "Tracker не вернул связанные задачи.")
            elif name == "context_tracker_status_manual":
                keys = tuple(str(key) for key in payload.get("keys", ()))
                for key in keys:
                    QDesktopServices.openUrl(QUrl(f"https://tracker.yandex.ru/{key}"))
                self._set_status(
                    "Требуется смена статуса в Tracker",
                    f"Не удалось перевести в «{payload.get('target_status', '')}»: {', '.join(keys)}. Карточки открыты для ручной правки.",
                )
            elif name == "context_action_success":
                self._set_status("Действие выполнено", str(payload.get("message", "")))
            elif name == "context_action_error":
                self._set_status("Ошибка действия", str(payload.get("error", "Неизвестная ошибка")))
            elif name == "worker_stopped":
                if self._status == "Остановка":
                    self._set_status("Остановлен", "Опрос остановлен.")
            elif name == "state":
                continue

    def _primary_row(self, item: dict[str, Any]) -> dict[str, Any]:
        labels = str(item.get("labels", ""))
        row = self._make_row(
            project=str(item.get("project", "Аксиома")), iid=item.get("iid", ""),
            title=str(item.get("title", "")), author=str(item.get("author_name", "")),
            state=str(item.get("gitlab_state", "")), labels=labels,
            category=str(item.get("category", "")), branch=str(item.get("source_branch", "")),
            url=str(item.get("web_url", "")), state_key=str(item.get("project_id", "")),
            description=str(item.get("description", "")),
        )
        row["status"] = str(item.get("status", "SKIP"))
        row["check"] = str(item.get("message", ""))
        row["labelStyles"] = self._label_style_items(item.get("label_styles", ()))
        row["ownLabelColor"] = self._stage_marker_color(row)
        row["linked_merge_requests"] = tuple(item.get("linked_merge_requests", ()))
        row["sha"] = str(item.get("sha", ""))
        row["updated_at"] = str(item.get("updated_at", ""))
        row["description"] = str(item.get("description", ""))
        row["linkKey"] = f"axioma-{item.get('iid', '')}"
        colors = {
            "Аудит · открыт": ("#fff7e8", "#725522"),
            "Открыт · без аудита": ("#f3f5f8", "#45546a"),
            "К переносу · 6": ("#edf4ef", "#3e6048"),
            "Контроль АФЛ · 6.5": ("#edf2f8", "#425a73"),
            "Расширение": ("#f4f0f7", "#675778"),
            "Завершённые этапы": ("#f1f3f5", "#58616d"),
        }
        row["rowColor"], row["textColor"] = colors.get(row["category"], ("#ffffff", "#33445d"))
        if item.get("requires_manual_rebase"):
            row["title"] = "⚠ " + row["title"]
        row["searchText"] += " " + row["status"] + " " + row["check"]
        return row

    def _linked_row(self, project: str, item: dict[str, Any]) -> dict[str, Any]:
        labels = ", ".join(str(value) for value in item.get("labels", ()))
        row = self._make_row(
            project=project, iid=item.get("iid", ""), title=str(item.get("title", "")),
            author=str(item.get("author_name", "")), state=str(item.get("state", "")),
            labels=labels, category="", branch=str(item.get("source_branch", "")),
            url=str(item.get("web_url", "")), state_key=f"linked:{item.get('iid', '')}",
        )
        label_values = [value.strip() for value in labels.split(",") if value.strip()]
        stage_three = any(re.match(r"^\s*3(?:\s*[-–—:]|\s*$)", value) for value in label_values)
        stage_zero = any(re.match(r"^\s*0(?:\s*[-–—:]|\s*$)", value) for value in label_values)
        severity_counts = dict(item.get("sonar_severity_counts", ()))
        sonar_count = item.get("sonar_issue_count")
        top_severity = next((name for name in ("BLOCKER", "CRITICAL", "MAJOR", "MINOR", "INFO") if severity_counts.get(name, 0)), "")
        severity_text = {"BLOCKER": "блокирующая", "CRITICAL": "критическая", "MAJOR": "высокая", "MINOR": "средняя", "INFO": "низкая"}
        if sonar_count is not None:
            row["sonar"] = f"{sonar_count}" + (f" · {severity_text.get(top_severity, top_severity)}" if top_severity else "")
            row["sonarColor"] = {
                "BLOCKER": "#7b3230", "CRITICAL": "#854f29", "MAJOR": "#75632c",
                "MINOR": "#4b6071", "INFO": "#5d6872",
            }.get(top_severity, "#287d3c" if int(sonar_count) == 0 else "#66727d")
        elif item.get("sonar_error"):
            row["sonar"] = "недоступно"
            row["sonarColor"] = "#784747"
        else:
            row["sonar"] = "—"
            row["sonarColor"] = "#66727d"
        pipeline_status = str(item.get("pipeline_status", "")).lower()
        pipeline_names = {"success": "✓ Успешно", "failed": "✕ Ошибка", "canceled": "⊘ Отменён", "skipped": "⊘ Пропущен", "running": "● Выполняется", "pending": "◷ Ожидает", "created": "◷ Создан", "manual": "Ⅱ Вручную", "none": "○ Нет запусков"}
        row["pipeline"] = "? Недоступен" if item.get("pipeline_error") else pipeline_names.get(pipeline_status, "— Нет данных" if not pipeline_status else f"• {pipeline_status}")
        row["pipelineColor"] = (
            "#784747" if item.get("pipeline_error") else
            "#287d3c" if pipeline_status == "success" else
            "#c13b32" if pipeline_status == "failed" else
            "#9a7800" if pipeline_status in {"running", "pending", "created"} else
            "#66727d"
        )
        if item.get("pipeline_current") is False:
            row["pipeline"] += " · устарел"
        elif item.get("pipeline_current") is True:
            row["pipeline"] += " · текущий"
        row["labels"] = labels
        row["labelStyles"] = self._label_style_items(item.get("label_styles", ()))
        row["ownLabelColor"] = self._stage_marker_color(row)
        row["references"] = tuple(str(value).upper() for value in item.get("references", ()))
        row["sha"] = str(item.get("sha", ""))
        row["updated_at"] = str(item.get("updated_at", ""))
        row["linkKey"] = f"afl-{item.get('iid', '')}"
        row["sonarUrl"] = str(item.get("sonar_issues_url", ""))
        row["pipelineUrl"] = str(item.get("pipeline_url", ""))
        row["state"] = str(item.get("state", "")).lower()
        row["category"] = "АФЛ"
        if stage_three:
            row["rowColor"], row["textColor"] = "#f4e5e4", "#8a3532"
        elif stage_zero and sonar_count == 0 and pipeline_status == "success" and item.get("pipeline_current") is True and not item.get("sonar_error") and not item.get("pipeline_error"):
            row["rowColor"], row["textColor"] = "#fff4cf", "#705719"
        elif item.get("state") == "merged":
            row["rowColor"], row["textColor"] = "#eaf2ee", "#385849"
        row["title"] = ("⚠ " if item.get("requires_manual_rebase") else "") + row["title"]
        row["searchText"] += " " + row["pipeline"] + " " + row["sonar"]
        return row

    @staticmethod
    def _label_style_items(styles: Any) -> list[dict[str, str]]:
        result: list[dict[str, str]] = []
        for value in styles or ():
            try:
                name, background, foreground = value
            except (TypeError, ValueError):
                continue
            result.append({
                "name": str(name),
                "background": str(background),
                "foreground": str(foreground),
            })
        return result

    @staticmethod
    def _stage_marker_color(row: dict[str, Any]) -> str:
        stage = str(row.get("stage", ""))
        return next(
            (str(style.get("background", "")) for style in row.get("labelStyles", ())
             if str(style.get("name", "")) == stage),
            "",
        )

    @staticmethod
    def _aflt_references(*values: Any) -> set[str]:
        text = " ".join(str(value or "") for value in values)
        return {f"AFLT-{number}" for number in re.findall(r"AFLT-(\d+)", text, re.IGNORECASE)}

    def _rebuild_relations(self) -> None:
        linked_by_iid = {str(row.get("iid", "")): row for row in self._linked}
        linked_by_key = {str(row.get("linkKey", "")): row for row in self._linked}
        axioma_by_iid = {str(row.get("iid", "")): row for row in self._primary}
        reverse: dict[str, list[str]] = {}
        reverse_rows: dict[str, list[dict[str, Any]]] = {}
        for axioma in self._primary:
            direct_ids = {
                f"!{item.get('iid')}"
                for item in axioma.get("linked_merge_requests", ())
                if item.get("iid") is not None
            }
            references = self._aflt_references(
                axioma.get("branch"), axioma.get("title")
            )
            matches = [
                linked for linked in self._linked
                if str(linked.get("iid", "")) in direct_ids
                or references.intersection(
                    set(linked.get("references", ()))
                    | self._aflt_references(linked.get("branch"), linked.get("title"))
                )
            ]
            ids = [str(linked.get("iid", "")) for linked in matches]
            labels = [style for linked in matches for style in linked.get("labelStyles", ())]
            description = "Связано по AFLT: " + ", ".join(ids) if ids else ""
            has_authoritative_reference = bool(matches)
            related_rows: list[dict[str, Any]] = list(matches)
            axioma["completedLink"] = None
            code_info = self._code_match_info.get(str(axioma.get("linkKey", "")))
            if code_info and str(axioma.get("sha", "")) != str(code_info.get("axioma_sha", "")):
                self._code_match_info.pop(str(axioma.get("linkKey", "")), None)
                code_info = None
            if not matches and code_info:
                code_type = str(code_info.get("match_type", "code"))
                target_key = str(code_info.get("afl_id", ""))
                open_match = linked_by_key.get(target_key)
                if open_match and str(open_match.get("sha", "")) == str(code_info.get("afl_sha", "")):
                    matches = [open_match]
                    ids = [str(open_match.get("iid", ""))]
                    labels = list(open_match.get("labelStyles", ()))
                    related_rows = list(matches)
                    if code_type == "doubtful_code":
                        description = f"? Сомнительная связь по коду · {float(code_info.get('score') or 0):.0%} · {open_match.get('iid', '')}"
                    else:
                        description = f"Предполагаемая связь по коду · {float(code_info.get('score') or 0):.0%} · {open_match.get('iid', '')}"
                elif code_info.get("completedLink"):
                    completed = code_info["completedLink"]
                    if str(completed.get("sha", "")) == str(code_info.get("afl_sha", "")):
                        axioma["completedLink"] = completed
                        ids = [str(completed.get("iid", ""))]
                        labels = list(completed.get("labelStyles", ()))
                        related_rows = [completed]
                        description = f"Связано по AFLT · смержено: {completed.get('iid', '')}"
            axioma["linkedIds"] = ids
            axioma["linked"] = bool(ids or axioma.get("completedLink"))
            doubtful = bool(code_info and code_info.get("match_type") == "doubtful_code" and not has_authoritative_reference)
            if code_info and not has_authoritative_reference:
                for linked in matches:
                    evaluation = self._link_similarity.get((str(axioma.get("linkKey", "")), str(linked.get("linkKey", ""))))
                    if evaluation and evaluation.get("passed") is False:
                        doubtful = True
            axioma["doubtfulLink"] = doubtful
            axioma["linkText"] = description
            axioma["linkedLabelStyles"] = labels
            axioma["linkedRows"] = related_rows
            for linked_id in ids:
                if linked_id in linked_by_iid:
                    reverse.setdefault(linked_id, []).append(str(axioma.get("iid", "")))
                    reverse_rows.setdefault(linked_id, []).append(axioma)

        for linked in self._linked:
            ids = reverse.get(str(linked.get("iid", "")), [])
            matches = reverse_rows.get(str(linked.get("iid", "")), [])
            linked["linkedIds"] = ids
            linked["linked"] = bool(ids)
            linked["doubtfulLink"] = any(bool(axioma.get("doubtfulLink")) for axioma in matches)
            linked["linkText"] = "Связано по AFLT: " + ", ".join(ids) if ids else ""
            linked["linkedLabelStyles"] = [style for axioma in matches for style in axioma.get("labelStyles", ())]
            linked["linkedRows"] = matches
        self._refresh_selected_merge_request()

    @Slot(int)
    def selectAxioma(self, index: int) -> None:
        self._select_merge_request(self.model.row(index), self._linked, "АФЛ")

    @Slot(int)
    def selectAfl(self, index: int) -> None:
        self._select_merge_request(self.afl_model.row(index), self._primary, "Аксиомы")

    @Slot(str, int, result=int)
    def linkedCounterpartIndex(self, side: str, index: int) -> int:
        source_model, target_model = (
            (self.model, self.afl_model) if side == "axioma" else (self.afl_model, self.model)
        )
        source = source_model.row(index)
        if not source:
            return -1
        linked_ids = {str(value) for value in source.get("linkedIds", ())}
        if not linked_ids:
            return -1
        for target_index, target in enumerate(target_model._visible_rows()):
            if str(target.get("iid", "")) in linked_ids:
                return target_index
        return -1

    @Slot(str, int, result=str)
    def visibleIidAt(self, side: str, index: int) -> str:
        model = self.model if side == "axioma" else self.afl_model
        row = model.row(index)
        return str(row.get("iid", "")) if row else ""

    @Slot(str, str, result=int)
    def visibleIndexByIid(self, side: str, iid: str) -> int:
        model = self.model if side == "axioma" else self.afl_model
        return next(
            (index for index, row in enumerate(model._visible_rows()) if str(row.get("iid", "")) == iid),
            -1,
        )

    def _select_merge_request(
        self, row: dict[str, Any] | None, counterpart: list[dict[str, Any]], counterpart_name: str
    ) -> None:
        if not row:
            return
        self._selected_side = "afl" if counterpart_name == "Аксиомы" else "axioma"
        self._selected_link_key = str(row.get("linkKey", ""))
        self._update_selected_merge_request(row, counterpart, counterpart_name)

    def _refresh_selected_merge_request(self) -> None:
        if not self._selected_link_key:
            return
        if self._selected_side == "axioma":
            source, counterpart, name = self._primary, self._linked, "АФЛ"
        else:
            source, counterpart, name = self._linked, self._primary, "Аксиомы"
        row = next((item for item in source if item.get("linkKey") == self._selected_link_key), None)
        if row:
            self._update_selected_merge_request(row, counterpart, name)

    def _update_selected_merge_request(
        self, row: dict[str, Any], counterpart: list[dict[str, Any]], counterpart_name: str
    ) -> None:
        ids = set(str(value) for value in row.get("linkedIds", ()))
        linked_rows = list(row.get("linkedRows", ())) or [
            item for item in counterpart if str(item.get("iid", "")) in ids
        ]
        self._selected_label_styles = list(row.get("labelStyles", ()))
        self._related_label_styles = [style for item in linked_rows for style in item.get("labelStyles", ())]
        self._related_label_caption = f"Метки связанного MR {counterpart_name}"
        if linked_rows:
            self._relation_text = str(row.get("linkText", "Связано по AFLT"))
            self._relation_url = str(linked_rows[0].get("url", ""))
            if self._relation_text.startswith("Связано по AFLT:"):
                evaluations = []
                for item in linked_rows:
                    if str(row.get("linkKey", "")).startswith("axioma-"):
                        pair = (str(row.get("linkKey", "")), str(item.get("linkKey", "")))
                    else:
                        pair = (str(item.get("linkKey", "")), str(row.get("linkKey", "")))
                    evaluation = self._link_similarity.get(pair)
                    if evaluation:
                        if evaluation.get("passed") is None:
                            evaluations.append("оценка кода недоступна")
                        else:
                            evaluations.append(
                                f"код {float(evaluation.get('score') or 0):.0%} "
                                f"({evaluation.get('common_files', 0)} файлов, "
                                f"{evaluation.get('exact_files', 0)} точных)"
                            )
                if evaluations:
                    self._relation_text += " · " + "; ".join(evaluations)
        elif counterpart:
            self._relation_text = f"Связанный MR в пространстве {counterpart_name} не найден по AFLT"
            self._relation_url = ""
        else:
            self._relation_text = f"Список MR {counterpart_name} ещё не загружен"
            self._relation_url = ""
        self.selectionChanged.emit()

    def _start_code_matching(self) -> None:
        config = self.config
        if not config or not config.linked_gitlab or not self._primary:
            return
        if self._code_match_thread and self._code_match_thread.is_alive():
            self._code_match_rerun_requested = True
            return
        axioma_mrs = []
        for row in self._primary:
            iid = str(row.get("iid", "")).lstrip("!")
            axioma_mrs.append({
                **row,
                "iid": int(iid) if iid.isdigit() else 0,
                "row_id": str(row.get("linkKey", f"axioma-{iid}")),
                "linked_ids": [
                    f"afl-{str(value).lstrip('!')}" for value in row.get("linkedIds", ())
                ],
            })
        afl_mrs = []
        for row in self._linked:
            iid = str(row.get("iid", "")).lstrip("!")
            afl_mrs.append({
                **row,
                "iid": int(iid) if iid.isdigit() else 0,
                "row_id": str(row.get("linkKey", f"afl-{iid}")),
            })
        self._code_match_rerun_requested = False
        self._code_match_thread = threading.Thread(
            target=self._code_matching_worker,
            args=(config, axioma_mrs, afl_mrs),
            daemon=True,
            name="mr-guard-link-matcher",
        )
        self._code_match_thread.start()

    def _code_matching_worker(
        self, config: ServiceConfig, axioma_mrs: list[dict[str, Any]], afl_mrs: list[dict[str, Any]]
    ) -> None:
        try:
            linked_config = config.linked_gitlab
            if not linked_config:
                return
            source_project = next(
                project for project in config.projects
                if project.project_id == linked_config.source_project_id
            )
            axioma_client = GitLabClient(
                source_project, get_project_token(source_project), timeout_seconds=8, max_attempts=1
            )
            afl_client = GitLabClient(
                linked_config, get_project_token(linked_config), timeout_seconds=8, max_attempts=1
            )
            completed_all = afl_client.list_recent_completed_linked_mrs(linked_config.label, limit=100)
            completed = limit_completed_candidates(axioma_mrs, completed_all, days=45, limit=30)
            completed = afl_client.enrich_completed_mr_references(completed)
            matches = find_code_matches(
                axioma_mrs, afl_mrs + completed, axioma_client, afl_client, self._link_match_cache
            )
            self.events.put(("code_matches", {"matches": matches, "completed": completed}))
            evaluation_mrs = [dict(item) for item in axioma_mrs]
            open_ids = {str(item.get("row_id", "")) for item in afl_mrs}
            for match in matches:
                if match.get("afl_id") not in open_ids or match.get("match_type") == "reference":
                    continue
                candidate = next((item for item in evaluation_mrs if item.get("row_id") == match.get("axioma_id")), None)
                if candidate is not None and match.get("afl_id") not in candidate["linked_ids"]:
                    candidate["linked_ids"].append(match["afl_id"])
            evaluations = evaluate_linked_code_similarity(
                evaluation_mrs, afl_mrs, axioma_client, afl_client, self._link_match_cache
            )
            self.events.put(("link_similarity", {"evaluations": evaluations}))
        except Exception as error:
            LOGGER.warning("Background cross-repository MR matching failed: %s", error)
            self.events.put(("code_match_error", {"error": str(error)}))
        finally:
            self.events.put(("code_match_worker_finished", {}))

    def _apply_code_matches(self, payload: dict[str, Any]) -> None:
        current_axioma = {str(row.get("linkKey", "")): row for row in self._primary}
        current_afl = {str(row.get("linkKey", "")): row for row in self._linked}
        completed_by_id: dict[str, dict[str, Any]] = {}
        for item in payload.get("completed", ()):
            key = f"afl-completed-{item.get('iid', '')}"
            completed_by_id[key] = {
                "iid": f"!{item.get('iid', '')}",
                "title": str(item.get("title", "")),
                "url": str(item.get("web_url", "")),
                "sha": str(item.get("sha", "")),
                "state": "merged",
                "labelStyles": self._label_style_items(item.get("label_styles", ())),
                "labels": ", ".join(str(value) for value in item.get("labels", ())),
                "linkKey": key,
            }
        for match in payload.get("matches", ()):
            axioma = current_axioma.get(str(match.get("axioma_id", "")))
            if not axioma or str(axioma.get("sha", "")) != str(match.get("axioma_sha", "")):
                continue
            # A direct AFLT match is authoritative; code matching is supplemental.
            if axioma.get("linkedIds"):
                continue
            afl_id = str(match.get("afl_id", ""))
            target = current_afl.get(afl_id) or completed_by_id.get(afl_id)
            if not target or str(target.get("sha", "")) != str(match.get("afl_sha", "")):
                continue
            info = dict(match)
            if afl_id in completed_by_id:
                info["completedLink"] = target
            self._code_match_info[str(axioma.get("linkKey", ""))] = info

    def _apply_link_similarity(self, payload: dict[str, Any]) -> None:
        axioma_by_key = {str(row.get("linkKey", "")): row for row in self._primary}
        afl_by_key = {str(row.get("linkKey", "")): row for row in self._linked}
        for evaluation in payload.get("evaluations", ()):
            axioma_key = str(evaluation.get("axioma_id", ""))
            afl_key = str(evaluation.get("afl_id", ""))
            axioma = axioma_by_key.get(axioma_key)
            afl = afl_by_key.get(afl_key)
            if not axioma or not afl:
                continue
            if str(axioma.get("sha", "")) != str(evaluation.get("axioma_sha", "")):
                continue
            if str(afl.get("sha", "")) != str(evaluation.get("afl_sha", "")):
                continue
            self._link_similarity[(axioma_key, afl_key)] = dict(evaluation)

    def _restart_pending_code_match(self) -> None:
        if not self._code_match_rerun_requested:
            return
        if self._code_match_thread and self._code_match_thread.is_alive():
            QTimer.singleShot(100, self._restart_pending_code_match)
            return
        self._code_match_rerun_requested = False
        self._start_code_matching()

    @staticmethod
    def _make_row(*, project: str, iid: Any, title: str, author: str, state: str, labels: str, category: str, branch: str, url: str, state_key: str, description: str = "") -> dict[str, Any]:
        label_values = [value.strip() for value in labels.split(",") if value.strip()]
        numbered = []
        for value in label_values:
            match = re.match(r"^\s*(\d+(?:\.\d+)?)\s*[-–—]", value)
            if match:
                numbered.append((float(match.group(1)), value))
        stage = max(numbered, key=lambda item: item[0])[1] if numbered else ("!Расширение" if "!Расширение" in label_values else category or "Без этапа")
        state_text = {"opened": "Открыт", "merged": "Объединён", "closed": "Закрыт"}.get(state, state or "—")
        task_ids = sorted(set(re.findall(r"\b[A-Z][A-Z0-9]+-\d+\b", " ".join((title, branch, description)), re.IGNORECASE)))
        task = ", ".join(task_ids)
        iid_text = f"!{iid}"
        return {
            "iid": iid_text, "task": task or "—", "title": title, "author": author or "—",
            "stage": stage, "gitlabState": state_text, "project": project, "branch": branch,
            "url": url, "stateKey": state_key,
            "category": category, "labels": labels, "pipeline": "", "sonar": "", "status": "", "check": "",
            "rowColor": "#ffffff", "textColor": "#33445d",
            "pipelineColor": "#66727d", "sonarColor": "#66727d",
            "sonarUrl": "",
            "searchText": " ".join((iid_text, task, title, author, branch, project, labels, description)),
        }

    def _runner_command(self, merge_request_url: str) -> tuple[list[str], dict[str, str]]:
        override = os.environ.get("AXIOMA_MR_REVIEW_SCRIPT", "").strip()
        local_install = (APP_DIR / "Install-LocalRuntime.ps1").is_file()
        script_candidates = [APP_DIR / "runner" / "review-mr-axioma.ps1"]
        if override and not local_install:
            script_candidates.insert(0, Path(override))
        if not local_install:
            script_candidates.append(Path.home() / "Scripts" / "review-mr-axioma.ps1")
        script = next((candidate for candidate in script_candidates if candidate.is_file()), None)
        if script is None:
            raise RuntimeError(self._diagnosis("Не найден скрипт ревью-раннера.", "Проверьте установку приложения. Укажите полный путь в AXIOMA_MR_REVIEW_SCRIPT; для исходного запуска скопируйте runner/review-mr-axioma.ps1 в ~/Scripts."))

        powershell_override = os.environ.get("AXIOMA_MR_POWERSHELL", "").strip()
        local_pwsh = APP_DIR / "tools" / "powershell" / "pwsh.exe"
        if local_install:
            powershell_candidates = [local_pwsh]
        else:
            powershell_candidates = [Path(powershell_override)] if powershell_override else []
            powershell_candidates.extend(filter(None, (Path(shutil.which("pwsh")) if shutil.which("pwsh") else None, Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "PowerShell/7/pwsh.exe", Path.home() / "AppData/Local/Programs/PowerShell/7/pwsh.exe")))
        powershell_path = next((candidate for candidate in powershell_candidates if candidate.is_file()), None)
        if powershell_path is None:
            raise RuntimeError(self._diagnosis("Не найден PowerShell 7 (pwsh).", "Установите PowerShell 7 и перезапустите MR Guard либо задайте AXIOMA_MR_POWERSHELL полным путём к pwsh.exe."))
        powershell = str(powershell_path)

        bsl_jar = os.environ.get("AXIOMA_MR_BSL_JAR", "").strip()
        candidates = [Path(bsl_jar)] if bsl_jar else []
        candidates.extend((APP_DIR / "dependencies" / "bsl-language-server-1.1.0-rc.9-exec.jar", Path.home() / "AppData/Roaming/Code/User/globalStorage/1c-syntax.language-1c-bsl/bsl-language-server/v1.1.0-rc.9/bsl-language-server/app/bsl-language-server-1.1.0-rc.9-exec.jar"))
        jar = next((path for path in candidates if path.is_file()), None)
        if not jar:
            raise RuntimeError(self._diagnosis("Не найден BSL Language Server JAR.", "Проверьте AXIOMA_MR_BSL_JAR или установите BSL Language Server 1.1.0-rc.9; runner должен получить путь к exec JAR."))

        local_java = [str(path) for path in (APP_DIR / "tools" / "java").glob("**/bin/java.exe")]
        if local_install:
            java_candidates = local_java
        else:
            java_candidates = [os.environ.get("AXIOMA_MR_JAVA_PATH", "").strip(), shutil.which("java") or "", *local_java]
            for base in (Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Microsoft/jdk-21.0.13", Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Eclipse Adoptium/jdk-21.0.13", Path.home() / "Tools/temurin-21.0.13-jre"):
                java_candidates.append(str(base / "bin/java.exe"))
        java, java_version = self._find_java21(java_candidates)
        if not java:
            version_note = f"\nНайдена только неподдерживаемая версия: {java_version}." if java_version else ""
            raise RuntimeError(self._diagnosis(f"Не найдена подходящая Java для BSL Language Server.{version_note}", "Установите Java 21 или новее и задайте AXIOMA_MR_JAVA_PATH на java.exe либо добавьте java в PATH."))

        project = os.environ.get("AXIOMA_MR_PROJECT_ROOT", "").strip()
        project_path = Path(project).expanduser() if project else None
        if not project_path or not project_path.is_dir() or not StartupEnvironment._is_git_checkout(project_path):
            raise RuntimeError(self._diagnosis(f"Не найдена локальная Git-рабочая копия проекта для EDT-ревью: {project or '(путь не задан)'}", "Укажите AXIOMA_MR_PROJECT_ROOT на Git checkout, открытый в EDT. Для обзора только BSL LS можно запустить runner вручную с -SkipEdt."))
        bsl_profile = APP_DIR / "runner" / "bsl-language-server.json"
        if not bsl_profile.is_file():
            raise RuntimeError(self._diagnosis(f"Не найден встроенный профиль BSL LS: {bsl_profile}", "Восстановите файл runner/bsl-language-server.json из дистрибутива приложения или обновите приложение."))
        command = [powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script), merge_request_url, "-SkipCertificateValidation", "-ConfirmEdtReview", "-BslJarPath", str(jar), "-JavaPath", java, "-BslConfigPath", str(bsl_profile)]
        if project:
            command.extend(("-ProjectRoot", project))
        env = os.environ.copy()
        active_config = self._get_active_config()
        if active_config and active_config.projects:
            requested = urlsplit(merge_request_url)
            axioma_project = next(
                (
                    item for item in active_config.projects
                    if urlsplit(item.base_url).hostname == requested.hostname
                    and urlsplit(item.base_url).port == requested.port
                ),
                active_config.projects[0],
            )
            env["AXIOMA_MR_AXIOMA_GITLAB_URL"] = axioma_project.base_url
            env["AXIOMA_MR_AXIOMA_PROJECT_ID"] = axioma_project.project_id
            env["AXIOMA_MR_AXIOMA_PROJECT_PATH"] = axioma_project.project_path
            if active_config.linked_gitlab:
                env["AXIOMA_MR_AFL_GITLAB_URL"] = active_config.linked_gitlab.base_url
                env["AXIOMA_MR_AFL_PROJECT_ID"] = active_config.linked_gitlab.project_id
        env["AXIOMA_MR_PROJECT_ROOT"] = project
        env["PYTHONUTF8"] = "1"
        return command, env

    @staticmethod
    def _find_java21(candidates: list[str]) -> tuple[str, str]:
        seen: set[str] = set()
        found_version = ""
        for candidate in candidates:
            if not candidate:
                continue
            path = Path(candidate)
            if not path.is_file() or str(path).casefold() in seen:
                continue
            seen.add(str(path).casefold())
            try:
                probe = subprocess.run([str(path), "-version"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=8, check=False)
            except (OSError, subprocess.TimeoutExpired):
                continue
            output = probe.stdout + "\n" + probe.stderr
            match = re.search(r'(?i)version\s+"(?P<major>\d+)(?:\.(?P<minor>\d+))?', output)
            if not match:
                continue
            major = int(match.group("major"))
            found_version = f"Java {major}"
            if major >= 21:
                return str(path), found_version
        return "", found_version

    def _run_runner_worker(self, command: list[str], env: dict[str, str]) -> None:
        try:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace", bufsize=1, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0, env=env)
            output: list[str] = []
            assert process.stdout is not None
            for line in process.stdout:
                clean = line.rstrip("\r\n")
                output.append(clean)
                self.eventSignal.emit("runner_line", clean)
            return_code = process.wait()
            if return_code == 0:
                self.eventSignal.emit("runner_done", "Ревью завершилось успешно.")
            else:
                explanation = self._diagnose_runner_return(return_code, output)
                self.eventSignal.emit("runner_error", explanation)
        except OSError as error:
            self.eventSignal.emit("runner_error", self._diagnose_os_error(error))
        except Exception as error:
            self.eventSignal.emit("runner_error", self._diagnosis(f"Ошибка запуска раннера: {type(error).__name__}: {error}", "Проверьте журнал приложения и пути к PowerShell, Java, BSL Language Server и скрипту раннера."))

    def _diagnose_runner_return(self, return_code: int, output: list[str]) -> str:
        text = "\n".join(output)
        patterns: tuple[tuple[str, str, str], ...] = (
            (r"(?i)Missing GitLab token|GITLAB_AXIOMA_API_TOKEN is not available", "Не настроен токен GitLab Аксиомы.", "Задайте пользовательскую переменную GITLAB_AXIOMA_API_TOKEN с токеном, имеющим доступ к API проекта.") ,
            (r"(?i)(401|403|unauthorized|forbidden)", "GitLab отказал в доступе.", "Проверьте срок действия токена, его права read_api/api и доступ пользователя к проекту MR."),
            (r"(?i)Java.*(not found|не найдена)|requires Java|UnsupportedClassVersionError", "Java недоступна или её версия не подходит.", "Установите Java 21+, затем проверьте AXIOMA_MR_JAVA_PATH и перезапустите приложение."),
            (r"(?i)(EDT MCP.*failed|EDT MCP.*недоступ|project.*not loaded|build jobs did not settle)", "Не завершилась EDT-валидация.", "Убедитесь, что EDT Companion запущен, нужный проект загружен, сборка не выполняется параллельно, а рабочая копия чистая."),
            (r"(?i)(SSL|TLS|certificate|CERTIFICATE_VERIFY_FAILED)", "Не удалось установить TLS-соединение.", "Проверьте доступ к внутреннему GitLab/VPN и сертификат. Отключайте проверку сертификата только в доверенной сети."),
            (r"(?i)(timed out|timeout|connection refused|name resolution|actively refused)", "Недоступен сетевой сервис или превышено время ожидания.", "Проверьте VPN и доступность GitLab, EDT MCP и Tracker; повторите запуск после восстановления соединения."),
            (r"(?i)(dirty|uncommitted|working tree.*not clean|незакоммичен)", "Раннер остановился из-за незакоммиченных изменений.", "Сохраните изменения, зафиксируйте их или используйте чистую рабочую копию, затем повторите ревью."),
            (r"(?i)(bsl-language-server.*(error|failed)|unable to access jarfile|no main manifest)", "Не запустился BSL Language Server.", "Проверьте целостность JAR и Java 21+, затем укажите правильный файл через AXIOMA_MR_BSL_JAR."),
        )
        cause, solution = next(((cause, solution) for pattern, cause, solution in patterns if re.search(pattern, text)), ("Раннер завершился с ошибкой.", "Откройте лог запуска ниже и проверьте последние сообщения. Если причина не очевидна, передайте этот фрагмент сопровождающему MR Guard."))
        tail = "\n".join(output[-35:]) or "Раннер не вывел диагностический текст."
        return self._diagnosis(f"{cause}\nКод завершения: {return_code}\n\nПоследний вывод раннера:\n{tail}", solution)

    @staticmethod
    def _diagnose_os_error(error: OSError) -> str:
        if isinstance(error, FileNotFoundError):
            cause, solution = "Операционная система не нашла исполняемый файл или указанный путь.", "Повторно проверьте AXIOMA_MR_POWERSHELL, путь к скрипту, Java и JAR BSL LS."
        elif isinstance(error, PermissionError):
            cause, solution = "Операционная система запретила запуск файла.", "Проверьте права на чтение и запуск pwsh.exe, скрипта раннера и Java; при необходимости снимите блокировку загруженного файла."
        elif os.name == "nt" and getattr(error, "winerror", None) == 193:
            cause, solution = "Указанный файл не является исполняемым файлом Windows.", "Укажите путь к pwsh.exe, а не к каталогу или скрипту .ps1; сам .ps1 передавайте через параметр -File."
        else:
            cause, solution = f"Не удалось создать процесс раннера: {error}", "Проверьте пути и права запуска. Для деталей откройте журнал MR Guard."
        return MrGuardBridge._diagnosis(cause, solution)

    @staticmethod
    def _diagnosis(cause: str, solution: str) -> str:
        return f"Причина\n{cause}\n\nЧто сделать\n{solution}"

    @staticmethod
    def _explain_config_error(error: Exception) -> str:
        if isinstance(error, FileNotFoundError):
            return f"Не найден конфигурационный файл. Откройте config.toml или укажите его через --config.\n\nПодробности: {error}"
        if isinstance(error, PermissionError):
            return f"Нет доступа к конфигурационному файлу. Проверьте права чтения.\n\nПодробности: {error}"
        return f"Конфигурация повреждена или содержит неподдерживаемые параметры. Проверьте синтаксис TOML, адреса GitLab и обязательные поля.\n\nПодробности: {type(error).__name__}: {error}"

    @staticmethod
    def _explain_service_error(error: Exception) -> str:
        message = str(error)
        if "Missing GitLab token" in message:
            return f"Не задан токен GitLab. Установите пользовательскую переменную из настройки token_env в config.toml.\n\nПодробности: {message}"
        if isinstance(error, PermissionError):
            return f"Нет доступа к базе состояния или логу. Проверьте права записи в каталог приложения.\n\nПодробности: {message}"
        if isinstance(error, OSError):
            return f"Ошибка сети или локального файла. Проверьте VPN, адрес/порт GitLab, TLS-сертификат и доступ к базе SQLite.\n\nПодробности: {type(error).__name__}: {message}"
        return f"Опрос не завершился. Проверьте настройки проекта и журнал mr_guard.log.\n\nПодробности: {type(error).__name__}: {message}"

    def _set_status(self, status: str, detail: str) -> None:
        self._status, self._detail = status, detail
        self.statusChanged.emit()

    def _set_runner(self, status: str, error: str, log: str) -> None:
        self._runner_status, self._runner_error, self._runner_log = status, error, log
        self._runner_running = status.startswith(("Запускаю", "Выполняется"))
        self.runnerChanged.emit()

    @Slot(str, object)
    def _runner_event(self, name: str, payload: object) -> None:
        if name == "runner_line":
            self._runner_log = (self._runner_log + str(payload) + "\n")[-20000:]
            self.runnerChanged.emit()
        elif name == "runner_done":
            self._set_runner("Ревью завершилось", "", self._runner_log)
        elif name == "runner_error":
            self._set_runner("Ревью завершилось с ошибкой", str(payload), self._runner_log)


def main() -> None:
    parser = argparse.ArgumentParser(description="Axioma MR Guard · Qt Quick")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    parser.add_argument("--smoke-test", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    log_path = APP_DIR / "data" / "mr_guard.log"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s [%(threadName)s] %(name)s: %(message)s", handlers=[RotatingFileHandler(log_path, maxBytes=2_000_000, backupCount=4, encoding="utf-8")], force=True)
    app = QGuiApplication(sys.argv[:1])
    app.setApplicationName("Axioma MR Guard")
    bridge = MrGuardBridge(args.config)
    environment_manager = StartupEnvironment(APP_DIR, args.config)
    update_manager = GitUpdater(APP_DIR)
    bridge.eventSignal.connect(bridge._runner_event)
    engine = QQmlApplicationEngine()
    engine.rootContext().setContextProperty("backend", bridge)
    engine.rootContext().setContextProperty("mrModel", bridge.model)
    engine.rootContext().setContextProperty("aflModel", bridge.afl_model)
    engine.rootContext().setContextProperty("updateManager", update_manager)
    engine.rootContext().setContextProperty("environmentManager", environment_manager)
    qml_path = Path(__file__).resolve().parent / "qml" / "main.qml"
    engine.load(QUrl.fromLocalFile(str(qml_path)))
    if not engine.rootObjects():
        raise RuntimeError(f"Qt Quick не смог загрузить интерфейс: {qml_path}")
    update_manager.restartRequested.connect(app.quit)
    QTimer.singleShot(300, environment_manager.checkNow)
    if args.smoke_test:
        QTimer.singleShot(1800, app.quit)
    elif os.environ.get("AXIOMA_MR_GUARD_TEST_MODE") != "1":
        QTimer.singleShot(1500, update_manager.checkNow)
        update_timer = QTimer()
        update_timer.setInterval(3 * 60 * 60 * 1000)
        update_timer.timeout.connect(update_manager.checkNow)
        update_timer.start()
    raise SystemExit(app.exec())


if __name__ == "__main__":
    main()
