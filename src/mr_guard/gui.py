from __future__ import annotations

import argparse
import json
import logging
from logging.handlers import RotatingFileHandler
import os
import re
import queue
import shutil
import subprocess
import tempfile
import threading
import time
import tkinter as tk
import webbrowser
from pathlib import Path
from tkinter import messagebox, ttk
from typing import Any

from .config import ProjectConfig, ServiceConfig, get_project_token, load_config
from .code_matcher import evaluate_linked_code_similarity, find_code_matches, limit_completed_candidates
from .gitlab import GitLabClient
from .mr_checks import run_mr_checks
from .service import PollingService
from .sonarqube import SonarQubeClient, get_sonarqube_token
from .yandex_tracker import YandexTrackerClient
from .tracker_automation import apply_manual_tracker_fields, apply_tracker_automation

try:
    import winsound
except ImportError:  # pragma: no cover - non-Windows fallback
    winsound = None

APP_DIR = Path(__file__).resolve().parents[2]
DEFAULT_CONFIG = APP_DIR / "config.toml"
EXAMPLE_CONFIG = APP_DIR / "config.example.toml"
LOGGER = logging.getLogger("mr_guard.gui")
CHECK_OPTIONS = (
    ("mr_title", "Заголовок MR соответствует формату feature/<код задачи> <описание>"),
    ("branch_name", "Имя ветки соответствует формату feature/<код задачи>_<описание>"),
    ("milestone", "Указан milestone релиза"),
    ("audit_label", "Есть целевая метка передачи на аудит"),
    ("pipeline", "Pipeline последнего коммита завершился успешно"),
    ("tested_after_change", "Успешный pipeline относится к текущему коммиту"),
    ("sonar_gate", "Quality Gate SonarQube пройден"),
    ("sonar_issues", "Нет открытых замечаний SonarQube"),
    ("discussions", "Нет неразрешённых обсуждений в MR"),
    ("rebase", "Нет конфликта, требующего ручного rebase"),
    ("squash", "Нет лишних коммитов (рекомендация squash)"),
    ("tracker", "Задачи в Yandex Tracker переведены в «Код-ревью» и связаны с задачей ветки"),
)


