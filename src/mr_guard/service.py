from __future__ import annotations

import logging
import re
import threading
import time
from dataclasses import dataclass, replace
from typing import Any, Callable

from .config import ProjectConfig, ServiceConfig, get_project_token
from .gitlab import GitLabClient, GitLabRequestCancelled
from .models import Evaluation, LinkedMergeRequest, MergeRequest
from .rules import build_rules
from .state import StateStore, evaluation_signature
from .sonarqube import SonarQubeClient, get_sonarqube_token

LOGGER = logging.getLogger(__name__)


@dataclass
class ProjectRuntime:
    config: ProjectConfig
    client: GitLabClient


class PollingService:
    def __init__(
        self,
        config: ServiceConfig,
        apply_changes: bool = False,
        event_callback: Callable[[str, dict[str, Any]], None] | None = None,
        cancel_event: threading.Event | None = None,
    ) -> None:
        self.config = config
        self.apply_changes = apply_changes
        self.event_callback = event_callback
        self.cancel_event = cancel_event
        self.state = StateStore(config.database_path)
        self.projects = tuple(
            ProjectRuntime(
                project,
                GitLabClient(
                    project,
                    get_project_token(project),
                    timeout_seconds=8,
                    max_attempts=4,
                    cancel_event=cancel_event,
                ),
            )
            for project in config.projects
        )
        self.linked_client = (
            # The linked AFL GitLab is an optional source for the right-hand
            # table. Fail fast here so a temporary outage cannot hold up the
            # primary Axioma MR poll for the normal multi-retry timeout.
            GitLabClient(
                config.linked_gitlab,
                get_project_token(config.linked_gitlab),
                timeout_seconds=8,
                max_attempts=1,
                cancel_event=cancel_event,
            )
            if config.linked_gitlab
            else None
        )
        self._linked_thread: threading.Thread | None = None
        self._linked_lock = threading.Lock()
        self._linked_cache: tuple[LinkedMergeRequest, ...] = ()
        try:
            self.sonar_client = SonarQubeClient(get_sonarqube_token())
        except RuntimeError:
            self.sonar_client = None

    def run(self, once: bool = False) -> None:
        try:
            while True:
                started = time.monotonic()
                self.poll_once(raise_errors=once)
                if once:
                    return
                elapsed = time.monotonic() - started
                time.sleep(max(1, self.config.poll_interval_seconds - elapsed))
        finally:
            self.close()

    def close(self) -> None:
        self.state.close()

    def poll_once(self, raise_errors: bool = False) -> None:
        self._emit("cycle_started")
        self._start_linked_refresh()
        with self._linked_lock:
            linked_merge_requests = self._linked_cache
        linked_error = "Обновление списка AFL выполняется в фоне" if self.linked_client else ""
        for project in self.projects:
            if self.cancel_event and self.cancel_event.is_set():
                break
            self._emit("project_started", project=project.config.name)
            try:
                project_links = (
                    linked_merge_requests
                    if self.config.linked_gitlab
                    and project.config.project_id == self.config.linked_gitlab.source_project_id
                    else ()
                )
                self.poll_project(project, project_links, linked_error)
            except GitLabRequestCancelled:
                if not (self.cancel_event and self.cancel_event.is_set()):
                    raise
                break
            except Exception as error:
                LOGGER.exception("Polling failed for project %s", project.config.name)
                self._emit("project_error", project=project.config.name, error=str(error))
                if raise_errors:
                    self._emit("cycle_finished")
                    raise
            else:
                self._emit("project_finished", project=project.config.name)
        self._emit("primary_ready")
        self._emit("cycle_finished")

    def _start_linked_refresh(self) -> None:
        if not self.linked_client or not self.config.linked_gitlab:
            return
        with self._linked_lock:
            if self._linked_thread and self._linked_thread.is_alive():
                return
            self._linked_thread = threading.Thread(
                target=self._load_linked_in_background,
                name="mr-guard-linked-gitlab",
                daemon=True,
            )
            self._linked_thread.start()

    def _load_linked_in_background(self) -> None:
        assert self.linked_client is not None and self.config.linked_gitlab is not None
        try:
            linked = tuple(self.linked_client.list_linked_merge_requests(self.config.linked_gitlab.label))
            linked = self._load_sonar_summaries(linked)
            with self._linked_lock:
                self._linked_cache = linked
            LOGGER.info("Loaded %s linked AFL MR(s)", len(linked))
            self._emit(
                "linked_mrs",
                project=self.config.linked_gitlab.name,
                merge_requests=tuple({
                    "iid": item.iid, "sha": item.sha, "title": item.title,
                    "author_name": item.author_name,
                    "state": item.state, "updated_at": item.updated_at,
                    "labels": item.labels, "label_styles": item.label_styles,
                    "source_branch": item.source_branch, "web_url": item.web_url,
                    "references": item.references, "sonar_url": item.sonar_url,
                    "sonar_issues_url": item.sonar_issues_url,
                    "sonar_issue_count": item.sonar_issue_count,
                    "sonar_severity_counts": item.sonar_severity_counts,
                    "sonar_error": item.sonar_error,
                    "pipeline_status": item.pipeline_status,
                    "pipeline_sha": item.pipeline_sha,
                    "pipeline_current": item.pipeline_current,
                    "pipeline_url": item.pipeline_url,
                    "pipeline_error": item.pipeline_error,
                    "milestone": item.milestone,
                    "detailed_merge_status": item.detailed_merge_status,
                    "requires_manual_rebase": item.requires_manual_rebase,
                } for item in linked),
            )
        except GitLabRequestCancelled:
            return
        except Exception as error:
            LOGGER.exception("Could not load linked GitLab merge requests")
            self._emit("link_error", error=str(error))

    def _load_sonar_summaries(
        self,
        merge_requests: tuple[LinkedMergeRequest, ...],
    ) -> tuple[LinkedMergeRequest, ...]:
        results: list[LinkedMergeRequest] = []
        for mr in merge_requests:
            if mr.state != "opened":
                results.append(mr)
                continue
            if not mr.sonar_project_key or not mr.sonar_pull_request:
                results.append(mr)
                continue
            if self.sonar_client is None:
                results.append(replace(mr, sonar_error="Не задан токен SONARQUBE_API_TOKEN"))
                continue
            try:
                count, severities = self.sonar_client.get_open_issue_summary(
                    mr.sonar_url, mr.sonar_project_key, mr.sonar_pull_request
                )
                results.append(replace(mr, sonar_issue_count=count, sonar_severity_counts=severities))
            except Exception as error:
                LOGGER.warning("Could not load SonarQube issues for linked MR !%s: %s", mr.iid, error)
                results.append(replace(mr, sonar_error=str(error)))
        return tuple(results)

    def poll_project(
        self,
        runtime: ProjectRuntime,
        linked_merge_requests: tuple[LinkedMergeRequest, ...] = (),
        linked_error: str = "",
    ) -> None:
        project = runtime.config
        LOGGER.info("Fetching merge requests for project %s", project.name)
        fetched_merge_requests = runtime.client.list_merge_requests()
        LOGGER.info("Fetched %s merge request(s) for project %s", len(fetched_merge_requests), project.name)
        merge_requests: list[MergeRequest] = []
        for mr in fetched_merge_requests:
            if mr.state == "closed":
                continue
            workflow_status = self._display_status(mr.labels)
            if project.extension_label in mr.labels and (workflow_status is None or workflow_status <= project.display_status_limit):
                merge_requests.append(mr)
            elif workflow_status is not None and workflow_status <= project.display_status_limit:
                merge_requests.append(mr)
            elif mr.state == "opened" and workflow_status is None:
                merge_requests.append(mr)
        category_order = {
            "Аудит · открыт": 0,
            "Открыт · без аудита": 1,
            "К переносу · 6": 2,
            "Контроль АФЛ · 6.5": 3,
            "Расширение": 4,
            "Завершённые этапы": 5,
        }
        merge_requests.sort(key=lambda mr: category_order[self._category(project, mr)])
        LOGGER.info(
            "Project %s: displaying %s non-closed MR(s), workflow status limit %s",
            project.name,
            len(merge_requests),
            project.display_status_limit,
        )
        self._emit(
            "scan_total",
            project=project.name,
            total=len(merge_requests),
        )
        rules = build_rules(project)

        for merge_request in merge_requests:
            if self.cancel_event and self.cancel_event.is_set():
                break
            if project.extension_label in merge_request.labels:
                self._emit_mr_result(
                    project,
                    project.name,
                    merge_request,
                    "EXTENSION",
                    "MR расширения: правило аудита не запускается",
                )
                continue
            workflow_statuses = self._display_statuses(merge_request.labels)
            if workflow_statuses == (6.0,):
                self._emit_mr_result(
                    project,
                    project.name,
                    merge_request,
                    "SKIP",
                    "Ожидает передачи в АФЛ (единственная метка этапа — статус 6)",
                )
                continue
            if 6.5 in workflow_statuses:
                source_references = {
                    f"AFLT-{value.upper()}"
                    for value in re.findall(r"AFLT-(\d+)", merge_request.source_branch + " " + merge_request.title, re.IGNORECASE)
                }
                linked_matches = tuple(
                    linked_mr
                    for linked_mr in linked_merge_requests
                    if source_references.intersection(linked_mr.references)
                )
                if linked_matches:
                    linked_message = "Найдено открытое МР АФЛ: " + ", ".join(f"!{item.iid}" for item in linked_matches)
                elif linked_error:
                    linked_message = "МР АФЛ не проверен: " + linked_error
                elif self.config.linked_gitlab:
                    reference_text = ", ".join(sorted(source_references)) or "нет номера AFLT в ветке/заголовке"
                    linked_message = f"Не найден открытый МР АФЛ с меткой {self.config.linked_gitlab.label} ({reference_text})"
                else:
                    linked_message = "Для поиска парного МР АФЛ не настроено подключение GitLab"
                self._emit_mr_result(
                    project,
                    project.name,
                    merge_request,
                    "SKIP",
                    "Уже в контуре АФЛ (6.5). " + linked_message,
                    linked_merge_requests=linked_matches,
                )
                continue
            if merge_request.state != "opened":
                self._emit_mr_result(
                    project,
                    project.name,
                    merge_request,
                    "SKIP",
                    f"Проверки пропущены: состояние GitLab — {merge_request.state}",
                )
                continue
            matched_audit_labels = tuple(
                label for label in project.audit_labels if label in merge_request.labels
            )
            if not matched_audit_labels:
                self._emit_mr_result(
                    project,
                    project.name,
                    merge_request,
                    "SKIP",
                    f"Не проверяется: нет ни одной метки аудита ({'; '.join(project.audit_labels)})",
                )
                continue
            evaluation = Evaluation(
                merge_request=merge_request,
                checks=tuple(rule.evaluate(merge_request) for rule in rules),
            )
            signature = evaluation_signature(evaluation)
            if self.state.has_seen(
                merge_request.state_key,
                merge_request.iid,
                signature,
                include_dry_run=not self.apply_changes,
            ):
                self._emit_result(
                    project,
                    evaluation,
                    "PASS" if evaluation.passed else "FAIL",
                    "Ранее обработано",
                )
                continue

            if evaluation.passed:
                LOGGER.info("PASS %s: %s", merge_request.web_url, merge_request.title)
                self.state.record(evaluation, "passed")
                self._emit_result(project, evaluation, "PASS", "Все проверки пройдены")
                continue

            LOGGER.warning(
                "FAIL %s: %s — %s",
                merge_request.web_url,
                merge_request.title,
                evaluation.summary,
            )
            if self.apply_changes:
                self._remediate(runtime, evaluation, matched_audit_labels)
                self.state.record(evaluation, "remediated")
                self._emit_result(
                    project,
                    evaluation,
                    "FAIL",
                    evaluation.summary + " · действия применены",
                )
            else:
                LOGGER.info("Dry run: no changes made to MR %s", merge_request.iid)
                self.state.record(evaluation, "dry-run-failed")
                self._emit_result(
                    project,
                    evaluation,
                    "FAIL",
                    evaluation.summary + " · режим чтения",
                )

    def _emit_result(
        self,
        project: ProjectConfig,
        evaluation: Evaluation,
        status: str,
        message: str,
    ) -> None:
        self._emit_mr_result(project, project.name, evaluation.merge_request, status, message)

    def _emit_mr_result(
        self,
        project: ProjectConfig,
        project_name: str,
        mr: MergeRequest,
        status: str,
        message: str,
        linked_merge_requests: tuple[LinkedMergeRequest, ...] = (),
    ) -> None:
        self._emit(
            "mr_result",
            project=project_name,
            category=self._category(project, mr),
            gitlab_state=mr.state,
            project_id=mr.project_id,
            configured_project_id=project.project_id,
            configured_project_url=project.base_url,
            iid=mr.iid,
            sha=mr.sha,
            source_branch=mr.source_branch,
            title=mr.title,
            author_name=mr.author_name,
            description=mr.description,
            milestone=mr.milestone,
            status=status,
            message=message,
            labels=", ".join(mr.labels),
            label_styles=mr.label_styles,
            highlight_color=mr.highlight_color,
            highlight_text_color=mr.highlight_text_color,
            detailed_merge_status=mr.detailed_merge_status,
            requires_manual_rebase=mr.requires_manual_rebase,
            linked_merge_requests=tuple(
                {
                    "iid": linked.iid,
                    "title": linked.title,
                    "web_url": linked.web_url,
                    "source_branch": linked.source_branch,
                }
                for linked in linked_merge_requests
            ),
            updated_at=mr.updated_at,
            web_url=mr.web_url,
        )

    @staticmethod
    def _display_status(labels: tuple[str, ...]) -> float | None:
        """Return the highest numbered workflow label, if present."""
        statuses = PollingService._display_statuses(labels)
        return max(statuses) if statuses else None

    @staticmethod
    def _display_statuses(labels: tuple[str, ...]) -> tuple[float, ...]:
        """Return all numbered workflow labels in ascending order."""
        return tuple(sorted({
            float(match.group(1))
            for label in labels
            if (match := re.match(r"^\s*(\d+(?:\.\d+)?)\s*[-–—]", label))
        }))

    @staticmethod
    def _category(project: ProjectConfig, mr: MergeRequest) -> str:
        status = PollingService._display_status(mr.labels)
        if project.extension_label in mr.labels:
            return "Расширение"
        if status == 6.5:
            return "Контроль АФЛ · 6.5"
        if PollingService._display_statuses(mr.labels) == (6.0,):
            return "К переносу · 6"
        if mr.state == "opened" and any(label in mr.labels for label in project.audit_labels):
            return "Аудит · открыт"
        if mr.state == "opened":
            return "Открыт · без аудита"
        return "Завершённые этапы"

    def _emit(self, event: str, **payload: Any) -> None:
        if self.event_callback:
            self.event_callback(event, payload)

    def _remediate(
        self,
        runtime: ProjectRuntime,
        evaluation: Evaluation,
        matched_audit_labels: tuple[str, ...],
    ) -> None:
        mr = evaluation.merge_request
        author_mention = f"@{mr.author_username} " if mr.author_username else ""
        message = (
            f"{author_mention}Проверка MR не пройдена: {evaluation.summary}\n\n"
            f"Текущий заголовок: `{mr.title}`\n"
            f"Ожидаемый формат: `{runtime.config.title_error_message}`\n\n"
            f"Исправьте заголовок и повторно установите одну из меток аудита: "
            f"{', '.join(f'`{label}`' for label in runtime.config.audit_labels)}."
        )
        # Remove all triggering audit labels so the MR cannot be reprocessed
        # while it is waiting for the author to make corrections.
        runtime.client.update_after_failed_audit(
            mr,
            add_label=runtime.config.failure_label,
            remove_labels=", ".join(matched_audit_labels),
        )
        runtime.client.add_note(mr, message)
        LOGGER.info(
            "Moved MR %s to failure status, assigned it to author %s, and mentioned them",
            mr.iid,
            mr.author_username or mr.author_id or "unknown",
        )