class MrGuardWindow:
    def __init__(self, root: tk.Tk, config_path: Path) -> None:
        self.root = root
        self.config_path = config_path
        self.events: queue.Queue[tuple[str, Any]] = queue.Queue()
        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self.worker: threading.Thread | None = None
        self.close_requested = False
        self.close_deadline: float | None = None
        self.next_poll_deadline: float | None = None
        self.last_countdown_display: int | None = None
        self.project_rows: list[dict[str, Any]] = []
        self.selected_project = -1
        self.total_items = 0
        self.done_items = 0
        self.pass_count = 0
        self.fail_count = 0
        self.skip_count = 0
        self.extension_count = 0
        self.transfer_count = 0
        self.last_poll_text = "Ещё не запускался"
        self.last_cycle_errors: list[str] = []
        self.config_source = config_path
        self.link_match_cache: dict[tuple[str, str, str, str], dict[str, Any]] = {}
        self.code_match_thread: threading.Thread | None = None
        self.code_match_rerun_requested = False
        self.code_match_info: dict[str, dict[str, Any]] = {}
        self.link_similarity: dict[tuple[str, str], dict[str, Any]] = {}
        self.active_config: ServiceConfig | None = None
        self.check_vars: dict[str, tk.BooleanVar] = {}
        self.check_initial_values: dict[str, bool] = {key: False for key, _label in CHECK_OPTIONS}
        self.check_statuses: dict[tuple[str, str], tuple[str, tuple[dict[str, str], ...]]] = {}
        self.check_thread: threading.Thread | None = None
        self.review_thread: threading.Thread | None = None
        self.review_cancel = threading.Event()
        self.review_dialog: tk.Toplevel | None = None
        self.review_status: ttk.Label | None = None
        self.review_timer_label: ttk.Label | None = None
        self.review_started_at: float | None = None
        self.review_timer_after: str | None = None
        self.review_log: tk.Text | None = None
        self.review_report: tk.Text | None = None
        self.review_annotation_upload_button: ttk.Button | None = None
        self.review_annotation_status: ttk.Label | None = None
        self.review_annotations_path: str = ""
        self.review_progress: ttk.Progressbar | None = None
        self.review_stop_button: ttk.Button | None = None
        self.review_summary: ttk.Label | None = None
        self.review_result_summary: ttk.Label | None = None
        self.review_tabs: ttk.Notebook | None = None
        self.review_report_tab: ttk.Frame | None = None
        self.afl_alert_conditions: dict[str, set[str]] = {}

        self._configure_window()
        self._configure_styles()
        self._load_initial_config()
        self._build_ui()
        self._refresh_project_list()
        if self.project_rows:
            self.project_list.selection_set(0)
            self._select_project()

        self.root.after(100, self._drain_events)
        self.root.protocol("WM_DELETE_WINDOW", self._request_close)
        self.root.bind("<F5>", self._on_f5)

    def _configure_window(self) -> None:
        self.root.title("Axioma MR Guard")
        self.root.geometry("1320x900")
        self.root.minsize(1050, 720)
        self.root.configure(background="#f2f5f9")

    def _configure_styles(self) -> None:
        style = ttk.Style(self.root)
        if "clam" in style.theme_names():
            style.theme_use("clam")
        style.configure("TFrame", background="#f2f5f9")
        style.configure("Card.TFrame", background="#ffffff", relief="flat")
        style.configure("TLabel", background="#f2f5f9", foreground="#1f2a3d", font=("Segoe UI", 10))
        style.configure("Card.TLabel", background="#ffffff", foreground="#1f2a3d", font=("Segoe UI", 10))
        style.configure("Muted.TLabel", foreground="#6c788b", font=("Segoe UI", 9))
        style.configure("CardMuted.TLabel", background="#ffffff", foreground="#6c788b", font=("Segoe UI", 9))
        style.configure("Title.TLabel", background="#162238", foreground="#ffffff", font=("Segoe UI Semibold", 19))
        style.configure("Subtitle.TLabel", background="#162238", foreground="#b9c6d8", font=("Segoe UI", 10))
        style.configure("MetricValue.TLabel", background="#ffffff", foreground="#17243a", font=("Segoe UI Semibold", 20))
        style.configure("MetricName.TLabel", background="#ffffff", foreground="#778397", font=("Segoe UI", 9))
        style.configure("TButton", font=("Segoe UI Semibold", 9), padding=(12, 7))
        style.configure("Accent.TButton", background="#3157d5", foreground="#ffffff")
        style.map("Accent.TButton", background=[("active", "#2447bc"), ("disabled", "#aab7de")])
        style.configure("Danger.TButton", foreground="#a52d35")
        style.configure("Treeview", rowheight=30, font=("Segoe UI", 9), background="#ffffff", fieldbackground="#ffffff")
        style.configure("Treeview.Heading", font=("Segoe UI Semibold", 9), background="#eaf0f7")
        style.configure("TNotebook", background="#f2f5f9", borderwidth=0)
        style.configure("TNotebook.Tab", padding=(15, 8), font=("Segoe UI Semibold", 9))
        style.configure("Horizontal.TProgressbar", troughcolor="#e4eaf2", background="#3157d5")

    def _load_initial_config(self) -> None:
        source = self.config_path if self.config_path.exists() else EXAMPLE_CONFIG
        self.config_source = source
        try:
            config = load_config(source)
        except Exception as error:
            self.project_rows = [self._blank_project()]
            self.poll_interval_var = tk.IntVar(value=120)
            self.database_var = tk.StringVar(value="./data/mr_guard.sqlite3")
            self.log_level_var = tk.StringVar(value="INFO")
            self.linked_gitlab_settings = {
                "name": "customer-kaz",
                "source_project_id": "1",
                "base_url": "http://afl-gitlab.afl.lan",
                "project_id": "3",
                "token_env": "GITLAB_TOKEN",
                "label": "ФН КАЗ",
            }
            self.tracker_settings = {
                "token_env": "YANDEX_TRACKER_TOKEN",
                "organization_id": "",
                "organization_header": "X-Org-ID",
                "branch_task_field": "",
                "expected_status": "Код-ревью",
                "atp_field_id": "66fa68cc2cb88d0a1c87c931--atp",
                "release_field_id": "releaseVersion",
                "release_label_pattern": r"(?:^|\D)(\d{3})$",
            }
            self.tracker_auto_atp_initial = False
            self.tracker_auto_release_initial = False
            self.notify_afl_stage3_initial = True
            self.notify_afl_needs_attention_initial = True
            self._initial_error = str(error)
            return

        self.project_rows = [self._project_to_dict(project) for project in config.projects]
        self.poll_interval_var = tk.IntVar(value=config.poll_interval_seconds)
        self.database_var = tk.StringVar(value=str(config.database_path))
        self.log_level_var = tk.StringVar(value=config.log_level)
        linked = config.linked_gitlab
        self.linked_gitlab_settings = (
            {
                "name": linked.name,
                "source_project_id": linked.source_project_id,
                "base_url": linked.base_url,
                "project_id": linked.project_id,
                "token_env": linked.token_env,
                "label": linked.label,
            }
            if linked
            else {"name": "", "source_project_id": "", "base_url": "", "project_id": "", "token_env": "", "label": ""}
        )
        tracker = config.tracker
        self.tracker_settings = {
            "token_env": tracker.token_env if tracker else "YANDEX_TRACKER_TOKEN",
            "organization_id": tracker.organization_id if tracker else "",
            "organization_header": tracker.organization_header if tracker else "X-Org-ID",
            "branch_task_field": tracker.branch_task_field if tracker else "",
            "expected_status": tracker.expected_status if tracker else "Код-ревью",
            "atp_field_id": tracker.atp_field_id if tracker else "66fa68cc2cb88d0a1c87c931--atp",
            "release_field_id": tracker.release_field_id if tracker else "releaseVersion",
            "release_label_pattern": tracker.release_label_pattern if tracker else r"(?:^|\D)(\d{3})$",
        }
        self.tracker_auto_atp_initial = tracker.auto_set_atp if tracker else False
        self.tracker_auto_release_initial = tracker.auto_set_release if tracker else False
        self.notify_afl_stage3_initial = config.notify_afl_stage3
        self.notify_afl_needs_attention_initial = config.notify_afl_needs_attention
        self.check_initial_values = {
            key: bool((config.checks_enabled or {}).get(key, False)) for key, _label in CHECK_OPTIONS
        }
        self._initial_error = ""

    @staticmethod
    def _project_to_dict(project: ProjectConfig) -> dict[str, Any]:
        return {
            "name": project.name,
            "base_url": project.base_url,
            "project_id": project.project_id,
            "token_env": project.token_env,
            "verify_tls": project.verify_tls,
            "ca_bundle": project.ca_bundle or "",
            "audit_labels": "; ".join(project.audit_labels),
            "extension_label": project.extension_label,
            "failure_label": project.failure_label,
            "display_status_limit": project.display_status_limit,
            "title_pattern": project.title_pattern.pattern,
            "title_error_message": project.title_error_message,
        }

    @staticmethod
    def _blank_project() -> dict[str, Any]:
        return {
            "name": "axioma-uh",
            "base_url": "https://192.168.202.254:444",
            "project_id": "1",
            "token_env": "GITLAB_AXIOMA_API_TOKEN",
            "verify_tls": True,
            "ca_bundle": "",
            "audit_labels": "2 - Аудит",
            "extension_label": "!Расширение",
            "failure_label": "3- Аудит не пройден",
            "display_status_limit": 6.5,
            "title_pattern": "^feature/AFLT-[0-9]+_.+$",
            "title_error_message": "Заголовок MR не соответствует шаблону",
        }

    def _build_ui(self) -> None:
        header = tk.Frame(self.root, background="#162238", padx=24, pady=17)
        header.pack(fill="x")
        title_box = tk.Frame(header, background="#162238")
        title_box.pack(side="left", fill="y")
        ttk.Label(title_box, text="Axioma MR Guard", style="Title.TLabel").pack(anchor="w")
        ttk.Label(
            title_box,
            text="Предаудитные проверки MR · GitLab polling service",
            style="Subtitle.TLabel",
        ).pack(anchor="w", pady=(3, 0))
        self.header_status = tk.Label(
            header,
            text="●  ОСТАНОВЛЕН",
            background="#25344c",
            foreground="#d0d9e6",
            font=("Segoe UI Semibold", 9),
            padx=13,
            pady=8,
        )
        self.header_status.pack(side="right", anchor="center")

        self.notebook = ttk.Notebook(self.root)
        self.notebook.pack(fill="both", expand=True, padx=18, pady=(14, 18))
        self.monitor_tab = ttk.Frame(self.notebook, padding=16)
        self.settings_tab = ttk.Frame(self.notebook, padding=16)
        self.notebook.add(self.monitor_tab, text="  Мониторинг  ")
        self.notebook.add(self.settings_tab, text="  Настройки  ")
        self._build_monitor_tab()
        self._build_settings_tab()

        if self._initial_error:
            self.root.after(
                250,
                lambda: messagebox.showwarning(
                    "Конфигурация не загружена",
                    f"Не удалось прочитать конфигурацию:\n{self._initial_error}\n\n"
                    "Можно заполнить настройки вручную и сохранить их.",
                    parent=self.root,
                ),
            )

    def _build_monitor_tab(self) -> None:
        controls = ttk.Frame(self.monitor_tab)
        controls.pack(fill="x", pady=(0, 12))
        self.start_button = ttk.Button(controls, text="▶  Запустить", style="Accent.TButton", command=self.start_service)
        self.start_button.pack(side="left")
        self.stop_button = ttk.Button(controls, text="■  Остановить", command=self.stop_service, state="disabled")
        self.stop_button.pack(side="left", padx=(8, 0))
        self.check_button = ttk.Button(controls, text="↻  Проверить сейчас", command=self.check_now)
        self.check_button.pack(side="left", padx=(8, 0))
        ttk.Button(controls, text="⚙  Настройки", command=lambda: self.notebook.select(self.settings_tab)).pack(side="right")

        summary = ttk.Frame(self.monitor_tab)
        summary.pack(fill="x", pady=(0, 12))
        self.metric_total = self._metric_card(summary, "MR в отслеживании", "0")
        self.metric_pass = self._metric_card(summary, "Проверка пройдена", "0")
        self.metric_fail = self._metric_card(summary, "Есть замечания", "0")
        self.metric_skip = self._metric_card(summary, "Без метки аудита", "0")
        self.metric_extension = self._metric_card(summary, "Расширения", "0")
        self.metric_transfer = self._metric_card(summary, "К переносу · 6", "0")
        self.metric_last = self._metric_card(summary, "Последний опрос", "—")

        progress_card = ttk.Frame(self.monitor_tab, style="Card.TFrame", padding=(14, 12))
        progress_card.pack(fill="x", pady=(0, 12))
        progress_header = ttk.Frame(progress_card, style="Card.TFrame")
        progress_header.pack(fill="x")
        self.progress_title = ttk.Label(progress_header, text="Сервис остановлен", style="Card.TLabel")
        self.progress_title.pack(side="left")
        self.progress_detail = ttk.Label(progress_header, text="Опрос выполняется только по запросу", style="CardMuted.TLabel")
        self.progress_detail.pack(side="right")
        self.progress = ttk.Progressbar(progress_card, mode="determinate", maximum=1, value=0)
        self.progress.pack(fill="x", pady=(10, 0))

        results_card = ttk.Frame(self.monitor_tab, style="Card.TFrame", padding=(12, 10))
        results_card.pack(fill="both", expand=True, pady=(0, 12))
        row = ttk.Frame(results_card, style="Card.TFrame")
        row.pack(fill="x", pady=(0, 8))
        ttk.Label(row, text="MR по этапам и результаты проверок", font=("Segoe UI Semibold", 11), style="Card.TLabel").pack(side="left")
        ttk.Label(row, text="Двойной щелчок открывает MR; ячейка Sonar — замечания", style="CardMuted.TLabel").pack(side="right")

        split = ttk.Panedwindow(results_card, orient="horizontal")
        split.pack(fill="both", expand=True)
        axioma_panel = ttk.Frame(split, style="Card.TFrame")
        afl_panel = ttk.Frame(split, style="Card.TFrame")
        split.add(axioma_panel, weight=3)
        split.add(afl_panel, weight=2)
        ttk.Label(axioma_panel, text="Аксиома", font=("Segoe UI Semibold", 10), style="Card.TLabel").pack(anchor="w", pady=(0, 5))
        ttk.Label(afl_panel, text="АФЛ · ФН КАЗ", font=("Segoe UI Semibold", 10), style="Card.TLabel").pack(anchor="w", pady=(0, 5))
        axioma_table_frame = ttk.Frame(axioma_panel, style="Card.TFrame")
        axioma_table_frame.pack(fill="both", expand=True)
        afl_table_frame = ttk.Frame(afl_panel, style="Card.TFrame")
        afl_table_frame.pack(fill="both", expand=True)
        axioma_columns = ("category", "labels", "gitlab_state", "status", "title", "check", "updated")
        self.results = ttk.Treeview(axioma_table_frame, columns=axioma_columns, show="headings", selectmode="browse")
        axioma_headings = {
            "category": ("Группа", 165),
            "labels": ("Метки", 180), "gitlab_state": ("Состояние", 85),
            "status": ("Результат", 80), "title": ("Заголовок MR Аксиомы", 280),
            "check": ("Проверка", 210),
            "updated": ("Обновлён", 125),
        }
        for key, (label, width) in axioma_headings.items():
            self.results.heading(key, text=label, command=lambda column=key: self._sort_results(column))
            self.results.column(key, width=width, anchor="w", stretch=(key in {"title", "labels", "check"}))
        afl_columns = ("iid", "branch", "pipeline", "sonar", "title", "labels", "state")
        self.afl_results = ttk.Treeview(afl_table_frame, columns=afl_columns, show="headings", selectmode="browse")
        self.afl_headings = {
            "iid": ("MR", 55), "branch": ("Ветка АФЛ", 200), "pipeline": ("Pipeline", 125), "sonar": ("Sonar · открытые", 125),
            "title": ("Заголовок MR АФЛ", 240),
            "labels": ("Метки", 150), "state": ("Состояние", 80),
        }
        for key, (label, width) in self.afl_headings.items():
            self.afl_results.heading(key, text=label, command=lambda column=key: self._sort_afl_results(column))
            self.afl_results.column(key, width=width, anchor="w", stretch=(key in {"branch", "title", "labels"}))
        for name, background, foreground in (
            ("sonar-blocker", "#f2e1e0", "#7b3230"),
            ("sonar-critical", "#f3e6dc", "#854f29"),
            ("sonar-major", "#f2eedc", "#75632c"),
            ("sonar-minor", "#e7edf2", "#4b6071"),
            ("sonar-info", "#edf0f2", "#5d6872"),
            ("sonar-zero", "#eaf2ee", "#385849"),
            ("sonar-unavailable", "#f2e9e9", "#784747"),
            ("pipeline-success", "#eaf2ee", "#287d3c"),
            ("pipeline-failed", "#f4e8e7", "#c13b32"),
            ("pipeline-running", "#f4f0df", "#9a7800"),
            ("pipeline-neutral", "#edf0f2", "#66727d"),
            ("pipeline-stale", "#f2e9e9", "#784747"),
            ("pipeline-error", "#f2e9e9", "#784747"),
            ("afl-stage-error", "#f4e5e4", "#8a3532"),
            ("afl-needs-attention", "#fff4cf", "#705719"),
        ):
            self.afl_results.tag_configure(name, background=background, foreground=foreground)
        self.sort_column: str | None = None
        self.sort_descending = False
        for category, color in {
            "Аудит · открыт": ("#fff7e8", "#725522"),
            "Открыт · без аудита": ("#f3f5f8", "#45546a"),
            "К переносу · 6": ("#edf4ef", "#3e6048"),
            "Контроль АФЛ · 6.5": ("#edf2f8", "#425a73"),
            "Расширение": ("#f4f0f7", "#675778"),
            "Завершённые этапы": ("#f1f3f5", "#58616d"),
        }.items():
            self.results.tag_configure(category, background=color[0], foreground=color[1])
        self.results.tag_configure("manual-rebase", background="#f7eee5", foreground="#765233")
        self.results.tag_configure("linked-pair", background="#eaf2ee", foreground="#385849")
        self.afl_results.tag_configure("linked-pair", background="#eaf2ee", foreground="#385849")
        self.results.tag_configure("doubtful-link", background="#f5eddc", foreground="#765b28")
        self.afl_results.tag_configure("doubtful-link", background="#f5eddc", foreground="#765b28")
        for frame, tree in ((axioma_table_frame, self.results), (afl_table_frame, self.afl_results)):
            yscroll = ttk.Scrollbar(frame, orient="vertical", command=tree.yview)
            xscroll = ttk.Scrollbar(frame, orient="horizontal", command=tree.xview)
            tree.configure(yscrollcommand=yscroll.set, xscrollcommand=xscroll.set)
            tree.grid(row=0, column=0, sticky="nsew")
            yscroll.grid(row=0, column=1, sticky="ns")
            xscroll.grid(row=1, column=0, sticky="ew")
            frame.rowconfigure(0, weight=1)
            frame.columnconfigure(0, weight=1)
        self.result_urls: dict[str, str] = {}
        self.result_label_styles: dict[str, tuple[tuple[str, str, str], ...]] = {}
        self.afl_urls: dict[str, str] = {}
        self.afl_label_styles: dict[str, tuple[tuple[str, str, str], ...]] = {}
        self.pending_linked_mrs: list[dict[str, Any]] = []
        self.linked_received_this_cycle = False
        self.linked_rendered_this_cycle = False
        self.primary_rendered_this_cycle = False
        self.axioma_data: dict[str, dict[str, Any]] = {}
        self.afl_data: dict[str, dict[str, Any]] = {}
        self.axioma_links: dict[str, tuple[str, ...]] = {}
        self.axioma_number_links: dict[str, tuple[str, ...]] = {}
        self.afl_links: dict[str, tuple[str, ...]] = {}
        self.active_results_tree = self.results
        self.sort_column: str | None = None
        self.sort_descending = False
        self.afl_sort_column: str | None = None
        self.afl_sort_descending = False
        self.pending_results: list[dict[str, Any]] = []
        self.results.bind("<Double-1>", self._open_selected_mr)
        self.results.bind("<Button-3>", self._show_result_context_menu)
        self.afl_results.bind("<Double-1>", self._open_selected_mr)
        self.afl_results.bind("<Button-3>", self._show_result_context_menu)
        self.results.bind("<<TreeviewSelect>>", self._show_selected_labels)
        self.afl_results.bind("<<TreeviewSelect>>", self._show_selected_labels)
        labels_panel = ttk.Frame(results_card, style="Card.TFrame")
        labels_panel.pack(fill="x", side="bottom", pady=(8, 0))
        ttk.Label(labels_panel, text="Метки выбранного MR", style="CardMuted.TLabel").pack(side="left", padx=(0, 8))
        self.selected_labels_frame = ttk.Frame(labels_panel, style="Card.TFrame")
        self.selected_labels_frame.pack(side="left", fill="x", expand=True)
        relation_panel = ttk.Frame(results_card, style="Card.TFrame")
        relation_panel.pack(fill="x", side="bottom", pady=(6, 0))
        ttk.Label(relation_panel, text="Связи и зависимости", style="CardMuted.TLabel").pack(side="left", padx=(0, 8))
        self.relation_text = ttk.Label(relation_panel, text="Выберите MR, чтобы увидеть связанные запросы", style="CardMuted.TLabel")
        self.relation_text.pack(side="left", fill="x", expand=True)
        self.relation_text.configure(cursor="hand2")
        self.relation_text.bind("<Button-1>", self._open_relation_link)
        self.relation_url = ""

    def _metric_card(self, parent: ttk.Frame, name: str, value: str) -> ttk.Label:
        card = ttk.Frame(parent, style="Card.TFrame", padding=(14, 10))
        card.pack(side="left", fill="x", expand=True, padx=(0, 8))
        ttk.Label(card, text=name, style="MetricName.TLabel").pack(anchor="w")
        result = ttk.Label(card, text=value, style="MetricValue.TLabel")
        result.pack(anchor="w", pady=(3, 0))
        return result

    def _build_settings_tab(self) -> None:
        top = ttk.Frame(self.settings_tab)
        top.pack(fill="x", pady=(0, 10))
        ttk.Label(top, text="Настройки приложения", font=("Segoe UI Semibold", 14)).pack(side="left")
        self.save_button = ttk.Button(top, text="Сохранить настройки", style="Accent.TButton", command=self.save_settings)
        self.save_button.pack(side="right")
        ttk.Label(
            self.settings_tab,
            text="Обычно достаточно настроить доступы в инсталляторе. Здесь можно проверить адреса и изменить правила работы приложения.",
            style="Muted.TLabel",
        ).pack(anchor="w", pady=(0, 8))

        self.settings_notebook = ttk.Notebook(self.settings_tab)
        self.settings_notebook.pack(fill="both", expand=True)
        general = self._settings_page(self.settings_notebook, "Основные")
        gitlab = self._settings_page(self.settings_notebook, "GitLab")
        tracker = self._settings_page(self.settings_notebook, "Yandex Tracker")
        advanced = self._settings_page(self.settings_notebook, "Дополнительно")

        ttk.Label(
            general,
            text="Управляйте частотой обновления и звуковыми событиями. Работа сервиса запускается на вкладке «Мониторинг».",
            style="Muted.TLabel", wraplength=950, justify="left",
        ).pack(anchor="w", pady=(2, 12))
        polling = ttk.LabelFrame(general, text="Обновление списка MR", padding=12)
        polling.pack(fill="x", pady=(0, 12))
        ttk.Label(polling, text="Интервал опроса").grid(row=0, column=0, sticky="w")
        ttk.Spinbox(polling, from_=10, to=86400, textvariable=self.poll_interval_var, width=10).grid(
            row=0, column=1, sticky="w", padx=(10, 8)
        )
        ttk.Label(polling, text="секунд (рекомендуемое значение — 120)", style="Muted.TLabel").grid(
            row=0, column=2, sticky="w"
        )

        notifications = ttk.LabelFrame(general, text="Звуковые уведомления по MR AFL", padding=12)
        notifications.pack(fill="x", pady=(0, 12))
        self.notify_afl_stage3_var = tk.BooleanVar(value=self.notify_afl_stage3_initial)
        self.notify_afl_needs_attention_var = tk.BooleanVar(value=self.notify_afl_needs_attention_initial)
        ttk.Checkbutton(
            notifications,
            text="Сообщать, когда у MR AFL появляется статус 3 — аудит не пройден",
            variable=self.notify_afl_stage3_var,
        ).pack(anchor="w", pady=3)
        ttk.Checkbutton(
            notifications,
            text="Сообщать, когда MR AFL готов к переводу из статуса 0 в статус 1",
            variable=self.notify_afl_needs_attention_var,
        ).pack(anchor="w", pady=3)
        ttk.Label(
            notifications,
            text="Для второго события требуются Sonar без открытых замечаний и успешный pipeline текущего коммита. Каждый сигнал звучит один раз при появлении события.",
            style="Muted.TLabel", wraplength=900, justify="left",
        ).pack(anchor="w", pady=(6, 0))

        ttk.Label(
            gitlab,
            text="Два GitLab-подключения: Аксиома и GitLab заказчика. Значения токенов хранятся в переменных среды Windows и не показываются в окне.",
            style="Muted.TLabel", wraplength=950, justify="left",
        ).pack(anchor="w", pady=(2, 12))
        linked_box = ttk.LabelFrame(gitlab, text="GitLab заказчика и связь с АФЛ", padding=10)
        linked_box.pack(fill="x", pady=(0, 12))
        ttk.Label(
            linked_box,
            text="Нужен токен с правом чтения API. MR заказчика с указанной меткой связываются с Аксиомой по номеру AFLT.",
            style="Muted.TLabel", wraplength=900, justify="left",
        ).grid(row=0, column=0, columnspan=6, sticky="w", pady=(0, 6))
        self.linked_vars: dict[str, tk.StringVar] = {}
        linked_fields = [
            ("name", "Название"),
            ("source_project_id", "ID проекта Аксиомы"),
            ("base_url", "Адрес GitLab заказчика"),
            ("project_id", "ID проекта заказчика"),
            ("token_env", "Имя переменной токена"),
            ("label", "Метка связи"),
        ]
        for index, (key, label) in enumerate(linked_fields):
            column = (index % 3) * 2
            form_row = 1 + index // 3
            ttk.Label(linked_box, text=label).grid(row=form_row, column=column, sticky="w", padx=(0, 6), pady=4)
            variable = tk.StringVar(value=self.linked_gitlab_settings.get(key, ""))
            self.linked_vars[key] = variable
            ttk.Entry(linked_box, textvariable=variable, width=32).grid(
                row=form_row, column=column + 1, sticky="ew", padx=(0, 14), pady=4
            )
        for column in (1, 3, 5):
            linked_box.columnconfigure(column, weight=1)

        project_area = ttk.Frame(gitlab)
        project_area.pack(fill="both", expand=True)
        project_panel = ttk.LabelFrame(project_area, text="Подключения", padding=10)
        project_panel.pack(side="left", fill="y", padx=(0, 12))
        self.project_list = tk.Listbox(
            project_panel, width=22, height=9, font=("Segoe UI", 9),
            background="#ffffff", foreground="#21314a", selectbackground="#3157d5",
            relief="flat", activestyle="none",
        )
        self.project_list.pack(fill="y", expand=True)
        self.project_list.bind("<<ListboxSelect>>", lambda _event: self._select_project())
        project_buttons = ttk.Frame(project_panel)
        project_buttons.pack(fill="x", pady=(8, 0))
        ttk.Button(project_buttons, text="Добавить подключение", command=self._add_project).pack(fill="x", pady=(0, 5))
        ttk.Button(project_buttons, text="Удалить выбранное", style="Danger.TButton", command=self._remove_project).pack(fill="x")

        editor = ttk.LabelFrame(project_area, text="Параметры выбранного подключения", padding=10)
        editor.pack(side="left", fill="both", expand=True)
        ttk.Label(
            editor,
            text="Выберите подключение слева. Для обычной работы достаточно URL, ID проекта и установленного токена.",
            style="Muted.TLabel", wraplength=700, justify="left",
        ).grid(row=0, column=0, columnspan=2, sticky="w", pady=(0, 8))
        self.project_vars: dict[str, tk.Variable] = {}
        fields = [
            ("name", "Название подключения"),
            ("base_url", "Адрес GitLab"),
            ("project_id", "ID проекта или путь"),
            ("token_env", "Имя переменной токена"),
            ("ca_bundle", "Файл доверенного CA (необязательно)"),
            ("audit_labels", "Метки запуска аудита (; разделитель)"),
            ("extension_label", "Метка расширений"),
            ("failure_label", "Метка при ошибке аудита"),
            ("display_status_limit", "Показывать MR до статуса"),
            ("title_pattern", "Правило названия ветки (regex)"),
            ("title_error_message", "Сообщение при нарушении правила"),
        ]
        for index, (key, label) in enumerate(fields):
            row = index + 1
            ttk.Label(editor, text=label).grid(row=row, column=0, sticky="w", pady=4, padx=(0, 10))
            variable = tk.StringVar()
            self.project_vars[key] = variable
            ttk.Entry(editor, textvariable=variable).grid(row=row, column=1, sticky="ew", pady=4)
        tls_row = len(fields) + 1
        self.verify_tls_var = tk.BooleanVar(value=True)
        ttk.Checkbutton(
            editor, text="Проверять TLS-сертификат (рекомендуется)", variable=self.verify_tls_var,
        ).grid(row=tls_row, column=1, sticky="w", pady=(6, 2))
        self.token_status = ttk.Label(editor, text="Токен: не проверен", style="Muted.TLabel")
        self.token_status.grid(row=tls_row + 1, column=1, sticky="w", pady=(4, 0))
        ttk.Label(
            editor,
            text="Сам токен хранится отдельно в переменной среды пользователя Windows. Имя переменной можно посмотреть здесь; значение задаёт инсталлятор.",
            style="Muted.TLabel", wraplength=650, justify="left",
        ).grid(row=tls_row + 2, column=1, sticky="w", pady=(4, 0))
        editor.columnconfigure(1, weight=1)
        self.project_vars["token_env"].trace_add("write", lambda *_args: self._refresh_token_status())

        ttk.Label(
            tracker,
            text="Эти настройки нужны для открытия карточек и команд обновления задач. OAuth-токен задаёт инсталлятор; его значение здесь не хранится.",
            style="Muted.TLabel", wraplength=950, justify="left",
        ).pack(anchor="w", pady=(2, 12))
        tracker_access = ttk.LabelFrame(tracker, text="Доступ к организации", padding=12)
        tracker_access.pack(fill="x", pady=(0, 12))
        self.tracker_vars: dict[str, tk.StringVar] = {}
        tracker_access_fields = [
            ("token_env", "Имя переменной OAuth-токена"),
            ("organization_id", "ID организации Yandex Tracker"),
            ("organization_header", "Тип заголовка организации"),
        ]
        for index, (key, label) in enumerate(tracker_access_fields):
            ttk.Label(tracker_access, text=label).grid(row=index, column=0, sticky="w", padx=(0, 10), pady=5)
            variable = tk.StringVar(value=self.tracker_settings.get(key, ""))
            self.tracker_vars[key] = variable
            if key == "organization_header":
                ttk.Combobox(
                    tracker_access, textvariable=variable, values=("X-Org-ID", "X-Cloud-Org-ID"),
                    width=28, state="readonly",
                ).grid(row=index, column=1, sticky="w", pady=5)
            else:
                ttk.Entry(tracker_access, textvariable=variable, width=48).grid(row=index, column=1, sticky="ew", pady=5)
        tracker_access.columnconfigure(1, weight=1)
        ttk.Label(
            tracker_access,
            text="ID организации выдаёт администратор Yandex Tracker. Тип заголовка обычно X-Org-ID; при облачной организации используйте X-Cloud-Org-ID.",
            style="Muted.TLabel", wraplength=900, justify="left",
        ).grid(row=len(tracker_access_fields), column=0, columnspan=2, sticky="w", pady=(8, 0))

        tracker_automation = ttk.LabelFrame(tracker, text="Поля задач и автоматизация", padding=12)
        tracker_automation.pack(fill="x", pady=(0, 12))
        ttk.Label(
            tracker_automation,
            text="Эти значения уже заполнены для проекта. Меняйте их только по данным администратора Tracker.",
            style="Muted.TLabel", wraplength=900, justify="left",
        ).grid(row=0, column=0, columnspan=4, sticky="w", pady=(0, 6))
        tracker_fields = [
            ("branch_task_field", "ID поля «Задача ветка» (необязательно)"),
            ("expected_status", "Статус для автоматической проверки"),
            ("atp_field_id", "ID поля «АТП»"),
            ("release_field_id", "ID поля «Релиз»"),
            ("release_label_pattern", "Правило номера релиза (regex)"),
        ]
        for index, (key, label) in enumerate(tracker_fields):
            row = 1 + index // 2
            column = (index % 2) * 2
            ttk.Label(tracker_automation, text=label).grid(row=row, column=column, sticky="w", padx=(0, 6), pady=5)
            variable = tk.StringVar(value=self.tracker_settings.get(key, ""))
            self.tracker_vars[key] = variable
            ttk.Entry(tracker_automation, textvariable=variable, width=32).grid(
                row=row, column=column + 1, sticky="ew", padx=(0, 14), pady=5
            )
        for column in (1, 3):
            tracker_automation.columnconfigure(column, weight=1)
        self.tracker_auto_atp_var = tk.BooleanVar(value=self.tracker_auto_atp_initial)
        self.tracker_auto_release_var = tk.BooleanVar(value=self.tracker_auto_release_initial)
        ttk.Checkbutton(
            tracker_automation,
            text="Автоматически заполнять АТП из ветки AFL (kaz-<номер>)",
            variable=self.tracker_auto_atp_var,
        ).grid(row=4, column=0, columnspan=4, sticky="w", pady=(8, 2))
        ttk.Checkbutton(
            tracker_automation,
            text="После merge AFL заполнять целевой релиз",
            variable=self.tracker_auto_release_var,
        ).grid(row=5, column=0, columnspan=4, sticky="w", pady=2)
        ttk.Label(
            tracker_automation,
            text="Автоматизация по умолчанию выключена. При включении приложение может менять поля задач по результатам MR.",
            style="Muted.TLabel", wraplength=900, justify="left",
        ).grid(row=6, column=0, columnspan=4, sticky="w", pady=(6, 0))

        ttk.Label(
            advanced,
            text="Обычно эти значения менять не нужно. Они определяют расположение локальных данных и подробность журнала.",
            style="Muted.TLabel", wraplength=950, justify="left",
        ).pack(anchor="w", pady=(2, 12))
        general = ttk.LabelFrame(advanced, text="Локальные данные", padding=12)
        general.pack(fill="x", pady=(0, 12))
        ttk.Label(general, text="Файл состояния SQLite").grid(row=0, column=0, sticky="w", padx=(0, 10), pady=5)
        ttk.Entry(general, textvariable=self.database_var, width=70).grid(row=0, column=1, sticky="ew", pady=5)
        ttk.Label(general, text="Уровень журнала").grid(row=1, column=0, sticky="w", padx=(0, 10), pady=5)
        ttk.Combobox(
            general, textvariable=self.log_level_var, values=("INFO", "WARNING", "ERROR", "DEBUG"),
            width=14, state="readonly",
        ).grid(row=1, column=1, sticky="w", pady=5)
        general.columnconfigure(1, weight=1)

    def _settings_page(self, notebook: ttk.Notebook, title: str) -> ttk.Frame:
        page = ttk.Frame(notebook)
        notebook.add(page, text=f"  {title}  ")
        outer = ttk.Frame(page)
        outer.pack(fill="both", expand=True)
        canvas = tk.Canvas(outer, background="#f2f5f9", highlightthickness=0)
        scrollbar = ttk.Scrollbar(outer, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=scrollbar.set)
        scrollbar.pack(side="right", fill="y")
        canvas.pack(side="left", fill="both", expand=True)
        content = ttk.Frame(canvas)
        window = canvas.create_window((0, 0), window=content, anchor="nw")
        content.bind("<Configure>", lambda _event: canvas.configure(scrollregion=canvas.bbox("all")))
        canvas.bind("<Configure>", lambda event: canvas.itemconfigure(window, width=event.width))

        def scroll_with_mouse(event: tk.Event[Any]) -> None:
            if str(event.widget).startswith(str(content)):
                canvas.yview_scroll(int(-event.delta / 120), "units")

        canvas.bind_all("<MouseWheel>", scroll_with_mouse, add="+")
        return content

    def _refresh_project_list(self) -> None:
        self.project_list.delete(0, tk.END)
        for project in self.project_rows:
            self.project_list.insert(tk.END, project.get("name", "(без имени)"))

    def _select_project(self) -> None:
        selection = self.project_list.curselection()
        if not selection:
            return
        self._capture_project_form()
        self.selected_project = int(selection[0])
        project = self.project_rows[self.selected_project]
        for key, var in self.project_vars.items():
            var.set(str(project.get(key, "")))
        self.verify_tls_var.set(bool(project.get("verify_tls", True)))
        self._refresh_token_status()

    def _capture_project_form(self) -> None:
        if self.selected_project < 0 or not hasattr(self, "project_vars"):
            return
        if self.selected_project >= len(self.project_rows):
            return
        row = self.project_rows[self.selected_project]
        for key, var in self.project_vars.items():
            row[key] = var.get()
        row["verify_tls"] = self.verify_tls_var.get()

    def _add_project(self) -> None:
        self._capture_project_form()
        project = self._blank_project()
        project["name"] = f"gitlab-{len(self.project_rows) + 1}"
        self.project_rows.append(project)
        self._refresh_project_list()
        self.project_list.selection_clear(0, tk.END)
        self.project_list.selection_set(len(self.project_rows) - 1)
        self._select_project()

    def _remove_project(self) -> None:
        selection = self.project_list.curselection()
        if not selection:
            return
        del self.project_rows[int(selection[0])]
        if not self.project_rows:
            self.project_rows.append(self._blank_project())
        self.selected_project = -1
        self._refresh_project_list()
        self.project_list.selection_set(0)
        self._select_project()

    def _refresh_token_status(self) -> None:
        if not hasattr(self, "token_status"):
            return
        token_name = self.project_vars["token_env"].get().strip()
        if not token_name:
            self.token_status.configure(text="Токен: не указана переменная")
            return
        try:
            project = self._project_from_form()
            get_project_token(project)
        except Exception:
            self.token_status.configure(text=f"Токен {token_name}: не найден")
        else:
            self.token_status.configure(text=f"Токен {token_name}: найден")

    @staticmethod
    def _parse_audit_labels(value: str) -> tuple[str, ...]:
        return tuple(dict.fromkeys(label.strip() for label in value.split(";") if label.strip()))

    def _project_from_form(self) -> ProjectConfig:
        title_pattern = re.compile(self.project_vars["title_pattern"].get())
        return ProjectConfig(
            name=self.project_vars["name"].get().strip(),
            base_url=self.project_vars["base_url"].get().strip().rstrip("/"),
            project_id=self.project_vars["project_id"].get().strip(),
            token_env=self.project_vars["token_env"].get().strip(),
            verify_tls=self.verify_tls_var.get(),
            ca_bundle=self.project_vars["ca_bundle"].get().strip() or None,
            audit_labels=self._parse_audit_labels(self.project_vars["audit_labels"].get()),
            extension_label=self.project_vars["extension_label"].get().strip(),
            failure_label=self.project_vars["failure_label"].get().strip(),
            display_status_limit=float(self.project_vars["display_status_limit"].get().strip()),
            title_pattern=title_pattern,
            title_error_message=self.project_vars["title_error_message"].get().strip(),
        )

    def save_settings(self) -> None:
        if self.worker and self.worker.is_alive():
            messagebox.showinfo("Сервис запущен", "Остановите опрос, прежде чем менять конфигурацию.", parent=self.root)
            return
        self._capture_project_form()
        try:
            interval = int(self.poll_interval_var.get())
            if interval < 10:
                raise ValueError("Интервал должен быть не меньше 10 секунд.")
            if not self.project_rows:
                raise ValueError("Добавьте хотя бы один проект GitLab.")
            for project in self.project_rows:
                if not all(project.get(key, "").strip() for key in ("name", "base_url", "project_id", "token_env", "audit_labels", "extension_label", "failure_label")):
                    raise ValueError("Заполните обязательные поля проекта.")
                if not self._parse_audit_labels(project["audit_labels"]):
                    raise ValueError("Укажите хотя бы одну метку запуска проверки.")
                re.compile(project["title_pattern"])
                if not 1 <= float(project.get("display_status_limit", 6.5)) <= 99:
                    raise ValueError("Максимальный статус отображения должен быть от 1 до 99.")
            linked_values = {key: variable.get().strip() for key, variable in self.linked_vars.items()}
            if any(linked_values.values()) and not all(linked_values.values()):
                raise ValueError("Заполните все поля связанного проекта или очистите их полностью.")
            tracker_values = {key: variable.get().strip() for key, variable in self.tracker_vars.items()}
            tracker_automation_enabled = self.tracker_auto_atp_var.get() or self.tracker_auto_release_var.get()
            if tracker_values["organization_id"] or tracker_automation_enabled:
                if not tracker_values["token_env"] or not tracker_values["organization_id"]:
                    raise ValueError("Для Yandex Tracker укажите переменную OAuth-токена и ID организации.")
            if tracker_automation_enabled:
                if not tracker_values["atp_field_id"] or not tracker_values["release_field_id"]:
                    raise ValueError("Укажите ID полей АТП и Релиз.")
                if re.compile(tracker_values["release_label_pattern"]).groups < 1:
                    raise ValueError("Regex метки релиза должен содержать capture group с номером.")
            notify_stage3 = self.notify_afl_stage3_var.get()
            notify_attention = self.notify_afl_needs_attention_var.get()
            self.config_path.parent.mkdir(parents=True, exist_ok=True)
            self.config_path.write_text(self._serialize_config(), encoding="utf-8")
            load_config(self.config_path)
        except Exception as error:
            messagebox.showerror("Не удалось сохранить", str(error), parent=self.root)
            return
        self.config_source = self.config_path
        if notify_stage3 and not self.notify_afl_stage3_initial:
            for conditions in self.afl_alert_conditions.values():
                conditions.discard("stage3")
        if notify_attention and not self.notify_afl_needs_attention_initial:
            for conditions in self.afl_alert_conditions.values():
                conditions.discard("needs_attention")
        self.notify_afl_stage3_initial = notify_stage3
        self.notify_afl_needs_attention_initial = notify_attention
        self._refresh_project_list()
        self._refresh_token_status()
        messagebox.showinfo("Сохранено", "Настройки сохранены.", parent=self.root)

    def _serialize_config(self) -> str:
        rows = [
            "[service]",
            f"poll_interval_seconds = {int(self.poll_interval_var.get())}",
            f"database_path = {self._toml_string(self.database_var.get().strip())}",
            f"log_level = {self._toml_string(self.log_level_var.get().upper())}",
            "",
        ]
        for project in self.project_rows:
            rows.extend(
                [
                    "[[gitlab_projects]]",
                    f"name = {self._toml_string(project['name'].strip())}",
                    f"base_url = {self._toml_string(project['base_url'].strip().rstrip('/'))}",
                    f"project_id = {self._toml_string(project['project_id'].strip())}",
                    f"token_env = {self._toml_string(project['token_env'].strip())}",
                    f"verify_tls = {'true' if project['verify_tls'] else 'false'}",
                    "audit_labels = ["
                    + ", ".join(
                        self._toml_string(label)
                        for label in self._parse_audit_labels(project["audit_labels"])
                    )
                    + "]",
                    f"extension_label = {self._toml_string(project['extension_label'].strip())}",
                    f"failure_label = {self._toml_string(project['failure_label'].strip())}",
                    f"display_status_limit = {float(project.get('display_status_limit', 6.5)):g}",
                    f"title_pattern = {self._toml_string(project['title_pattern'])}",
                    f"title_error_message = {self._toml_string(project['title_error_message'])}",
                ]
            )
            if project.get("ca_bundle", "").strip():
                rows.append(f"ca_bundle = {self._toml_string(project['ca_bundle'].strip())}")
            rows.append("")
        linked = {key: variable.get().strip() for key, variable in self.linked_vars.items()}
        if all(linked.values()):
            rows.extend(
                [
                    "[linked_gitlab]",
                    f"name = {self._toml_string(linked['name'])}",
                    f"source_project_id = {self._toml_string(linked['source_project_id'])}",
                    f"base_url = {self._toml_string(linked['base_url'].rstrip('/'))}",
                    f"project_id = {self._toml_string(linked['project_id'])}",
                    f"token_env = {self._toml_string(linked['token_env'])}",
                    "verify_tls = true",
                    f"label = {self._toml_string(linked['label'])}",
                    "",
                ]
            )
        tracker = {key: variable.get().strip() for key, variable in self.tracker_vars.items()}
        if any(tracker.values()):
            rows.extend(
                [
                    "[tracker]",
                    f"token_env = {self._toml_string(tracker['token_env'])}",
                    f"organization_id = {self._toml_string(tracker['organization_id'])}",
                    f"organization_header = {self._toml_string(tracker['organization_header'])}",
                    f"branch_task_field = {self._toml_string(tracker['branch_task_field'])}",
                    f"expected_status = {self._toml_string(tracker['expected_status'])}",
                    f"atp_field_id = {self._toml_string(tracker['atp_field_id'])}",
                    f"release_field_id = {self._toml_string(tracker['release_field_id'])}",
                    f"release_label_pattern = {self._toml_string(tracker['release_label_pattern'])}",
                    f"auto_set_atp = {'true' if self.tracker_auto_atp_var.get() else 'false'}",
                    f"auto_set_release = {'true' if self.tracker_auto_release_var.get() else 'false'}",
                    "",
                ]
            )
        rows.append("[checks]")
        rows.extend(
            f"{key} = {'true' if variable.get() else 'false'}"
            for key, variable in self.check_vars.items()
        )
        rows.append("")
        rows.extend(
            [
                "[notifications]",
                f"afl_stage3 = {'true' if self.notify_afl_stage3_var.get() else 'false'}",
                f"afl_needs_attention = {'true' if self.notify_afl_needs_attention_var.get() else 'false'}",
                "",
            ]
        )
        return "\n".join(rows)

    @staticmethod
    def _toml_string(value: str) -> str:
        return json.dumps(value, ensure_ascii=False)

    def start_service(self) -> None:
        self._start_worker(once=False)

    def check_now(self) -> None:
        if self.worker and self.worker.is_alive():
            LOGGER.info("Manual refresh requested; waking polling worker")
            self.wake_event.set()
            return
        LOGGER.info("Manual refresh requested; starting one-shot polling worker")
        self._start_worker(once=True)

    def _on_f5(self, _event: tk.Event[Any]) -> str:
        self.check_now()
        return "break"

    def _start_worker(self, once: bool) -> None:
        if self.worker and self.worker.is_alive():
            return
        if not self.config_path.exists():
            messagebox.showwarning(
                "Нет конфигурации",
                "Сначала сохраните настройки на вкладке «Настройки».",
                parent=self.root,
            )
            self.notebook.select(self.settings_tab)
            return
        try:
            config = load_config(self.config_path)
        except Exception as error:
            messagebox.showerror("Ошибка конфигурации", str(error), parent=self.root)
            return
        self.active_config = config

        self.stop_event = threading.Event()
        self.wake_event = threading.Event()
        self.start_button.configure(state="disabled")
        self.stop_button.configure(state="normal")
        self.save_button.configure(state="disabled")
        self._set_status("ЗАПУСК", "#3157d5")
        self.progress_title.configure(text="Подключение к GitLab…")
        self.progress_detail.configure(text="Инициализация")
        self.worker = threading.Thread(
            target=self._worker_loop,
            args=(config, once, False),
            daemon=True,
            name="mr-guard-poller",
        )
        self.worker.start()

    def _worker_loop(self, config: ServiceConfig, once: bool, apply_changes: bool) -> None:
        service: PollingService | None = None
        try:
            service = PollingService(
                config,
                apply_changes=apply_changes,
                event_callback=lambda name, payload: self.events.put((name, payload)),
                cancel_event=self.stop_event,
            )
            self.events.put(("state", {"value": "running"}))
            while not self.stop_event.is_set():
                cycle_started = time.monotonic()
                LOGGER.info("Polling cycle started")
                service.poll_once(raise_errors=once)
                LOGGER.info("Polling cycle finished in %.1fs", time.monotonic() - cycle_started)
                if self.stop_event.is_set():
                    break
                self.events.put((
                    "poll_finished",
                    {
                        "time": time.strftime("%H:%M:%S"),
                        "next_in": 0 if once else config.poll_interval_seconds,
                    },
                ))
                if once:
                    break
                for remaining in range(config.poll_interval_seconds, 0, -1):
                    if self.stop_event.is_set():
                        break
                    if self.wake_event.is_set():
                        self.wake_event.clear()
                        break
                    if self.stop_event.wait(1):
                        break
        except Exception as error:
            self.events.put(("worker_error", {"error": str(error)}))
            LOGGER.exception("Service worker stopped after an error")
        finally:
            LOGGER.info("Polling worker is stopping")
            try:
                if service:
                    service.close()
            except Exception:
                LOGGER.exception("Could not close polling service state")
            finally:
                self.events.put(("state", {"value": "stopped"}))
                LOGGER.info("Polling worker stopped")

    def stop_service(self) -> None:
        if self.worker and self.worker.is_alive():
            self._set_status("ОСТАНОВКА", "#9a6b1e")
            self.progress_title.configure(text="Остановка после текущего запроса…")
            self.progress_detail.configure(text="Прерываем опрос и сетевые повторы")
            self.stop_button.configure(state="disabled")
            self.progress.stop()
            self.stop_event.set()
            self.wake_event.set()

    def _set_status(self, text: str, color: str) -> None:
        self.header_status.configure(text=f"●  {text}", background=color, foreground="#ffffff")

    def _drain_events(self) -> None:
        if self.close_requested and (
            not self.worker or not self.worker.is_alive()
            or (self.close_deadline is not None and time.monotonic() >= self.close_deadline)
        ):
            LOGGER.info("Destroying GUI after close request")
            self.root.destroy()
            return
        try:
            while True:
                try:
                    name, payload = self.events.get_nowait()
                except queue.Empty:
                    break
                try:
                    self._handle_event(name, payload)
                except Exception:
                    # A rendering failure for one event must not stop the GUI's
                    # event pump permanently (which also freezes the countdown).
                    LOGGER.exception("Failed to handle GUI event %s", name)
            try:
                self._update_countdown_display()
            except Exception:
                LOGGER.exception("Failed to update polling countdown")
        finally:
            if not self.close_requested:
                try:
                    self.root.after(100, self._drain_events)
                except tk.TclError:
                    LOGGER.debug("GUI event pump stopped because the window was destroyed")

    def _close_failsafe(self) -> None:
        if self.close_requested:
            LOGGER.warning("Close grace period expired; destroying GUI while daemon work may still be finishing")
            self.root.destroy()

    def _handle_event(self, name: str, payload: Any) -> None:
        if name == "cycle_started":
            self.next_poll_deadline = None
            self.last_countdown_display = None
            self.last_cycle_errors = []
            self.total_items = 0
            self.done_items = 0
            self.pass_count = 0
            self.fail_count = 0
            self.skip_count = 0
            self.extension_count = 0
            self.transfer_count = 0
            self.pending_results = []
            self.pending_linked_mrs = []
            self.linked_received_this_cycle = False
            self.linked_rendered_this_cycle = False
            self.primary_rendered_this_cycle = False
            self._update_metrics()
            self.progress.configure(mode="indeterminate")
            self.progress.start(12)
            self.progress_title.configure(text="Получение списка MR…")
            self.progress_detail.configure(text="Запрашиваем GitLab")
            self._set_status("ОПРОС", "#3157d5")
        elif name == "scan_total":
            self.progress.stop()
            self.progress.configure(mode="determinate")
            self.total_items += int(payload["total"])
            self.progress.configure(maximum=max(self.total_items, 1), value=self.done_items)
            self.progress_title.configure(text=f"Обработка MR проекта {payload['project']}")
            self.progress_detail.configure(text=f"0 из {self.total_items}")
        elif name == "mr_result":
            self.pending_results.append(payload)
            self.done_items += 1
            if payload["status"] == "PASS":
                self.pass_count += 1
            elif payload["status"] == "FAIL":
                self.fail_count += 1
            elif payload["status"] == "EXTENSION":
                self.extension_count += 1
            else:
                self.skip_count += 1
            if payload["category"] == "К переносу · 6":
                self.transfer_count += 1
            self.progress.configure(maximum=max(self.total_items, 1), value=self.done_items)
            self.progress_detail.configure(text=f"{self.done_items} из {self.total_items}")
            self._update_metrics()
        elif name == "linked_mrs":
            self.pending_linked_mrs = list(payload.get("merge_requests", ()))
            self.linked_received_this_cycle = True
            if self.primary_rendered_this_cycle:
                self._refresh_linked_table()
        elif name == "project_started":
            self.progress_title.configure(text=f"Опрос проекта {payload['project']}…")
        elif name == "project_error":
            error_text = f"{payload['project']}: {payload['error']}"
            self.last_cycle_errors.append(error_text)
            self._set_status("ОШИБКА ОПРОСА", "#ba3943")
            self.progress_title.configure(text=f"Ошибка опроса проекта {payload['project']}")
            self.progress_detail.configure(text=str(payload["error"])[:180])
        elif name == "link_error":
            error_text = f"Связанный проект GitLab: {payload['error']}"
            self.last_cycle_errors.append(error_text)
            self._set_status("ОШИБКА СВЯЗИ", "#ba3943")
        elif name == "primary_ready":
            self._render_primary_results()
        elif name == "cycle_finished":
            self.progress.stop()
            self.progress.configure(mode="determinate", maximum=max(self.total_items, 1), value=max(self.total_items, self.done_items))
            if not self.primary_rendered_this_cycle:
                self._render_primary_results()
            if self.linked_received_this_cycle and not self.linked_rendered_this_cycle:
                self._refresh_linked_table()
            self._build_mr_links()
            self._start_code_matching()
            self._apply_results_sort()
            self._apply_afl_results_sort()
            if self.last_cycle_errors:
                self._set_status("ОШИБКА ОПРОСА", "#ba3943")
                self.progress_title.configure(text="Цикл опроса завершён с ошибками")
                self.progress_detail.configure(text=self.last_cycle_errors[0][:180])
            elif self.active_config and self.active_config.linked_gitlab and not self.linked_received_this_cycle:
                self.progress_title.configure(text="Список Аксиомы обновлён · AFL загружается в фоне")
                self.progress_detail.configure(text="Правая таблица обновится после ответа GitLab AFL")
            else:
                self.progress_title.configure(text="Цикл опроса завершён")
                self.progress_detail.configure(text=f"Обработано {self.done_items} MR")
        elif name == "code_matches":
            LOGGER.info("Applying %s background code match(es) to the current tables", len(payload.get("matches", ())))
            completed_by_id = {f"afl-completed-{mr['iid']}": mr for mr in payload.get("completed", ())}
            for match in payload.get("matches", ()):
                axioma_id = match["axioma_id"]
                afl_id = match["afl_id"]
                current_axioma = self.axioma_data.get(axioma_id)
                if not current_axioma or str(current_axioma.get("sha", "")) != match.get("axioma_sha", ""):
                    continue
                current_afl = self.afl_data.get(afl_id)
                completed_match = completed_by_id.get(afl_id)
                current_candidate_sha = str((current_afl or completed_match or {}).get("sha", ""))
                if current_candidate_sha != match.get("afl_sha", ""):
                    continue
                # An AFLT reference is authoritative; stale or incidental code matches
                # must never replace it.
                if self.axioma_number_links.get(axioma_id):
                    continue
                self.code_match_info[axioma_id] = match
                if match.get("match_type") == "reference":
                    LOGGER.info("Accepted authoritative AFLT relation %s ↔ %s", axioma_id, afl_id)
                else:
                    LOGGER.info(
                        "Accepted %s code candidate %s ↔ %s (%.0f%%, %s common file(s))",
                        "doubtful" if match.get("match_type") == "doubtful_code" else "code",
                        axioma_id, afl_id, match.get("score", 0) * 100, match.get("common_files", 0),
                    )
                if afl_id in self.afl_data:
                    if afl_id not in self.axioma_links.get(axioma_id, ()):
                        self.axioma_links[axioma_id] = (*self.axioma_links.get(axioma_id, ()), afl_id)
                        self.afl_links[afl_id] = (*self.afl_links.get(afl_id, ()), axioma_id)
                    self.link_similarity[(axioma_id, afl_id)] = {
                        **match,
                        "passed": match.get("match_type") != "doubtful_code",
                        "axioma_sha": match.get("axioma_sha", ""),
                        "afl_sha": match.get("afl_sha", ""),
                    }
                    result = self.axioma_data.get(axioma_id, {})
                    tags = ("manual-rebase", "linked-pair") if result.get("requires_manual_rebase") else ("linked-pair",)
                    if self.results.exists(axioma_id):
                        self.results.item(axioma_id, tags=tags)
                    afl_result = self.afl_data[afl_id]
                    afl_tags = self._afl_row_tags(afl_result, "linked-pair", afl_result.get("pipeline_tag", ""), afl_result.get("sonar_tag", ""))
                    if self.afl_results.exists(afl_id):
                        self.afl_results.item(afl_id, tags=afl_tags)
                elif afl_id in completed_by_id:
                    self.code_match_info[axioma_id]["completed_mr"] = completed_by_id[afl_id]
            if payload.get("matches"):
                self._refresh_link_similarity_indicators()
                self.progress_detail.configure(text=f"Поиск по коду: найдено возможных связей — {len(payload['matches'])}")
                self._show_selected_labels(None)
        elif name == "code_match_error":
            LOGGER.warning("Background MR code matching error: %s", payload.get("error", ""))
        elif name == "code_match_worker_finished":
            if self.code_match_rerun_requested:
                LOGGER.info("A newer table snapshot arrived during code matching; scheduling a fresh pass")
                self.root.after(100, self._restart_pending_code_match)
        elif name == "link_similarity":
            for evaluation in payload.get("evaluations", ()):
                axioma_id, afl_id = evaluation["axioma_id"], evaluation["afl_id"]
                current_axioma = self.axioma_data.get(axioma_id, {})
                current_afl = self.afl_data.get(afl_id, {})
                if (str(current_axioma.get("sha", "")) != evaluation.get("axioma_sha", "")
                        or str(current_afl.get("sha", "")) != evaluation.get("afl_sha", "")
                        or afl_id not in self.axioma_links.get(axioma_id, ())):
                    continue
                self.link_similarity[(axioma_id, afl_id)] = evaluation
            self._refresh_link_similarity_indicators()
            if payload.get("evaluations"):
                doubtful = sum(item.get("passed") is False for item in payload["evaluations"])
                self.progress_detail.configure(
                    text=(f"Сходство кода: оценено связей — {len(payload['evaluations'])}, "
                          f"сомнительных — {doubtful}")
                )
        elif name == "check_started":
            row_id = str(payload["row_id"])
            mr = self.axioma_data.get(row_id, {})
            if self.results.exists(row_id) and str(mr.get("sha", "")) == str(payload.get("sha", "")):
                self._set_axioma_status_icon(row_id, "◴")
        elif name == "check_finished":
            row_id = str(payload["row_id"])
            result_items = tuple(payload.get("results", ()))
            mr = self.axioma_data.get(row_id, {})
            if self.results.exists(row_id) and str(mr.get("sha", "")) == str(payload.get("sha", "")):
                icon = "✕" if any(item.get("passed") is False for item in result_items) else (
                    "?" if any(item.get("passed") is None for item in result_items) else "✓"
                )
                self.check_statuses[(row_id, str(mr.get("sha", "")))] = (icon, result_items)
                self._set_axioma_status_icon(row_id, icon)
        elif name == "check_error":
            LOGGER.error("Could not run MR checks: %s", payload.get("error", ""))
        elif name == "review_log":
            self._append_review_log(str(payload.get("line", "")))
        elif name == "review_finished":
            self._finish_full_review(payload)
        elif name == "annotation_publish_log":
            self._append_review_log(str(payload.get("line", "")))
        elif name == "annotation_publish_finished":
            self._finish_annotation_publish(payload)
        elif name == "tracker_tasks_ready":
            keys = tuple(dict.fromkeys(
                f"AFLT-{match.group(1)}"
                for value in payload.get("keys", ())
                if (match := re.fullmatch(r"\s*AFLT-(\d+)\s*", str(value), re.IGNORECASE))
            ))
            if not keys:
                messagebox.showinfo(
                    "Yandex Tracker",
                    "Не найдены ключи задач AFLT-<номер> для открытия карточек.",
                    parent=self.root,
                )
            else:
                for key in keys:
                    webbrowser.open_new_tab(f"https://tracker.yandex.ru/{key}")
                self.progress_detail.configure(text=f"Открыты задачи Tracker: {', '.join(keys)}")
        elif name == "tracker_tasks_error":
            messagebox.showerror("Yandex Tracker", str(payload.get("error", "Не удалось получить задачи.")), parent=self.root)
        elif name == "tracker_status_manual":
            keys = tuple(dict.fromkeys(
                f"AFLT-{match.group(1)}"
                for value in payload.get("keys", ())
                if (match := re.fullmatch(r"\s*AFLT-(\d+)\s*", str(value), re.IGNORECASE))
            ))
            opened: list[str] = []
            not_opened: list[str] = []
            for key in keys:
                try:
                    if webbrowser.open_new_tab(f"https://tracker.yandex.ru/{key}"):
                        opened.append(key)
                    else:
                        not_opened.append(key)
                except Exception:
                    not_opened.append(key)
            if keys:
                target = str(payload.get("target_status", "целевой статус"))
                details = []
                if opened:
                    details.append("Карточки открыты в браузере для ручного изменения:\n" + "\n".join(opened))
                if not_opened:
                    details.append("Не удалось автоматически открыть:\n" + "\n".join(
                        f"https://tracker.yandex.ru/{key}" for key in not_opened
                    ))
                messagebox.showwarning(
                    "Yandex Tracker: требуется ручная смена статуса",
                    f"Не удалось автоматически перевести {len(keys)} задач в статус «{target}». "
                    + "\n\n".join(details),
                    parent=self.root,
                )
        elif name == "tracker_fields_result":
            messagebox.showinfo(
                "Обновление MR",
                "\n".join(payload.get("messages", ())) or "Нет задач для обновления.",
                parent=self.root,
            )
        elif name == "tracker_fields_error":
            messagebox.showerror(
                "Обновление MR",
                str(payload.get("error", "Не удалось обновить поля задач.")),
                parent=self.root,
            )
        elif name == "tracker_automation":
            messages = tuple(payload.get("messages", ()))
            if messages:
                LOGGER.info("Tracker automation: %s", " | ".join(messages))
                self.progress_detail.configure(text=f"Tracker: {messages[-1][:160]}")
        elif name == "poll_finished":
            self.last_poll_text = payload["time"]
            self.metric_last.configure(text=self.last_poll_text)
            interval = int(payload.get("next_in", 0))
            self.next_poll_deadline = time.monotonic() + interval if interval > 0 else None
            self.last_countdown_display = None
        elif name == "countdown":
            self.progress_title.configure(
                text="Ожидание следующего опроса · есть ошибка"
                if self.last_cycle_errors
                else "Ожидание следующего опроса"
            )
            self.progress_detail.configure(text=f"через {payload['seconds']} сек.")
            if self.last_cycle_errors:
                self._set_status("ОШИБКА ОПРОСА", "#ba3943")
            else:
                self._set_status("РАБОТАЕТ", "#167148")
        elif name == "state":
            if payload["value"] == "running":
                self._set_status("РАБОТАЕТ", "#167148")
            else:
                self.next_poll_deadline = None
                self.last_countdown_display = None
                self._set_status("ОСТАНОВЛЕН", "#25344c")
                self.start_button.configure(state="normal")
                self.stop_button.configure(state="disabled")
                self.check_button.configure(state="normal")
                self.save_button.configure(state="normal")
                if self.progress_title.cget("text") != "Цикл опроса завершён":
                    self.progress_title.configure(text="Сервис остановлен")
        elif name == "worker_error":
            messagebox.showerror("Сервис остановлен с ошибкой", payload["error"], parent=self.root)

    def _render_primary_results(self) -> None:
        view_state = self._capture_table_view(self.results)
        self.result_urls.clear()
        self.result_label_styles.clear()
        self.axioma_data.clear()
        self.axioma_links.clear()
        self.axioma_number_links.clear()
        self.code_match_info.clear()
        self.link_similarity.clear()
        for item in self.results.get_children():
            self.results.delete(item)
        for result in self.pending_results:
            self._append_result(result)
        self.primary_rendered_this_cycle = True
        self._build_mr_links()
        self._apply_results_sort()
        self._restore_table_view(self.results, view_state)
        self._start_auto_checks()
        if self.linked_received_this_cycle:
            self._refresh_linked_table()

    def _refresh_linked_table(self) -> None:
        view_state = self._capture_table_view(self.afl_results)
        self.afl_urls.clear()
        self.afl_label_styles.clear()
        self.afl_data.clear()
        self.afl_links.clear()
        self.axioma_links.clear()
        self.axioma_number_links.clear()
        for item in self.afl_results.get_children():
            self.afl_results.delete(item)
        for merge_request in self.pending_linked_mrs:
            self._append_afl_result(merge_request)
        self._build_mr_links()
        if self.active_config and self.active_config.linked_gitlab:
            label = self.active_config.linked_gitlab.label
            for row_id, axioma in self.axioma_data.items():
                if axioma.get("category") != "Контроль АФЛ · 6.5":
                    continue
                refs = self._aflt_references(axioma.get("source_branch", ""), axioma.get("title", ""))
                matches = [
                    afl for afl in self.afl_data.values()
                    if refs.intersection(afl.get("references", ()))
                ]
                detail = (
                    "Найдено открытое МР АФЛ: " + ", ".join(f"!{item['iid']}" for item in matches)
                    if matches else f"Не найдено открытое МР АФЛ с меткой {label}"
                )
                message = "Уже в контуре АФЛ (6.5). " + detail
                axioma["message"] = message
                if self.results.exists(row_id):
                    values = list(self.results.item(row_id, "values"))
                    if len(values) > 5:
                        values[5] = message
                        self.results.item(row_id, values=values)
        self._apply_afl_results_sort()
        self._restore_table_view(self.afl_results, view_state)
        self._start_code_matching()
        self._update_afl_sound_alerts()
        self.linked_rendered_this_cycle = True

    @staticmethod
    def _capture_table_view(tree: ttk.Treeview) -> dict[str, Any]:
        children = tree.get_children("")
        selection = tree.selection()
        focused = tree.focus()
        return {
            "selection": tuple(selection),
            "focus": focused,
            "selection_index": children.index(selection[0]) if selection and selection[0] in children else 0,
            "focus_index": children.index(focused) if focused in children else 0,
            "yview": tree.yview(),
            "xview": tree.xview(),
        }

    def _restore_table_view(self, tree: ttk.Treeview, state: dict[str, Any]) -> None:
        children = tree.get_children("")
        if not children:
            return
        selected = [item for item in state["selection"] if tree.exists(item)]
        if not selected:
            selected = [children[min(state["selection_index"], len(children) - 1)]]
        tree.selection_set(selected)
        focused = state["focus"]
        if not tree.exists(focused):
            focused = children[min(state["focus_index"], len(children) - 1)]
        tree.focus(focused)
        if state["yview"]:
            tree.yview_moveto(state["yview"][0])
        if state["xview"]:
            tree.xview_moveto(state["xview"][0])
        self.active_results_tree = tree
        self._show_selected_labels(None)

    def _append_result(self, result: dict[str, Any]) -> None:
        updated = result.get("updated_at", "")
        if "T" in updated:
            updated = updated.replace("T", " ").split(".")[0].replace("Z", "")
        row_id = f"axioma-{result['iid']}"
        row_id = self.results.insert(
            "",
            "end",
            iid=row_id,
            values=(
                self.check_statuses.get((row_id, str(result.get("sha", ""))), ("", ()))[0] + result["category"],
                result["labels"],
                {"opened": "Открыт", "merged": "Объединён", "closed": "Закрыт"}.get(result["gitlab_state"], result["gitlab_state"]),
                result["status"],
                ("⚠ " if result.get("requires_manual_rebase") else "") + result["title"],
                result["message"],
                updated,
            ),
            tags=("manual-rebase",) if result.get("requires_manual_rebase") else (result["category"],),
        )
        self.result_urls[row_id] = result["web_url"]
        self.result_label_styles[row_id] = tuple(result.get("label_styles", ()))
        self.axioma_data[row_id] = result

    def _append_afl_result(self, result: dict[str, Any]) -> None:
        row_id = f"afl-{result['iid']}"
        severity_counts = dict(result.get("sonar_severity_counts", ()))
        severity_names = {
            "BLOCKER": ("критическая", "sonar-blocker"),
            "CRITICAL": ("критическая", "sonar-critical"),
            "MAJOR": ("высокая", "sonar-major"),
            "MINOR": ("средняя", "sonar-minor"),
            "INFO": ("низкая", "sonar-info"),
        }
        highest_severity = next(
            (severity for severity in ("BLOCKER", "CRITICAL", "MAJOR", "MINOR", "INFO") if severity_counts.get(severity, 0)),
            "",
        )
        if result.get("sonar_issue_count") is not None:
            sonar_count = int(result["sonar_issue_count"])
            sonar_value = str(sonar_count)
            if highest_severity:
                sonar_value += f" · {severity_names[highest_severity][0]}"
                sonar_tag = severity_names[highest_severity][1]
            else:
                sonar_tag = "sonar-zero" if sonar_count == 0 else "sonar-info"
        elif result.get("sonar_error"):
            sonar_value, sonar_tag = "недоступно", "sonar-unavailable"
        else:
            sonar_value, sonar_tag = ("нет ссылки" if not result.get("sonar_url") else "—"), ""
        result["sonar_tag"] = sonar_tag
        pipeline_status = str(result.get("pipeline_status", ""))
        pipeline_icons = {
            "success": ("✓ Успешно", "pipeline-success"),
            "failed": ("✕ Ошибка", "pipeline-failed"),
            "canceled": ("⊘ Отменён", "pipeline-neutral"),
            "skipped": ("⊘ Пропущен", "pipeline-neutral"),
            "running": ("● Выполняется", "pipeline-running"),
            "pending": ("◷ Ожидает", "pipeline-running"),
            "created": ("◷ Создан", "pipeline-running"),
            "manual": ("Ⅱ Вручную", "pipeline-neutral"),
            "scheduled": ("◷ Запланирован", "pipeline-neutral"),
            "preparing": ("◷ Подготовка", "pipeline-running"),
            "waiting_for_resource": ("◷ Ожидает ресурс", "pipeline-running"),
        }
        if result.get("pipeline_error"):
            pipeline_value, pipeline_tag = "? Недоступен", "pipeline-error"
        elif not pipeline_status:
            pipeline_value, pipeline_tag = "— Нет данных", "pipeline-neutral"
        elif pipeline_status == "none":
            pipeline_value, pipeline_tag = "○ Нет запусков", "pipeline-neutral"
        else:
            pipeline_value, pipeline_tag = pipeline_icons.get(pipeline_status, (f"• {pipeline_status}", "pipeline-neutral"))
            if result.get("pipeline_current") is False:
                pipeline_value += " · устарел"
                pipeline_tag = "pipeline-stale"
            elif result.get("pipeline_current") is True:
                pipeline_value += " · текущий"
        result["pipeline_tag"] = pipeline_tag
        self.afl_results.insert(
            "", "end", iid=row_id,
            values=(
                f"!{result['iid']}",
                result.get("source_branch", ""), pipeline_value, sonar_value,
                ("⚠ " if result.get("requires_manual_rebase") else "") + result.get("title", ""),
                ", ".join(result.get("labels", ())),
                {"opened": "Открыт", "merged": "Объединён", "closed": "Закрыт"}.get(result.get("state", ""), result.get("state", "")),
            ),
            tags=self._afl_row_tags(result, pipeline_tag, sonar_tag),
        )
        self.afl_urls[row_id] = result.get("web_url", "")
        self.afl_label_styles[row_id] = tuple(result.get("label_styles", ()))
        self.afl_data[row_id] = result

    @staticmethod
    def _has_afl_stage_three(mr: dict[str, Any]) -> bool:
        labels = mr.get("labels", ())
        if isinstance(labels, str):
            labels = (labels,)
        return any(re.match(r"^\s*3(?:\s*[-–—:]|\s*$)", str(label)) for label in labels)

    @staticmethod
    def _has_afl_needs_attention(mr: dict[str, Any]) -> bool:
        labels = mr.get("labels", ())
        if isinstance(labels, str):
            labels = (labels,)
        is_stage_zero = any(
            re.match(r"^\s*0(?:\s*[-–—:]|\s*$)", str(label)) for label in labels
        )
        try:
            has_no_sonar_issues = mr.get("sonar_issue_count") is not None and int(mr["sonar_issue_count"]) == 0
        except (TypeError, ValueError):
            has_no_sonar_issues = False
        has_current_successful_pipeline = (
            str(mr.get("pipeline_status", "")).lower() == "success"
            and mr.get("pipeline_current") is True
            and not mr.get("pipeline_error")
        )
        return bool(
            is_stage_zero
            and has_no_sonar_issues
            and not mr.get("sonar_error")
            and has_current_successful_pipeline
        )

    @staticmethod
    def _afl_row_tags(mr: dict[str, Any], *tags: str) -> tuple[str, ...]:
        """Compose AFL row tags, prioritizing stage 3 and ready stage-0 MRs."""
        if MrGuardWindow._has_afl_stage_three(mr):
            # Treeview tags can compete for row background colors (for example,
            # linked-pair or doubtful-link). Make the stage-3 error color
            # unambiguous instead of combining it with another row color.
            return ("afl-stage-error",)
        if MrGuardWindow._has_afl_needs_attention(mr):
            # This MR is technically clear but still sits at stage 0; make the
            # required human review visible above the status/health tag colors.
            return ("afl-needs-attention",)
        return tuple(dict.fromkeys(tag for tag in tags if tag))

    def _update_afl_sound_alerts(self) -> None:
        current: dict[str, set[str]] = {}
        new_stage3: list[str] = []
        new_attention: list[str] = []
        for row_id, mr in self.afl_data.items():
            conditions: set[str] = set()
            if self._has_afl_stage_three(mr):
                conditions.add("stage3")
            if self._has_afl_needs_attention(mr):
                conditions.add("needs_attention")
            if not conditions:
                continue
            current[row_id] = conditions
            previous = self.afl_alert_conditions.get(row_id, set())
            if "stage3" in conditions - previous:
                new_stage3.append(row_id)
            if "needs_attention" in conditions - previous:
                new_attention.append(row_id)

        self.afl_alert_conditions = current
        if new_stage3 and self.notify_afl_stage3_var.get():
            LOGGER.info("AFL stage-3 sound alert for %s new MR(s)", len(new_stage3))
            self._play_afl_sound("error")
        if new_attention and self.notify_afl_needs_attention_var.get():
            LOGGER.info("AFL stage-0 attention sound alert for %s new MR(s)", len(new_attention))
            self._play_afl_sound("attention")

    def _play_afl_sound(self, alert_type: str) -> None:
        try:
            if winsound is not None:
                sound = winsound.MB_ICONHAND if alert_type == "error" else winsound.MB_ICONEXCLAMATION
                winsound.MessageBeep(sound)
            else:
                self.root.bell()
        except (RuntimeError, tk.TclError):
            LOGGER.exception("Could not play AFL %s sound alert", alert_type)

    def _set_afl_status_icon(self, row_id: str, icon: str) -> None:
        if not self.afl_results.exists(row_id):
            return
        values = list(self.afl_results.item(row_id, "values"))
        mr = self.afl_data.get(row_id, {})
        if values:
            values[0] = (f"{icon} " if icon else "") + f"!{mr.get('iid', '')}"
            self.afl_results.item(row_id, values=values)

    def _set_axioma_status_icon(self, row_id: str, icon: str) -> None:
        if not self.results.exists(row_id):
            return
        values = list(self.results.item(row_id, "values"))
        mr = self.axioma_data.get(row_id, {})
        if values:
            values[0] = (f"{icon} " if icon else "") + str(mr.get("category", ""))
            self.results.item(row_id, values=values)

    def _refresh_link_similarity_indicators(self) -> None:
        doubtful_axioma: set[str] = set()
        doubtful_afl: set[str] = set()
        for axioma_id, match in self.code_match_info.items():
            if match.get("match_type") == "doubtful_code":
                doubtful_axioma.add(axioma_id)
        for (axioma_id, afl_id), evaluation in self.link_similarity.items():
            if (evaluation.get("passed") is False
                    and afl_id not in self.axioma_number_links.get(axioma_id, ())
                    and afl_id in self.axioma_links.get(axioma_id, ())):
                doubtful_axioma.add(axioma_id)
                doubtful_afl.add(afl_id)
        for row_id, mr in self.axioma_data.items():
            if not self.results.exists(row_id):
                continue
            values = list(self.results.item(row_id, "values"))
            if len(values) > 4:
                values[4] = ("? Сомнительная связь · " if row_id in doubtful_axioma else "") + (
                    "⚠ " if mr.get("requires_manual_rebase") else ""
                ) + str(mr.get("title", ""))
                self.results.item(row_id, values=values)
            tags = []
            if mr.get("requires_manual_rebase"):
                tags.append("manual-rebase")
            if self.axioma_links.get(row_id):
                tags.append("linked-pair")
            completed_match = self.code_match_info.get(row_id, {})
            if completed_match.get("completed_mr") and completed_match.get("match_type") == "reference":
                tags.append("linked-pair")
            if row_id in doubtful_axioma:
                tags.append("doubtful-link")
            if tags:
                self.results.item(row_id, tags=tuple(tags))
        for row_id, mr in self.afl_data.items():
            if not self.afl_results.exists(row_id):
                continue
            values = list(self.afl_results.item(row_id, "values"))
            if len(values) > 4:
                values[4] = ("? Сомнительная связь · " if row_id in doubtful_afl else "") + (
                    "⚠ " if mr.get("requires_manual_rebase") else ""
                ) + str(mr.get("title", ""))
                self.afl_results.item(row_id, values=values)
            tags = [tag for tag in (mr.get("pipeline_tag", ""), mr.get("sonar_tag", "")) if tag]
            if self.afl_links.get(row_id):
                tags.append("linked-pair")
            if row_id in doubtful_afl:
                tags.append("doubtful-link")
            self.afl_results.item(row_id, tags=self._afl_row_tags(mr, *tags))
        self._show_selected_labels(None)

    def _enabled_mr_checks(self) -> dict[str, bool]:
        return {key: variable.get() for key, variable in self.check_vars.items()}

    def _start_auto_checks(self) -> None:
        enabled = self._enabled_mr_checks()
        if any(enabled.values()) and self.axioma_data:
            targets = []
            for row_id, mr in self.axioma_data.items():
                project = next((p for p in (self.active_config.projects if self.active_config else ()) if p.project_id == mr.get("project_id")), None)
                labels = set(str(mr.get("labels", "")).split(", "))
                if mr.get("gitlab_state") == "opened" and project and labels.intersection(project.audit_labels):
                    targets.append(row_id)
            if targets:
                self._start_check_job(targets, enabled, automatic=True)

    def _start_check_job(
        self, row_ids: list[str], enabled: dict[str, bool] | None = None, automatic: bool = False
    ) -> None:
        config = self.active_config
        if not config:
            if not automatic:
                messagebox.showwarning("Проверка MR", "Не настроен GitLab Аксиомы.", parent=self.root)
            return
        enabled = enabled or self._enabled_mr_checks()
        if not any(enabled.values()):
            if not automatic:
                messagebox.showinfo("Проверка MR", "Включите хотя бы одну проверку на вкладке «Проверки».", parent=self.root)
            return
        if self.check_thread and self.check_thread.is_alive():
            if not automatic:
                messagebox.showinfo("Проверка MR", "Проверка уже выполняется.", parent=self.root)
            return
        snapshots = [(row_id, dict(self.axioma_data[row_id])) for row_id in row_ids if row_id in self.axioma_data]
        if not snapshots:
            return
        self.check_thread = threading.Thread(
            target=self._check_worker,
            args=(config, snapshots, enabled),
            daemon=True,
            name="mr-guard-checks",
        )
        self.check_thread.start()

    def _check_worker(
        self, config: ServiceConfig, snapshots: list[tuple[str, dict[str, Any]]], enabled: dict[str, bool]
    ) -> None:
        try:
            try:
                sonar_client = SonarQubeClient(get_sonarqube_token())
            except RuntimeError:
                sonar_client = None
            for row_id, mr in snapshots:
                project = next((p for p in config.projects if p.project_id == mr.get("project_id")), None)
                if not project:
                    continue
                client = GitLabClient(project, get_project_token(project))
                sha = str(mr.get("sha", ""))
                self.events.put(("check_started", {"row_id": row_id, "sha": sha}))
                try:
                    results = run_mr_checks(client, mr, enabled, sonar_client, project, config.tracker)
                except Exception as error:
                    LOGGER.exception("Checks failed for Axioma MR !%s", mr.get("iid"))
                    results = ({"name": "internal", "passed": None, "message": str(error)},)
                self.events.put(("check_finished", {"row_id": row_id, "sha": sha, "results": results}))
        except Exception as error:
            LOGGER.exception("Could not initialize MR checks")
            self.events.put(("check_error", {"error": str(error)}))

    def _show_check_results(self, row_id: str) -> None:
        mr = self.axioma_data.get(row_id, {})
        entry = self.check_statuses.get((row_id, str(mr.get("sha", ""))))
        if not entry:
            messagebox.showinfo("Результаты проверок", "Этот MR ещё не проверялся.", parent=self.root)
            return
        icon, results = entry
        lines = [f"{icon} {item['name']}: {item['message']}" for item in results]
        messagebox.showinfo(f"Проверки MR !{mr.get('iid', '')}", "\n".join(lines), parent=self.root)

    def _start_full_review(self, row_id: str) -> None:
        mr = self.axioma_data.get(row_id)
        if not mr:
            return
        if self.review_thread and self.review_thread.is_alive():
            messagebox.showinfo("Ревью MR", "Ревью уже выполняется.", parent=self.root)
            return
        merge_request_url = self.result_urls.get(row_id, "")
        if not merge_request_url:
            messagebox.showerror("Ревью MR", "Не удалось получить ссылку на выбранный MR.", parent=self.root)
            return
        script_value = os.environ.get("AXIOMA_MR_REVIEW_SCRIPT", "").strip()
        script_path = Path(script_value) if script_value else Path.home() / "Scripts" / "review-mr-axioma.ps1"
        if not script_path.is_file():
            messagebox.showerror(
                "Ревью MR",
                f"Не найден скрипт раннера:\n{script_path}\n\n"
                "Путь можно задать переменной AXIOMA_MR_REVIEW_SCRIPT.",
                parent=self.root,
            )
            return
        powershell = self._find_powershell7()
        if not powershell:
            messagebox.showerror(
                "Ревью MR",
                "Не найден PowerShell 7 (pwsh). Установите PowerShell 7 или задайте путь "
                "в AXIOMA_MR_POWERSHELL.",
                parent=self.root,
            )
            return
        bsl_jar = self._find_bsl_language_server_jar()
        if not bsl_jar:
            messagebox.showerror(
                "Ревью MR",
                "Не найден BSL Language Server JAR. Укажите файл переменной "
                "AXIOMA_MR_BSL_JAR.",
                parent=self.root,
            )
            return
        if not messagebox.askyesno(
            "Подтвердите запуск ревью",
            "Раннер выполнит BSL LS и проверку EDT. Для EDT он при чистой рабочей копии "
            "переключится на axioma-dev, затем на базу и исходный коммит MR, выполнит "
            "обновление/сборку и вернёт текущую ветку. Проверьте, что EDT свободна от отладки; "
            "при незакоммиченных изменениях раннер остановится.\n\n"
            "Запустить ревью?",
            parent=self.root,
        ):
            return

        self.review_cancel = threading.Event()
        dialog = tk.Toplevel(self.root)
        self.review_dialog = dialog
        dialog.title(f"Ревью MR !{mr.get('iid', '')}")
        dialog.geometry("900x650")
        dialog.minsize(700, 480)
        dialog.transient(self.root)

        body = ttk.Frame(dialog, padding=12)
        body.pack(fill="both", expand=True)
        review_header = ttk.Frame(body)
        review_header.pack(fill="x", pady=(0, 8))
        self.review_summary = ttk.Label(
            review_header,
            text=f"MR !{mr.get('iid', '')}: {mr.get('title', '')}",
            wraplength=680,
            justify="left",
        )
        self.review_summary.pack(side="left", anchor="w", fill="x", expand=True)
        self.review_started_at = time.monotonic()
        self.review_timer_label = ttk.Label(
            review_header,
            text="Время: 00:00",
            font=("Segoe UI", 10, "bold"),
            foreground="#245eaa",
            anchor="e",
        )
        self.review_timer_label.pack(side="right", padx=(10, 0))
        self.review_status = ttk.Label(body, text="Запуск локального раннера…", style="Muted.TLabel")
        self.review_status.pack(anchor="w", fill="x", pady=(0, 6))
        self.review_progress = ttk.Progressbar(body, mode="indeterminate")
        self.review_progress.pack(fill="x", pady=(0, 10))
        self.review_progress.start(12)

        tabs = ttk.Notebook(body)
        tabs.pack(fill="both", expand=True)
        log_tab = ttk.Frame(tabs, padding=6)
        report_tab = ttk.Frame(tabs, padding=6)
        tabs.add(log_tab, text="Ход ревью")
        tabs.add(report_tab, text="Сводный отчет")
        self.review_tabs = tabs
        self.review_report_tab = report_tab
        self.review_result_summary = ttk.Label(
            report_tab,
            text="Краткий итог появится после завершения проверок.",
            justify="left",
            anchor="w",
            wraplength=840,
        )
        self.review_result_summary.pack(fill="x", padx=8, pady=(8, 2))
        annotation_actions = ttk.Frame(report_tab)
        annotation_actions.pack(fill="x", padx=8, pady=(4, 2))
        self.review_annotation_upload_button = ttk.Button(
            annotation_actions,
            text="Опубликовать замечания в MR",
            command=self._start_annotation_upload,
            state="disabled",
        )
        self.review_annotation_upload_button.pack(side="left")
        self.review_annotation_status = ttk.Label(
            annotation_actions,
            text="Будут опубликованы inline-замечания и отдельные общие комментарии к MR.",
            style="Muted.TLabel",
        )
        self.review_annotation_status.pack(side="left", padx=(10, 0), fill="x", expand=True)
        self.review_log = tk.Text(log_tab, wrap="word", state="disabled", font=("Consolas", 9))
        log_scroll = ttk.Scrollbar(log_tab, orient="vertical", command=self.review_log.yview)
        self.review_log.configure(yscrollcommand=log_scroll.set)
        self.review_log.pack(side="left", fill="both", expand=True)
        log_scroll.pack(side="right", fill="y")
        self.review_report = tk.Text(report_tab, wrap="word", state="disabled", font=("Segoe UI", 9))
        self.review_report.tag_configure(
            "publish_heading", foreground="#76243b", font=("Segoe UI Semibold", 10, "bold")
        )
        self.review_report.tag_configure(
            "publish_note", foreground="#76243b", font=("Segoe UI", 9)
        )
        self.review_report.tag_configure(
            "publish_none", foreground="#2e6b45", font=("Segoe UI Semibold", 10, "bold")
        )
        self.review_report.tag_configure(
            "publish_blocked", foreground="#76243b", font=("Segoe UI Semibold", 10, "bold")
        )
        self.review_report.tag_configure("report_body", foreground="#1f2a3d")
        report_scroll = ttk.Scrollbar(report_tab, orient="vertical", command=self.review_report.yview)
        self.review_report.configure(yscrollcommand=report_scroll.set)
        self.review_report.pack(side="left", fill="both", expand=True, padx=(8, 0), pady=(4, 8))
        report_scroll.pack(side="right", fill="y")

        footer = ttk.Frame(body)
        footer.pack(fill="x", pady=(10, 0))
        self.review_stop_button = ttk.Button(
            footer,
            text="Остановить",
            command=self._cancel_full_review,
        )
        self.review_stop_button.pack(side="right")

        dialog.protocol("WM_DELETE_WINDOW", self._close_review_dialog)
        self.review_thread = threading.Thread(
            target=self._full_review_worker,
            args=(str(script_path), powershell, merge_request_url, bsl_jar),
            daemon=True,
            name="axioma-mr-review-runner",
        )
        self.review_thread.start()
        self._update_review_timer()

    @staticmethod
    def _find_powershell7() -> str | None:
        override = os.environ.get("AXIOMA_MR_POWERSHELL", "").strip()
        candidates = [Path(override)] if override else []
        candidates.extend((
            Path(shutil.which("pwsh") or ""),
            Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "PowerShell" / "7" / "pwsh.exe",
            Path(os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData/Local")))
            / "Programs" / "PowerShell" / "7" / "pwsh.exe",
            Path.home() / ".cache" / "codex-runtimes" / "codex-primary-runtime"
            / "dependencies" / "native" / "powershell" / "pwsh.exe",
        ))
        runtime_root = Path.home() / ".cache" / "codex-runtimes"
        if runtime_root.is_dir():
            candidates.extend(sorted(runtime_root.glob("*/dependencies/native/powershell/pwsh.exe")))
        return next((str(path) for path in candidates if str(path) and path.is_file()), None)

    @staticmethod
    def _find_bsl_language_server_jar() -> str | None:
        override = os.environ.get("AXIOMA_MR_BSL_JAR", "").strip()
        candidates = [Path(override)] if override else []
        roaming = Path(os.environ.get("APPDATA", str(Path.home() / "AppData/Roaming")))
        extension_root = (
            roaming / "Code" / "User" / "globalStorage" / "1c-syntax.language-1c-bsl"
            / "bsl-language-server"
        )
        candidates.append(
            extension_root / "v1.1.0-rc.9" / "bsl-language-server" / "app"
            / "bsl-language-server-1.1.0-rc.9-exec.jar"
        )
        if extension_root.is_dir():
            candidates.extend(sorted(
                extension_root.glob("*/bsl-language-server/app/*-exec.jar"),
                key=lambda path: path.stat().st_mtime,
                reverse=True,
            ))
        return next((str(path) for path in candidates if path.is_file()), None)

    def _append_review_log(self, line: str) -> None:
        if self.review_log is None:
            return
        try:
            if not self.review_log.winfo_exists():
                return
            self.review_log.configure(state="normal")
            self._insert_ansi_text(line.rstrip() + "\n")
            self.review_log.see("end")
            self.review_log.configure(state="disabled")
            if self.review_status is not None and line.strip():
                self.review_status.configure(text=line.strip()[:300])
        except tk.TclError:
            return

    def _insert_ansi_text(self, text: str) -> None:
        """Render ANSI SGR colors as Tk text tags instead of showing escape bytes."""
        if self.review_log is None:
            return
        palette = {
            30: "#333333", 31: "#c62828", 32: "#287d32", 33: "#8a6500",
            34: "#245eaa", 35: "#8750a1", 36: "#087f8c", 37: "#555555",
            90: "#777777", 91: "#e53935", 92: "#2e8b3c", 93: "#a07800",
            94: "#3478c8", 95: "#a05ab5", 96: "#1399a8", 97: "#222222",
        }
        state = getattr(self, "_review_ansi_state", {"fg": None, "bold": False})
        cursor = 0
        sgr = re.compile(r"\x1b\[([0-9;]*)m")
        for match in sgr.finditer(text):
            if match.start() > cursor:
                self._insert_ansi_segment(text[cursor:match.start()], state)
            codes = [int(value) if value else 0 for value in match.group(1).split(";")]
            for code in codes:
                if code == 0:
                    state = {"fg": None, "bold": False}
                elif code == 1:
                    state["bold"] = True
                elif code in (22,):
                    state["bold"] = False
                elif code == 39:
                    state["fg"] = None
                elif code in palette:
                    state["fg"] = palette[code]
            cursor = match.end()
        if cursor < len(text):
            self._insert_ansi_segment(text[cursor:], state)
        self._review_ansi_state = state

    def _insert_ansi_segment(self, text: str, state: dict[str, object]) -> None:
        if not text or self.review_log is None:
            return
        # Drop unsupported terminal control sequences while keeping their text.
        text = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", text)
        tags: tuple[str, ...] = ()
        foreground = state.get("fg")
        if foreground:
            tag = f"review-fg-{str(foreground).lstrip('#')}"
            self.review_log.tag_configure(tag, foreground=foreground)
            tags += (tag,)
        if state.get("bold"):
            self.review_log.tag_configure("review-bold", font=("Consolas", 9, "bold"))
            tags += ("review-bold",)
        self.review_log.insert("end", text, tags)

    def _full_review_worker(
        self, script_path: str, powershell: str, merge_request_url: str, bsl_jar: str
    ) -> None:
        process: subprocess.Popen[str] | None = None
        output_lines: list[str] = []
        try:
            arguments = [
                powershell,
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                script_path,
                merge_request_url,
                "-SkipCertificateValidation",
                "-ConfirmEdtReview",
                "-BslJarPath",
                bsl_jar,
            ]
            creationflags = 0
            if os.name == "nt":
                creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            process = subprocess.Popen(
                arguments,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
                creationflags=creationflags,
            )
            lines: queue.Queue[str | None] = queue.Queue()

            def read_output() -> None:
                assert process is not None and process.stdout is not None
                try:
                    for line in process.stdout:
                        lines.put(line.rstrip("\r\n"))
                finally:
                    lines.put(None)

            reader = threading.Thread(target=read_output, daemon=True, name="axioma-mr-review-output")
            reader.start()
            output_closed = False
            while process.poll() is None or not output_closed:
                if self.review_cancel.is_set() and process.poll() is None:
                    try:
                        subprocess.run(
                            ["taskkill.exe", "/PID", str(process.pid), "/T", "/F"],
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                            timeout=5,
                            check=False,
                            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                        )
                    except (OSError, subprocess.TimeoutExpired):
                        process.kill()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                try:
                    line = lines.get(timeout=0.25)
                except queue.Empty:
                    continue
                if line is None:
                    output_closed = True
                else:
                    output_lines.append(line)
                    self.events.put(("review_log", {"line": line}))
            reader.join(timeout=1)
            return_code = process.wait()
            report_path = next(
                (match.group(1).strip() for line in reversed(output_lines)
                 if (match := re.search(r"^Local report:\s*(.+)$", line))),
                "",
            )
            annotations_path = next(
                (match.group(1).strip() for line in reversed(output_lines)
                 if (match := re.search(r"^Annotation export:\s*(.+)$", line))),
                "",
            )
            report_text = ""
            if return_code == 0 and report_path:
                try:
                    report_text = Path(report_path).read_text(encoding="utf-8-sig")
                except OSError as error:
                    output_lines.append(f"Не удалось прочитать отчет {report_path}: {error}")
            self.events.put(("review_finished", {
                "return_code": return_code,
                "cancelled": self.review_cancel.is_set(),
                "report_path": report_path,
                "annotations_path": annotations_path,
                "report": report_text,
                "summary": self._review_summary_from_output(output_lines),
            }))
        except Exception as error:
            if process and process.poll() is None:
                process.kill()
            self.events.put(("review_finished", {
                "return_code": -1,
                "cancelled": self.review_cancel.is_set(),
                "error": str(error),
                "report_path": "",
                "annotations_path": "",
                "report": "",
                "summary": (),
            }))

    @staticmethod
    def _review_summary_from_output(lines: list[str]) -> tuple[str, ...]:
        prefixes = (
            "Changed BSL files analyzed:",
            "Diagnostics on added lines:",
            "Diagnostics intersecting diff hunks:",
            "New EDT findings:",
            "WARNING: EDT review was not completed",
            "Local report:",
            "Annotation export:",
        )
        plain_lines = (
            re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", line).strip()
            for line in lines
        )
        return tuple(line for line in plain_lines if line.startswith(prefixes))

    @staticmethod
    def _review_brief_summary(
        lines: list[str], return_code: int, error: str = ""
    ) -> tuple[str, str]:
        if return_code != 0:
            detail = error or f"Код завершения: {return_code}"
            return (f"Ревью завершилось с ошибкой. {detail}", "#b3261e")

        def metric(prefix: str) -> int | None:
            for line in lines:
                match = re.match(rf"^{re.escape(prefix)}\s*(\d+)\s*$", line.strip())
                if match:
                    return int(match.group(1))
            return None

        bsl_files = metric("Changed BSL files analyzed:")
        bsl_new = metric("Diagnostics on added lines:")
        bsl_context = metric("Diagnostics intersecting diff hunks:")
        edt_new = metric("New EDT findings:")
        edt_warning = next(
            (line.partition(":")[2].strip() for line in lines
             if "EDT review was not completed" in line),
            "",
        )
        if edt_warning:
            headline, color = "Проверка завершена частично: EDT-проверка пропущена.", "#9a6700"
        elif bsl_new == 0 and edt_new == 0:
            headline, color = "Новых замечаний по проверенным правилам не найдено.", "#287d32"
        elif bsl_new is not None or edt_new is not None:
            headline, color = "Есть новые замечания — проверьте подробный отчет.", "#b3261e"
        else:
            headline, color = "Ревью завершено; краткие метрики в выводе раннера не найдены.", "#555555"

        details = []
        if bsl_files is not None:
            details.append(f"BSL LS: файлов проверено — {bsl_files}; новых диагностик на добавленных строках — {bsl_new if bsl_new is not None else 'нет данных'}.")
            if bsl_context is not None:
                details.append(f"Диагностик в контексте diff — {bsl_context} (могут быть существующими).")
        if edt_new is not None:
            details.append(f"EDT: новых замечаний — {edt_new}.")
        if edt_warning:
            details.append(f"Причина: {edt_warning}")
        return (headline + ("\n" + "\n".join(details) if details else ""), color)

    def _finish_full_review(self, payload: dict[str, Any]) -> None:
        self._update_review_timer(schedule=False)
        if payload.get("cancelled"):
            status = "Ревью остановлено пользователем."
        elif payload.get("return_code") == 0:
            status = "Ревью завершено успешно."
        else:
            detail = payload.get("error") or f"Код завершения: {payload.get('return_code')}"
            status = f"Ревью завершилось с ошибкой. {detail}"
        if self.review_status is not None:
            try:
                self.review_status.configure(text=status)
            except tk.TclError:
                pass
        if self.review_progress is not None:
            try:
                self.review_progress.stop()
                self.review_progress.configure(mode="determinate", maximum=1, value=1 if payload.get("return_code") == 0 else 0)
            except tk.TclError:
                pass
        if self.review_stop_button is not None:
            try:
                self.review_stop_button.configure(state="disabled", text="Закрыть", command=self._close_review_dialog)
            except tk.TclError:
                pass
        summary = payload.get("summary", ())
        if summary:
            self._append_review_log("\nИтог:\n" + "\n".join(summary))
        brief_summary, summary_color = self._review_brief_summary(
            list(payload.get("summary", ())),
            int(payload.get("return_code", -1)),
            str(payload.get("error", "")),
        )
        if self.review_result_summary is not None:
            try:
                self.review_result_summary.configure(text=brief_summary, foreground=summary_color)
            except tk.TclError:
                pass
        report = str(payload.get("report", ""))
        self.review_annotations_path = str(payload.get("annotations_path", ""))
        publish_allowed = payload.get("return_code") == 0 and not payload.get("cancelled")
        self._render_review_report(report, allow=publish_allowed)
        if self.review_tabs is not None and self.review_report_tab is not None:
            try:
                self.review_tabs.select(self.review_report_tab)
            except tk.TclError:
                pass
        report_path = str(payload.get("report_path", ""))
        if report_path:
            self._append_review_log(f"Полный отчет сохранен: {report_path}")
        self._refresh_annotation_publish_action(
            allow=publish_allowed
        )

    def _render_review_report(self, report: str, allow: bool) -> None:
        widget = self.review_report
        if widget is None:
            return
        try:
            inline_notes, general_notes, blocked_count, error = self._read_review_annotations(
                self.review_annotations_path
            )
            widget.configure(state="normal")
            widget.delete("1.0", "end")
            if not allow:
                widget.insert(
                    "end",
                    "В GitLab не будет отправлено ни одного замечания: ревью завершилось с ошибкой или было остановлено.\n",
                    "publish_blocked",
                )
            elif error:
                widget.insert("end", f"Не удалось подготовить публикацию: {error}\n", "publish_blocked")
            elif blocked_count:
                widget.insert(
                    "end",
                    f"Спорные замечания ({blocked_count}) не будут отправлены из-за расхождения параметров правил.\n",
                    "publish_blocked",
                )
            if not inline_notes and not general_notes and not blocked_count:
                widget.insert("end", "В GitLab не будет отправлено новых замечаний.\n", "publish_none")
            elif inline_notes or general_notes:
                widget.insert(
                    "end",
                    f"К публикации в GitLab: {len(inline_notes) + len(general_notes)} замечаний "
                    f"({len(inline_notes)} inline, {len(general_notes)} общих).\n",
                    "publish_heading",
                )
                if inline_notes:
                    widget.insert("end", "\nInline-замечания:\n", "publish_heading")
                    for index, note in enumerate(inline_notes, start=1):
                        position = note.get("position") or {}
                        line = position.get("new_line", position.get("old_line", note.get("line", "?")))
                        file_path = str(note.get("file", ""))
                        severity = str(note.get("severity", "INFO")).upper()
                        rule = str(note.get("rule", ""))
                        body = str(note.get("body", "")).strip()
                        widget.insert(
                            "end",
                            f"{index}. [{severity}] {rule} — {file_path}:{line}\n",
                            "publish_note",
                        )
                        if body:
                            indented_body = body.replace("\r", "").replace("\n", "\n   ")
                            widget.insert("end", f"   {indented_body}\n", "publish_note")
                if general_notes:
                    widget.insert("end", "\nОбщие замечания к MR:\n", "publish_heading")
                    for index, note in enumerate(general_notes, start=1):
                        severity = str(note.get("severity", "INFO")).upper()
                        rule = str(note.get("rule", ""))
                        file_path = str(note.get("file", ""))
                        line = note.get("line")
                        location = f"{file_path}:{line}" if file_path and line else file_path
                        body = str(note.get("body", "")).strip()
                        suffix = f" — {location}" if location else ""
                        widget.insert("end", f"{index}. [{severity}] {rule}{suffix}\n", "publish_note")
                        if body:
                            indented_body = body.replace("\r", "").replace("\n", "\n   ")
                            widget.insert("end", f"   {indented_body}\n", "publish_note")
            if report:
                widget.insert("end", "\n" + "─" * 72 + "\n\n", "report_body")
                widget.insert("end", report, "report_body")
            widget.configure(state="disabled")
        except tk.TclError:
            pass

    @staticmethod
    def _read_review_annotations(
        path: str,
    ) -> tuple[list[dict[str, Any]], list[dict[str, Any]], int, str]:
        if not path:
            return [], [], 0, "Файл экспорта замечаний не найден."
        try:
            export = json.loads(Path(path).read_text(encoding="utf-8-sig"))
        except (OSError, json.JSONDecodeError) as error:
            return [], [], 0, f"Не удалось прочитать экспорт замечаний: {error}"
        if int(export.get("schemaVersion", 0)) != 1:
            return [], [], 0, "Неизвестный формат экспорта замечаний."
        url = str(export.get("mergeRequest", {}).get("url", ""))
        if "192.168.202.254" not in url or export.get("project") != "aflt/kazna/aflt.uh":
            return [], [], 0, "Экспорт не относится к MR Аксиомы."
        inline_notes: list[dict[str, Any]] = []
        general_notes: list[dict[str, Any]] = []
        blocked_count = 0
        seen: set[tuple[str, str, int, str]] = set()
        all_notes = list(export.get("diffNotes", [])) + list(export.get("mrNotes", []))
        for note in all_notes:
            if note.get("uploadEligible") is False:
                blocked_count += 1
                continue
            key = (
                str(note.get("rule", "")), str(note.get("file", "")),
                int(note.get("line") or 0), str(note.get("body", "")),
            )
            if key in seen:
                continue
            seen.add(key)
            position = note.get("position") or {}
            required = ("position_type", "base_sha", "start_sha", "head_sha", "old_path", "new_path")
            has_position = (
                note.get("type") == "diff_note"
                and all(position.get(key) for key in required)
                and (position.get("new_line") or position.get("old_line"))
            )
            if has_position:
                inline_notes.append(note)
            elif note.get("type") == "mr_note":
                general_notes.append(note)
        return inline_notes, general_notes, blocked_count, ""

    def _refresh_annotation_publish_action(self, allow: bool) -> None:
        if self.review_annotation_upload_button is None or self.review_annotation_status is None:
            return
        inline_notes, general_notes, blocked_count, error = self._read_review_annotations(self.review_annotations_path)
        if not allow:
            self.review_annotation_upload_button.configure(state="disabled")
            self.review_annotation_status.configure(text="Публикация доступна только после успешного ревью.")
        elif error:
            self.review_annotation_upload_button.configure(state="disabled")
            self.review_annotation_status.configure(text=error)
        elif inline_notes or general_notes:
            self.review_annotation_upload_button.configure(state="normal")
            blocked_suffix = f" Исключено спорных: {blocked_count}." if blocked_count else ""
            self.review_annotation_status.configure(
                text=f"К публикации: {len(inline_notes)} inline и {len(general_notes)} общих замечаний.{blocked_suffix}"
            )
        elif blocked_count:
            self.review_annotation_upload_button.configure(state="disabled")
            self.review_annotation_status.configure(
                text=f"Нет безопасных замечаний для публикации. Исключено спорных: {blocked_count}."
            )
        else:
            self.review_annotation_upload_button.configure(state="disabled")
            self.review_annotation_status.configure(text="В отчете нет замечаний для публикации.")

    def _start_annotation_upload(self) -> None:
        if self.review_thread and self.review_thread.is_alive():
            return
        inline_notes, general_notes, blocked_count, error = self._read_review_annotations(self.review_annotations_path)
        if error or (not inline_notes and not general_notes):
            if blocked_count and not error:
                error = f"Нет безопасных замечаний для публикации. {blocked_count} спорных замечаний исключены из-за расхождения параметров правил."
            messagebox.showinfo(
                "Замечания MR",
                error or "В отчете нет замечаний для публикации.",
                parent=self.review_dialog,
            )
            return
        script_value = os.environ.get("AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT", "").strip()
        script_path = Path(script_value) if script_value else Path.home() / "Scripts" / "upload-mr-annotations.ps1"
        if not script_path.is_file():
            messagebox.showerror(
                "Публикация замечаний",
                f"Не найден скрипт публикации:\n{script_path}\n\n"
                "Можно задать путь в AXIOMA_MR_ANNOTATION_UPLOAD_SCRIPT.",
                parent=self.review_dialog,
            )
            return
        powershell = self._find_powershell7()
        if not powershell:
            messagebox.showerror("Публикация замечаний", "Не найден PowerShell 7 (pwsh).", parent=self.review_dialog)
            return

        notes = [("inline", note) for note in inline_notes] + [("общий", note) for note in general_notes]
        export = json.loads(Path(self.review_annotations_path).read_text(encoding="utf-8-sig"))
        mr_match = re.search(r"/merge_requests/(\d+)", str(export["mergeRequest"]["url"]))
        mr_number = mr_match.group(1) if mr_match else "?"
        selected = self._choose_annotations_for_upload(notes, blocked_count, mr_number)
        if selected is None:
            return
        if not selected:
            messagebox.showinfo("Публикация замечаний", "Не выбрано ни одного замечания.", parent=self.review_dialog)
            return

        selected_export = dict(export)
        selected_export["diffNotes"] = [note for kind, note in selected if kind == "inline"]
        selected_export["mrNotes"] = [note for kind, note in selected if kind == "общий"]
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", suffix=".json", prefix="axioma-mr-publish-", delete=False
            ) as selected_file:
                json.dump(selected_export, selected_file, ensure_ascii=False, indent=2)
                selected_annotations_path = selected_file.name
        except (OSError, TypeError, ValueError) as error:
            messagebox.showerror(
                "Публикация замечаний",
                f"Не удалось подготовить выбранные замечания для загрузки:\n{error}",
                parent=self.review_dialog,
            )
            return

        self.review_cancel.clear()
        if self.review_annotation_upload_button is not None:
            self.review_annotation_upload_button.configure(state="disabled")
        if self.review_annotation_status is not None:
            self.review_annotation_status.configure(text="Публикую inline и общие замечания в GitLab…")
        if self.review_status is not None:
            self.review_status.configure(text="Публикация замечаний в GitLab…")
        if self.review_progress is not None:
            self.review_progress.stop()
            self.review_progress.configure(mode="indeterminate")
            self.review_progress.start(12)
        if self.review_stop_button is not None:
            self.review_stop_button.configure(state="normal", text="Отменить публикацию", command=self._cancel_full_review)
        self.review_thread = threading.Thread(
            target=self._annotation_upload_worker,
            args=(str(script_path), powershell, selected_annotations_path, True),
            daemon=True,
            name="axioma-mr-annotation-uploader",
        )
        self.review_thread.start()

    def _choose_annotations_for_upload(
        self,
        notes: list[tuple[str, dict[str, Any]]],
        blocked_count: int,
        mr_number: str,
    ) -> list[tuple[str, dict[str, Any]]] | None:
        dialog = tk.Toplevel(self.review_dialog)
        dialog.title(f"Выбор замечаний для публикации — MR !{mr_number}")
        dialog.geometry("900x700")
        dialog.minsize(680, 420)
        dialog.transient(self.review_dialog)
        dialog.grab_set()

        ttk.Label(
            dialog,
            text=f"Отметьте замечания для публикации в MR !{mr_number}. Все доступные замечания включены.",
            wraplength=850,
        ).pack(anchor="w", padx=14, pady=(12, 4))
        note_count = tk.StringVar()
        if blocked_count:
            ttk.Label(
                dialog,
                text=f"Спорные замечания: {blocked_count}. Они исключены из списка и не будут опубликованы.",
                foreground="#76243b",
                wraplength=850,
            ).pack(anchor="w", padx=14, pady=(0, 6))
        ttk.Label(dialog, textvariable=note_count).pack(anchor="w", padx=14, pady=(0, 5))

        list_host = ttk.Frame(dialog)
        list_host.pack(fill="both", expand=True, padx=12, pady=(0, 8))
        canvas = tk.Canvas(list_host, highlightthickness=0, borderwidth=0)
        scrollbar = ttk.Scrollbar(list_host, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=scrollbar.set)
        scrollbar.pack(side="right", fill="y")
        canvas.pack(side="left", fill="both", expand=True)
        rows = ttk.Frame(canvas)
        window_id = canvas.create_window((0, 0), window=rows, anchor="nw")
        rows.bind("<Configure>", lambda _event: canvas.configure(scrollregion=canvas.bbox("all")))
        detail_labels: list[ttk.Label] = []

        def resize_rows(event: tk.Event) -> None:
            canvas.itemconfigure(window_id, width=event.width)
            wraplength = max(360, event.width - 54)
            for label in detail_labels:
                label.configure(wraplength=wraplength)

        def scroll_list(event: tk.Event) -> str:
            canvas.yview_scroll(int(-event.delta / 120), "units")
            return "break"

        canvas.bind("<Configure>", resize_rows)
        canvas.bind("<MouseWheel>", scroll_list)
        rows.bind("<MouseWheel>", scroll_list)

        selected_vars: list[tk.BooleanVar] = []
        for index, (kind, note) in enumerate(notes):
            card = ttk.Frame(rows, padding=(8, 6))
            card.pack(fill="x", padx=4, pady=3)
            card.bind("<MouseWheel>", scroll_list)
            position = note.get("position") or {}
            line = position.get("new_line", position.get("old_line")) if kind == "inline" else note.get("line")
            location = f"{note.get('file', '')}:{line}" if note.get("file") and line else "МР целиком"
            diff_scope = "В diff" if kind == "inline" else "Вне diff"
            variable = tk.BooleanVar(value=True)
            selected_vars.append(variable)
            check = ttk.Checkbutton(
                card,
                text=f"{index + 1}. {diff_scope} · {kind.capitalize()} · [{str(note.get('severity', 'INFO')).upper()}] {note.get('rule', '')}",
                variable=variable,
            )
            check.pack(anchor="w")
            check.bind("<MouseWheel>", scroll_list)
            location_label = ttk.Label(card, text=location, wraplength=820, justify="left")
            location_label.pack(anchor="w", padx=(24, 4), pady=(2, 0))
            location_label.bind("<MouseWheel>", scroll_list)
            detail_labels.append(location_label)
            body = str(note.get("body", "")).strip()
            if body:
                body_label = ttk.Label(card, text=body, wraplength=820, justify="left")
                body_label.pack(anchor="w", padx=(24, 4), pady=(2, 0))
                body_label.bind("<MouseWheel>", scroll_list)
                detail_labels.append(body_label)
            ttk.Separator(rows, orient="horizontal").pack(fill="x", padx=4)

        def update_count() -> None:
            count = sum(variable.get() for variable in selected_vars)
            note_count.set(f"Выбрано: {count} из {len(notes)}")
            publish_button.configure(text=f"Опубликовать выбранные ({count})", state="normal" if count else "disabled")

        result: dict[str, Any] = {"selected": None}
        footer = ttk.Frame(dialog, padding=(12, 0, 12, 12))
        footer.pack(fill="x")
        selection_tools = ttk.Frame(footer)
        selection_tools.pack(side="left")

        def set_all(value: bool) -> None:
            for variable in selected_vars:
                variable.set(value)
            update_count()

        ttk.Button(selection_tools, text="Выбрать все", command=lambda: set_all(True)).pack(side="left")
        ttk.Button(selection_tools, text="Снять все", command=lambda: set_all(False)).pack(side="left", padx=(6, 0))
        ttk.Button(footer, text="Отмена", command=dialog.destroy).pack(side="right")

        def accept() -> None:
            result["selected"] = [item for item, variable in zip(notes, selected_vars) if variable.get()]
            dialog.destroy()

        publish_button = ttk.Button(footer, text="Опубликовать выбранные", command=accept)
        publish_button.pack(side="right", padx=(0, 8))
        for variable in selected_vars:
            variable.trace_add("write", lambda *_args: update_count())
        update_count()
        dialog.protocol("WM_DELETE_WINDOW", dialog.destroy)
        dialog.wait_window()
        return result["selected"]

    def _annotation_upload_worker(
        self, script_path: str, powershell: str, annotations_path: str, cleanup_annotations: bool = False
    ) -> None:
        process: subprocess.Popen[str] | None = None
        output_lines: list[str] = []
        try:
            arguments = [
                powershell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script_path,
                annotations_path, "-Apply", "-ConfirmUpload",
            ]
            creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0
            process = subprocess.Popen(
                arguments,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
                creationflags=creationflags,
            )
            lines: queue.Queue[str | None] = queue.Queue()

            def read_output() -> None:
                assert process is not None and process.stdout is not None
                try:
                    for line in process.stdout:
                        lines.put(line.rstrip("\r\n"))
                finally:
                    lines.put(None)

            reader = threading.Thread(target=read_output, daemon=True, name="axioma-mr-annotation-output")
            reader.start()
            output_closed = False
            while process.poll() is None or not output_closed:
                if self.review_cancel.is_set() and process.poll() is None:
                    try:
                        subprocess.run(
                            ["taskkill.exe", "/PID", str(process.pid), "/T", "/F"],
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            timeout=5, check=False, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
                        )
                    except (OSError, subprocess.TimeoutExpired):
                        process.kill()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                try:
                    line = lines.get(timeout=0.25)
                except queue.Empty:
                    continue
                if line is None:
                    output_closed = True
                else:
                    output_lines.append(line)
                    self.events.put(("annotation_publish_log", {"line": line}))
            reader.join(timeout=1)
            return_code = process.wait()
            self.events.put(("annotation_publish_finished", {
                "return_code": return_code,
                "cancelled": self.review_cancel.is_set(),
                "lines": output_lines,
            }))
        except Exception as error:
            if process and process.poll() is None:
                process.kill()
            self.events.put(("annotation_publish_finished", {
                "return_code": -1, "cancelled": self.review_cancel.is_set(),
                "error": str(error), "lines": output_lines,
            }))
        finally:
            if cleanup_annotations:
                try:
                    Path(annotations_path).unlink(missing_ok=True)
                except OSError:
                    pass

    def _finish_annotation_publish(self, payload: dict[str, Any]) -> None:
        return_code = int(payload.get("return_code", -1))
        cancelled = bool(payload.get("cancelled"))
        lines = list(payload.get("lines", ()))
        created = sum("Created GitLab discussion" in line for line in lines)
        created_inline = sum("Created inline diff discussion" in line for line in lines)
        created_general = sum("Created general MR discussion" in line for line in lines)
        skipped = sum("Skipped duplicate annotation" in line for line in lines)
        if cancelled:
            status = "Публикация остановлена."
        elif return_code == 0:
            if created_inline or created_general:
                status = f"Опубликовано: {created_inline} inline и {created_general} общих обсуждений; повторов пропущено: {skipped}."
            else:
                status = f"Опубликовано обсуждений: {created}; повторов пропущено: {skipped}."
        else:
            error_detail = str(payload.get("error") or "").strip()
            if not error_detail:
                useful_lines = [
                    line for line in lines
                    if re.search(r"(?i)(ошиб|error|exception|failed|denied|unauthori[sz]ed|forbidden|HTTP \d{3}|не удалось|не найден|обязателен)", line)
                ]
                error_detail = "\n".join(useful_lines[-12:] or lines[-12:]).strip()
            status = f"Не удалось опубликовать замечания (код {return_code})."
            if error_detail:
                messagebox.showerror(
                    "Ошибка публикации замечаний",
                    f"{status}\n\n{error_detail[-3500:]}",
                    parent=self.review_dialog,
                )
        if self.review_status is not None:
            self.review_status.configure(text=status)
        if self.review_progress is not None:
            self.review_progress.stop()
            self.review_progress.configure(mode="determinate", maximum=1, value=1 if return_code == 0 else 0)
        if self.review_stop_button is not None:
            self.review_stop_button.configure(state="disabled", text="Закрыть", command=self._close_review_dialog)
        if self.review_annotation_status is not None:
            self.review_annotation_status.configure(text=status)
        if (return_code != 0 or cancelled) and self.review_annotation_upload_button is not None:
            self.review_annotation_upload_button.configure(state="normal")

    def _cancel_full_review(self) -> None:
        self.review_cancel.set()
        if self.review_status is not None:
            self.review_status.configure(text="Останавливаю текущую операцию…")
        if self.review_stop_button is not None:
            self.review_stop_button.configure(state="disabled")

    def _update_review_timer(self, schedule: bool = True) -> None:
        if self.review_started_at is None or self.review_timer_label is None:
            return
        elapsed = max(0, int(time.monotonic() - self.review_started_at))
        hours, remainder = divmod(elapsed, 3600)
        minutes, seconds = divmod(remainder, 60)
        value = f"{hours:02d}:{minutes:02d}:{seconds:02d}" if hours else f"{minutes:02d}:{seconds:02d}"
        try:
            self.review_timer_label.configure(text=f"Время ревью: {value}")
            if schedule and self.review_thread and self.review_thread.is_alive():
                self.review_timer_after = self.root.after(1000, self._update_review_timer)
            else:
                self.review_timer_after = None
        except tk.TclError:
            self.review_timer_after = None

    def _close_review_dialog(self) -> None:
        if self.review_timer_after is not None:
            try:
                self.root.after_cancel(self.review_timer_after)
            except tk.TclError:
                pass
            self.review_timer_after = None
        if self.review_thread and self.review_thread.is_alive():
            self._cancel_full_review()
        if self.review_dialog is not None:
            try:
                self.review_dialog.destroy()
            except tk.TclError:
                pass
        self.review_dialog = None
        self.review_status = None
        self.review_timer_label = None
        self.review_started_at = None
        self.review_log = None
        self.review_report = None
        self.review_progress = None
        self.review_stop_button = None
        self.review_summary = None
        self.review_result_summary = None
        self.review_tabs = None
        self.review_report_tab = None
        self.review_annotation_upload_button = None
        self.review_annotation_status = None
        self.review_annotations_path = ""


    @staticmethod
    def _aflt_references(*values: str) -> set[str]:
        return {f"AFLT-{value}" for value in re.findall(r"AFLT-(\d+)", " ".join(values), re.IGNORECASE)}

    def _build_mr_links(self) -> None:
        self.axioma_links.clear()
        self.axioma_number_links.clear()
        self.afl_links.clear()
        for axioma_id, axioma in self.axioma_data.items():
            refs = self._aflt_references(axioma.get("source_branch", ""), axioma.get("title", ""))
            linked = tuple(
                afl_id for afl_id, afl in self.afl_data.items()
                if refs.intersection(afl.get("references", ()))
            )
            self.axioma_links[axioma_id] = linked
            self.axioma_number_links[axioma_id] = linked
            for afl_id in linked:
                self.afl_links[afl_id] = (*self.afl_links.get(afl_id, ()), axioma_id)
        for row_id, result in self.axioma_data.items():
            if self.axioma_links.get(row_id):
                tags = ("manual-rebase", "linked-pair") if result.get("requires_manual_rebase") else ("linked-pair",)
                self.results.item(row_id, tags=tags)
        for row_id in self.afl_links:
            result = self.afl_data[row_id]
            tags = self._afl_row_tags(result, "linked-pair", result.get("pipeline_tag", ""), result.get("sonar_tag", ""))
            self.afl_results.item(row_id, tags=tags)

    def _start_code_matching(self) -> None:
        config = self.active_config
        if not config or not config.linked_gitlab or not self.axioma_data:
            return
        if self.code_match_thread and self.code_match_thread.is_alive():
            self.code_match_rerun_requested = True
            LOGGER.info("Code matching is already running; request a pass for the latest table snapshot")
            return
        self.code_match_rerun_requested = False
        axioma_mrs = []
        for row_id, mr in self.axioma_data.items():
            refs = self._aflt_references(mr.get("source_branch", ""), mr.get("title", ""))
            linked_ids = [
                afl_id for afl_id, afl in self.afl_data.items()
                if refs.intersection(afl.get("references", ()))
            ]
            axioma_mrs.append({**mr, "row_id": row_id, "linked_ids": linked_ids})
        afl_mrs = [{**mr, "row_id": row_id} for row_id, mr in self.afl_data.items()]
        self.progress_detail.configure(text="В фоне оценивается сходство кода связанных MR…")
        self.code_match_thread = threading.Thread(
            target=self._code_matching_worker,
            args=(config, axioma_mrs, afl_mrs),
            daemon=True,
            name="mr-guard-code-matcher",
        )
        self.code_match_thread.start()

    def _code_matching_worker(
        self, config: ServiceConfig, axioma_mrs: list[dict[str, Any]], afl_mrs: list[dict[str, Any]]
    ) -> None:
        try:
            linked_config = config.linked_gitlab
            assert linked_config is not None
            source_project = next(
                project for project in config.projects if project.project_id == linked_config.source_project_id
            )
            # Background matching must not use the normal multi-retry API timeout:
            # it can issue dozens of diff requests and otherwise delay even obvious links.
            axioma_client = GitLabClient(
                source_project, get_project_token(source_project), timeout_seconds=8, max_attempts=1
            )
            afl_client = GitLabClient(
                linked_config, get_project_token(linked_config), timeout_seconds=8, max_attempts=1
            )
            completed_all = afl_client.list_recent_completed_linked_mrs(linked_config.label, limit=100)
            completed = limit_completed_candidates(axioma_mrs, completed_all, days=45, limit=30)
            completed = afl_client.enrich_completed_mr_references(completed)
            LOGGER.info(
                "Code matching started: %s Axioma candidate(s), %s open AFL candidate(s), %s recent merged candidate(s)",
                sum(not mr.get("linked_ids") for mr in axioma_mrs), len(afl_mrs), len(completed),
            )
            # Resolve missing links before the more expensive informational scoring
            # of already-linked pairs, so a known exact code match appears promptly.
            matches = find_code_matches(
                axioma_mrs, afl_mrs + completed, axioma_client, afl_client, self.link_match_cache
            )
            LOGGER.info("Code matching finished: found %s candidate relation(s)", len(matches))
            self.events.put(("code_matches", {"matches": matches, "completed": completed}))
            if config.tracker and (config.tracker.auto_set_atp or config.tracker.auto_set_release):
                try:
                    messages = apply_tracker_automation(
                        config.tracker, axioma_mrs, afl_mrs, completed_all, afl_client
                    )
                    self.events.put(("tracker_automation", {"messages": messages}))
                except Exception as error:
                    LOGGER.exception("Tracker automation failed")
                    self.events.put(("tracker_automation", {"messages": (f"Ошибка автоматизации: {error}",)}))
            evaluations = evaluate_linked_code_similarity(
                axioma_mrs, afl_mrs, axioma_client, afl_client, self.link_match_cache
            )
            self.events.put(("link_similarity", {"evaluations": evaluations}))
        except Exception as error:
            LOGGER.warning("Background code-based MR matching failed: %s", error)
            self.events.put(("code_match_error", {"error": str(error)}))
        finally:
            self.events.put(("code_match_worker_finished", {}))

    def _restart_pending_code_match(self) -> None:
        if not self.code_match_rerun_requested:
            return
        if self.code_match_thread and self.code_match_thread.is_alive():
            self.root.after(100, self._restart_pending_code_match)
            return
        self.code_match_rerun_requested = False
        self._start_code_matching()

    def _show_selected_labels(self, event: tk.Event[Any] | None) -> None:
        tree = event.widget if event is not None else self.active_results_tree
        self.active_results_tree = tree
        selection = tree.selection()
        if not selection:
            return
        row_id = selection[0]
        self.relation_url = ""
        self.relation_text.configure(foreground="#6c788b", font=("Segoe UI", 9))
        if tree is self.results:
            styles = self.result_label_styles.get(row_id, ())
            linked_ids = self.axioma_links.get(row_id, ())
            linked_names = [f"!{self.afl_data[key]['iid']}" for key in linked_ids]
            evaluations = [self.link_similarity.get((row_id, key)) for key in linked_ids]
            afl_styles = [
                style
                for key in linked_ids
                for style in self.afl_label_styles.get(key, ())
            ]
            completed_match = self.code_match_info.get(row_id, {}).get("completed_mr")
            if completed_match:
                afl_styles.extend(completed_match.get("label_styles", ()))
        else:
            styles = self.afl_label_styles.get(row_id, ())
            linked_ids = self.afl_links.get(row_id, ())
            linked_names = [f"!{self.axioma_data[key]['iid']}" for key in linked_ids]
            evaluations = [self.link_similarity.get((key, row_id)) for key in linked_ids]
            afl_styles = []
        for child in self.selected_labels_frame.winfo_children():
            child.destroy()
        for name, background, foreground in styles:
            if not re.fullmatch(r"#[0-9a-fA-F]{6}", background):
                background = "#e8ecf2"
            if not re.fullmatch(r"#[0-9a-fA-F]{6}", foreground):
                foreground = "#1F1E24"
            tk.Label(self.selected_labels_frame, text=name, background=background, foreground=foreground,
                     font=("Segoe UI", 9), padx=7, pady=3).pack(side="left", padx=(0, 5), pady=2)
        seen_afl_labels: set[str] = set()
        normalized_afl_styles: list[tuple[str, str, str]] = []
        for name, background, foreground in afl_styles:
            if name in seen_afl_labels:
                continue
            seen_afl_labels.add(name)
            if not re.fullmatch(r"#[0-9a-fA-F]{6}", background):
                background = "#e8ecf2"
            if not re.fullmatch(r"#[0-9a-fA-F]{6}", foreground):
                foreground = "#1F1E24"
            normalized_afl_styles.append((name, background, foreground))
        if normalized_afl_styles:
            tk.Label(self.selected_labels_frame, text="АФЛ:", background="#ffffff", foreground="#6c788b",
                     font=("Segoe UI", 9), padx=5, pady=3).pack(side="left", padx=(5, 2), pady=2)
            for name, background, foreground in normalized_afl_styles:
                tk.Label(self.selected_labels_frame, text=name, background=background, foreground=foreground,
                         font=("Segoe UI", 9), padx=7, pady=3).pack(side="left", padx=(0, 5), pady=2)
        if linked_names:
            self.relation_url = ""
            matched_by_code = not bool(self.axioma_number_links.get(row_id))
            if matched_by_code:
                match = self.code_match_info[row_id]
                prefix_label = "Сомнительная связь по коду" if match.get("match_type") == "doubtful_code" else "Предполагаемая связь по коду"
                prefix = (f"{prefix_label} · {match['common_files']} общих файлов, "
                          f"{match['exact_files']} точных · {match['score']:.0%}")
            else:
                prefix = "Связи по AFLT"
            linked_descriptions = []
            for linked_name, evaluation in zip(linked_names, evaluations):
                if evaluation is None:
                    status = "сходство проверяется"
                elif evaluation.get("passed") is None:
                    status = "оценка недоступна"
                elif evaluation.get("passed") or (
                    not self.axioma_number_links.get(row_id)
                    and self.code_match_info.get(row_id, {}).get("match_type") != "doubtful_code"
                ):
                    status = f"код {evaluation['score']:.0%}"
                else:
                    status = (
                        f"? сомнительно {evaluation['score']:.0%} "
                        f"({evaluation['common_files']} файлов, {evaluation['exact_files']} точных)"
                    )
                linked_descriptions.append(f"{linked_name} — {status}")
            doubtful = (
                not self.axioma_number_links.get(row_id)
                and any(item is not None and item.get("passed") is False for item in evaluations)
            )
            self.relation_text.configure(
                text=prefix + ": " + "; ".join(linked_descriptions),
                foreground="#8a6424" if doubtful else "#6c788b",
                font=("Segoe UI", 9, "bold") if doubtful else ("Segoe UI", 9),
            )
        elif row_id in self.code_match_info and self.code_match_info[row_id].get("completed_mr"):
            match = self.code_match_info[row_id]
            completed = match["completed_mr"]
            self.relation_url = completed["web_url"]
            if match.get("match_type") == "reference":
                text = f"Связано по AFLT  |  !{completed['iid']} · {completed['title']}"
                foreground = "#2457a7"
            elif match.get("match_type") == "doubtful_code":
                text = (f"? Сомнительная связь по коду · {match['common_files']} общих файлов, "
                        f"{match['exact_files']} точных · {match['score']:.0%}  |  "
                        f"!{completed['iid']} · {completed['title']}")
                foreground = "#8a6424"
            else:
                text = (f"Предполагаемая связь по коду · {match['common_files']} общих файлов, "
                        f"{match['exact_files']} точных · {match['score']:.0%}  |  "
                        f"!{completed['iid']} · {completed['title']}")
                foreground = "#2457a7"
            self.relation_text.configure(
                text=text,
                foreground=foreground,
                font=("Segoe UI", 9, "underline"),
            )
        elif self.afl_data:
            self.relation_url = ""
            self.relation_text.configure(text="Связанный MR в другом пространстве не найден по номеру AFLT")
        else:
            self.relation_url = ""
            self.relation_text.configure(text="MR АФЛ не загружены")

    def _open_relation_link(self, _event: tk.Event[Any]) -> None:
        if self.relation_url:
            webbrowser.open(self.relation_url)

    def _sort_results(self, column: str) -> None:
        if self.sort_column == column:
            self.sort_descending = not self.sort_descending
        else:
            self.sort_column = column
            self.sort_descending = False
        self._apply_results_sort()

    def _apply_results_sort(self) -> None:
        if self.sort_column is None:
            return
        direction = "▼" if self.sort_descending else "▲"
        headings = {
            "category": "Группа",
            "labels": "Метки",
            "gitlab_state": "Состояние",
            "status": "Результат",
            "title": "Заголовок MR Аксиомы",
            "check": "Проверка",
            "updated": "Обновлён",
        }
        for key, label in headings.items():
            self.results.heading(key, text=f"{label} {direction if key == self.sort_column else ''}".rstrip())
        rows = list(self.results.get_children(""))
        rows.sort(
            key=lambda item: str(self.results.set(item, self.sort_column)).casefold(),
            reverse=self.sort_descending,
        )
        for position, item in enumerate(rows):
            self.results.move(item, "", position)

    def _sort_afl_results(self, column: str) -> None:
        if self.afl_sort_column == column:
            self.afl_sort_descending = not self.afl_sort_descending
        else:
            self.afl_sort_column = column
            self.afl_sort_descending = False
        self._apply_afl_results_sort()

    def _apply_afl_results_sort(self) -> None:
        if self.afl_sort_column is None:
            return
        direction = "▼" if self.afl_sort_descending else "▲"
        for key, (label, _width) in self.afl_headings.items():
            self.afl_results.heading(key, text=f"{label} {direction if key == self.afl_sort_column else ''}".rstrip())
        rows = list(self.afl_results.get_children(""))
        rows.sort(key=lambda item: str(self.afl_results.set(item, self.afl_sort_column)).casefold(), reverse=self.afl_sort_descending)
        for position, item in enumerate(rows):
            self.afl_results.move(item, "", position)

    def _open_selected_mr(self, event: tk.Event[Any]) -> None:
        tree = event.widget
        self.active_results_tree = tree
        if tree.identify_region(event.x, event.y) != "cell":
            return
        clicked_row = tree.identify_row(event.y)
        if not clicked_row:
            return
        tree.selection_set(clicked_row)
        selection = tree.selection()
        if selection:
            row_id = selection[0]
            if tree is self.afl_results:
                column_number = tree.identify_column(event.x)
                column_index = int(column_number[1:]) - 1 if column_number.startswith("#") else -1
                column_names = tree["columns"]
                clicked_column = column_names[column_index] if 0 <= column_index < len(column_names) else ""
                afl_mr = self.afl_data.get(row_id, {})
                if clicked_column == "sonar" and afl_mr.get("sonar_issues_url"):
                    webbrowser.open(afl_mr["sonar_issues_url"])
                    return
                if clicked_column == "pipeline" and afl_mr.get("pipeline_url"):
                    webbrowser.open(afl_mr["pipeline_url"])
                    return
            url = self.result_urls.get(row_id) if row_id.startswith("axioma-") else self.afl_urls.get(row_id)
            if url:
                webbrowser.open(url)

    def _show_result_context_menu(self, event: tk.Event[Any]) -> str:
        tree = event.widget
        self.active_results_tree = tree
        row_id = tree.identify_row(event.y)
        if not row_id:
            return "break"
        tree.selection_set(row_id)
        tree.focus(row_id)
        menu = tk.Menu(self.root, tearoff=False)
        menu.add_command(label="Скопировать ссылку на МР", command=self._copy_selected_mr_link)
        axioma_mr = self.axioma_data.get(row_id)
        afl_mr = self.afl_data.get(row_id)
        if axioma_mr:
            menu.add_command(
                label="Открыть все задачи в Yandex Tracker",
                command=lambda selected=row_id: self._open_tracker_tasks(selected),
            )
            menu.add_command(
                label="Обновить метки MR (статус 7)",
                command=lambda selected=row_id: self._update_mr_and_tracker_metadata(selected),
            )
            menu.add_separator()
            menu.add_command(
                label="Запустить ревью",
                command=lambda selected=row_id: self._start_full_review(selected),
            )
        if afl_mr and afl_mr.get("sonar_issues_url"):
            menu.add_command(
                label="Открыть замечания SonarQube",
                command=lambda url=afl_mr["sonar_issues_url"]: webbrowser.open(url),
            )
        if afl_mr and afl_mr.get("pipeline_url"):
            menu.add_command(
                label="Открыть pipeline",
                command=lambda url=afl_mr["pipeline_url"]: webbrowser.open(url),
            )
        try:
            menu.tk_popup(event.x_root, event.y_root)
        finally:
            menu.grab_release()
        return "break"

    def _open_tracker_tasks(self, row_id: str) -> None:
        config = self.active_config
        mr = self.axioma_data.get(row_id)
        if not config or not config.tracker:
            messagebox.showwarning("Yandex Tracker", "Настройте подключение Tracker на вкладке «Настройки».", parent=self.root)
            return
        if not mr:
            return
        issue_keys = tuple(sorted(self._aflt_references(
            str(mr.get("source_branch", "")), str(mr.get("title", "")), str(mr.get("description", ""))
        )))
        if not issue_keys:
            messagebox.showinfo("Yandex Tracker", "В ветке, заголовке MR или описании не найден ключ AFLT-….", parent=self.root)
            return

        def resolve() -> None:
            try:
                keys = YandexTrackerClient(config.tracker).related_issue_keys(issue_keys)
                self.events.put(("tracker_tasks_ready", {"keys": keys}))
            except Exception as error:
                self.events.put(("tracker_tasks_error", {"error": str(error)}))

        threading.Thread(target=resolve, daemon=True, name="mr-guard-tracker-open").start()

    def _update_mr_and_tracker_metadata(self, row_id: str) -> None:
        config = self.active_config
        mr = self.axioma_data.get(row_id)
        if not config:
            return
        if not mr:
            return

        source_project = next(
            (project for project in config.projects if project.project_id == str(mr.get("project_id", ""))),
            None,
        )
        if source_project is None:
            messagebox.showerror("GitLab", "Не найдена конфигурация проекта выбранного MR.", parent=self.root)
            return

        current_labels = mr.get("labels", ())
        if isinstance(current_labels, str):
            current_labels = (current_labels,)
        is_extension = source_project.extension_label in current_labels
        if is_extension:
            def update_extension_labels() -> None:
                try:
                    axioma_client = GitLabClient(
                        source_project,
                        get_project_token(source_project),
                        timeout_seconds=8,
                        max_attempts=1,
                    )
                    transfer_label = axioma_client.find_status_label(7)
                    labels_to_apply = tuple(dict.fromkeys((transfer_label, source_project.extension_label)))
                    applied_labels = axioma_client.replace_merge_request_labels(
                        int(mr["iid"]), labels_to_apply
                    )
                    self.events.put((
                        "tracker_fields_result",
                        {"messages": (
                            f"Метки MR !{mr['iid']} обновлены: {', '.join(applied_labels)}. "
                            "Для МР с меткой расширения Yandex Tracker не изменялся.",
                        )},
                    ))
                except Exception as error:
                    self.events.put(("tracker_fields_error", {"error": str(error)}))

            threading.Thread(
                target=update_extension_labels,
                daemon=True,
                name="mr-guard-extension-label-update",
            ).start()
            return

        if not config.tracker:
            messagebox.showerror(
                "Yandex Tracker", "Для обычного MR сначала настройте подключение Tracker.", parent=self.root
            )
            return
        if not config.linked_gitlab:
            messagebox.showerror(
                "Связь с АФЛ", "Не настроено подключение к GitLab АФЛ.", parent=self.root
            )
            return

        # YT tasks must come exclusively from the Axioma MR source branch.
        task_keys = tuple(sorted(self._aflt_references(str(mr.get("source_branch", "")))))
        if not task_keys:
            messagebox.showerror(
                "Yandex Tracker", "В имени ветки МР Аксиомы нет ключа задачи AFLT-… .", parent=self.root
            )
            return

        linked_mrs: dict[int, dict[str, Any]] = {}
        for afl_id in self.axioma_links.get(row_id, ()):
            afl = self.afl_data.get(afl_id)
            if afl and afl.get("source_branch"):
                linked_mrs[int(afl["iid"])] = {**afl, "state": afl.get("state", "opened")}
        completed = self.code_match_info.get(row_id, {}).get("completed_mr")
        if completed and completed.get("source_branch"):
            linked_mrs[int(completed["iid"])] = {**completed, "state": "merged"}
        if not linked_mrs:
            messagebox.showerror("Связь с АФЛ", "Нет связанной ветки в АФЛ", parent=self.root)
            return

        branches = {str(afl.get("source_branch", "")) for afl in linked_mrs.values()}
        atp_values = {
            match.group(1).lower()
            for branch in branches
            if (match := re.search(r"(?:^|/)feature/(kaz-\d+)(?:[_-]|$)", branch, re.IGNORECASE))
        }
        if not atp_values:
            messagebox.showerror(
                "Связь с АФЛ", "В связанной ветке АФЛ не найден код АТП формата kaz-<номер>.", parent=self.root
            )
            return
        if len(atp_values) > 1:
            messagebox.showerror(
                "Связь с АФЛ", "Найдены разные АТП в связанных AFL-ветках; задачи не изменены.", parent=self.root
            )
            return

        atp = next(iter(atp_values))
        linked_states = {str(afl.get("state", "")).lower() for afl in linked_mrs.values()}
        if "merged" in linked_states and any(state != "merged" for state in linked_states):
            messagebox.showerror(
                "Связь с АФЛ",
                "Состояния связанных МР АФЛ различаются; задачи ЯТ не изменены.",
                parent=self.root,
            )
            return
        afl_is_merged = linked_states == {"merged"}
        target_status = "Готово к релизу" if afl_is_merged else "Открыт MR"
        if afl_is_merged and len(linked_mrs) != 1:
            messagebox.showerror(
                "Связь с АФЛ",
                "Для смерженного МР найдено несколько связанных МР АФЛ; целевой релиз неоднозначен.",
                parent=self.root,
            )
            return
        linked_branch_names = ", ".join(sorted(branches))
        linked_afl_iid = next(iter(linked_mrs)) if afl_is_merged else None

        def update() -> None:
            try:
                axioma_client = GitLabClient(
                    source_project,
                    get_project_token(source_project),
                    timeout_seconds=8,
                    max_attempts=1,
                )
                transfer_label = axioma_client.find_status_label(7)
                release_number: int | None = None
                if afl_is_merged:
                    afl_client = GitLabClient(
                        config.linked_gitlab, get_project_token(config.linked_gitlab)
                    )
                    assert linked_afl_iid is not None
                    release_number = afl_client.target_release_for_merged_mr(
                        linked_afl_iid, config.tracker.release_label_pattern
                    )
                messages, status_failures = apply_manual_tracker_fields(
                    config.tracker, task_keys, atp, afl_is_merged, target_status, release_number
                )
                if status_failures:
                    self.events.put((
                        "tracker_status_manual",
                        {"keys": status_failures, "target_status": target_status},
                    ))
                try:
                    current_labels = mr.get("labels", ())
                    if isinstance(current_labels, str):
                        current_labels = (current_labels,)
                    labels_to_apply = [transfer_label]
                    extension_label = source_project.extension_label
                    if extension_label in current_labels and extension_label != transfer_label:
                        labels_to_apply.append(extension_label)
                    applied_labels = axioma_client.replace_merge_request_labels(
                        int(mr["iid"]), tuple(labels_to_apply)
                    )
                except Exception as error:
                    self.events.put((
                        "tracker_fields_error",
                        {"error": (
                            "Задачи ЯТ уже обновлены, но не удалось заменить метки выбранного MR "
                            f"Аксиомы на статус 7: {error}"
                        )},
                    ))
                    return
                note = (
                    f"Ветка АФЛ: {linked_branch_names}\nАТП: {atp}\n"
                    f"Статус ЯТ: {target_status}.\n"
                    f"Метки MR Аксиомы заменены: {', '.join(applied_labels)}.\n"
                    + (f"Целевой релиз по Git-тегам dev: {release_number}.\n" if afl_is_merged
                       else "Релиз не менялся: связанный МР АФЛ ещё не смержен.\n")
                    + "\n".join(messages)
                )
                self.events.put(("tracker_fields_result", {"messages": (note,)}))
            except Exception as error:
                self.events.put(("tracker_fields_error", {"error": str(error)}))

        threading.Thread(target=update, daemon=True, name="mr-guard-tracker-fields").start()

    def _copy_selected_mr_link(self) -> None:
        selection = self.active_results_tree.selection()
        if not selection:
            return
        url = self.result_urls.get(selection[0]) if self.active_results_tree is self.results else self.afl_urls.get(selection[0])
        if not url:
            return
        self._copy_link(url)

    def _copy_link(self, url: str) -> None:
        self.root.clipboard_clear()
        self.root.clipboard_append(url)
        self.root.update_idletasks()
    def _update_metrics(self) -> None:
        self.metric_total.configure(text=str(self.total_items))
        self.metric_pass.configure(text=str(self.pass_count))
        self.metric_fail.configure(text=str(self.fail_count))
        self.metric_skip.configure(text=str(self.skip_count))
        self.metric_extension.configure(text=str(self.extension_count))
        self.metric_transfer.configure(text=str(self.transfer_count))

    def _update_countdown_display(self) -> None:
        if self.next_poll_deadline is None:
            return
        remaining = max(0, int(self.next_poll_deadline - time.monotonic() + 0.999))
        if remaining == self.last_countdown_display:
            return
        self.last_countdown_display = remaining
        has_errors = bool(self.last_cycle_errors)
        self.progress_title.configure(
            text="Ожидание следующего опроса · есть ошибка" if has_errors else "Ожидание следующего опроса"
        )
        self.progress_detail.configure(text=f"через {remaining} сек.")
        if has_errors:
            self._set_status("ОШИБКА ОПРОСА", "#ba3943")
        else:
            self._set_status("РАБОТАЕТ", "#167148")

    def _request_close(self) -> None:
        review_running = bool(self.review_thread and self.review_thread.is_alive())
        service_running = bool(self.worker and self.worker.is_alive())
        if review_running or service_running:
            activities = []
            if service_running:
                activities.append("сервис опроса MR")
            if review_running:
                activities.append("локальное ревью MR")
            prompt = f"Выполняется: {', '.join(activities)}. Остановить и закрыть окно?"
            if not messagebox.askyesno("Остановить работу?", prompt, parent=self.root):
                return
        if review_running:
            self.review_cancel.set()
        if service_running:
            self.close_requested = True
            # urllib may stay in an in-flight socket read until its timeout.
            # Allow cooperative cancellation briefly, then let the daemon worker
            # finish without keeping the window open.
            self.close_deadline = time.monotonic() + 2.0
            LOGGER.info("Window close requested; asking polling worker to stop")
            self.root.after(2100, self._close_failsafe)
            self.stop_service()
            return
        LOGGER.info("Window close requested while polling worker is idle")
        self.root.destroy()


def main() -> None:
    parser = argparse.ArgumentParser(description="Axioma MR Guard desktop interface")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    args = parser.parse_args()
    log_path = APP_DIR / "data" / "mr_guard.log"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s [%(threadName)s] %(name)s: %(message)s",
        handlers=[RotatingFileHandler(log_path, maxBytes=2_000_000, backupCount=4, encoding="utf-8")],
        force=True,
    )
    LOGGER.info("GUI started; config=%s", args.config)
    root = tk.Tk()
    MrGuardWindow(root, args.config)
    root.mainloop()


if __name__ == "__main__":
    main()
