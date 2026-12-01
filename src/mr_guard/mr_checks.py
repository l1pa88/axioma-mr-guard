from __future__ import annotations

import re
import urllib.parse
from typing import Any

from .config import ProjectConfig, TrackerConfig
from .gitlab import GitLabClient
from .sonarqube import SonarQubeClient
from .yandex_tracker import YandexTrackerClient


def _result(name: str, passed: bool | None, message: str) -> dict[str, Any]:
    return {"name": name, "passed": passed, "message": message}


def run_mr_checks(
    client: GitLabClient,
    mr: dict[str, Any],
    enabled: dict[str, bool],
    sonar_client: SonarQubeClient | None,
    project_config: ProjectConfig,
    tracker_config: TrackerConfig | None = None,
) -> tuple[dict[str, Any], ...]:
    results: list[dict[str, Any]] = []
    branch = str(mr.get("source_branch", ""))
    if enabled.get("mr_title"):
        title = str(mr.get("title", ""))
        matched = re.fullmatch(r"feature/\[[A-Z][A-Z0-9]*-\d+\] .+", title)
        results.append(_result("mr_title", bool(matched), "Формат заголовка корректен" if matched else f"Неожиданный формат заголовка: {title}"))
    if enabled.get("branch_name"):
        matched = re.fullmatch(r"feature/(?:AFLT-\d+|[A-Za-z]+-\d+)(?:[_-].+)?", branch, re.IGNORECASE)
        results.append(_result("branch_name", bool(matched), "Формат ветки корректен" if matched else f"Неожиданный формат ветки: {branch}"))
    if enabled.get("milestone"):
        milestone = str(mr.get("milestone", "")).strip()
        results.append(_result("milestone", bool(milestone), f"Milestone: {milestone}" if milestone else "Не указан milestone релиза"))
    if enabled.get("audit_label"):
        labels = {label.strip() for label in str(mr.get("labels", "")).split(",")}
        found = labels.intersection(project_config.audit_labels)
        results.append(_result("audit_label", bool(found), f"Метка: {', '.join(sorted(found))}" if found else f"Нет целевой метки ({'; '.join(project_config.audit_labels)})"))
    pipeline = {}
    if enabled.get("pipeline") or enabled.get("tested_after_change"):
        pipeline = client._latest_mr_pipeline(int(mr["iid"]), str(mr.get("sha", "")))
    if enabled.get("pipeline"):
        status = str(pipeline.get("pipeline_status", "")).lower()
        passed = status == "success"
        results.append(_result("pipeline", passed, f"Pipeline: {status or 'нет данных'}"))
    if enabled.get("tested_after_change"):
        current = pipeline.get("pipeline_current") is True and str(pipeline.get("pipeline_status", "")).lower() == "success"
        results.append(_result("tested_after_change", current, "Успешный pipeline проверяет текущий коммит" if current else "Нет успешного pipeline для текущего коммита"))
    if enabled.get("sonar_gate"):
        sonar = _sonar_ref(str(mr.get("description", "")))
        if not sonar_client or not sonar:
            results.append(_result("sonar_gate", None, "Нет данных SonarQube для этого MR"))
        else:
            try:
                status = sonar_client.get_quality_gate_status(*sonar)
                results.append(_result("sonar_gate", status == "OK", f"Quality Gate: {status}"))
            except Exception as error:
                results.append(_result("sonar_gate", None, f"Quality Gate недоступен: {error}"))
    if enabled.get("sonar_issues"):
        sonar = _sonar_ref(str(mr.get("description", "")))
        if not sonar_client or not sonar:
            results.append(_result("sonar_issues", None, "Нет данных SonarQube для этого MR"))
        else:
            try:
                count, _severities = sonar_client.get_open_issue_summary(*sonar)
                results.append(_result("sonar_issues", count == 0, f"Открытых замечаний SonarQube: {count}"))
            except Exception as error:
                results.append(_result("sonar_issues", None, f"SonarQube недоступен: {error}"))
    if enabled.get("discussions"):
        try:
            project = urllib.parse.quote(client.config.project_id, safe="")
            path = f"/projects/{project}/merge_requests/{int(mr['iid'])}/discussions"
            url = f"{client.api_root}{path}?per_page=100"
            unresolved = 0
            while url:
                response = client._request("GET", url)
                if not isinstance(response.data, list):
                    raise RuntimeError("Неожиданный ответ GitLab discussions")
                for discussion in response.data:
                    for note in discussion.get("notes", []):
                        if note.get("resolvable") and not note.get("resolved"):
                            unresolved += 1
                next_page = response.headers.get("X-Next-Page", "").strip()
                url = f"{client.api_root}{path}?per_page=100&page={urllib.parse.quote(next_page)}" if next_page else ""
            results.append(_result("discussions", unresolved == 0, f"Не разрешено обсуждений: {unresolved}"))
        except Exception as error:
            results.append(_result("discussions", None, f"Не удалось проверить обсуждения: {error}"))
    if enabled.get("rebase"):
        conflict = bool(mr.get("requires_manual_rebase")) or str(mr.get("detailed_merge_status", "")).lower() == "conflict"
        results.append(_result("rebase", not conflict, "Требуется ручной rebase" if conflict else "Конфликт rebase не обнаружен"))
    if enabled.get("squash"):
        try:
            project = urllib.parse.quote(client.config.project_id, safe="")
            path = f"/projects/{project}/merge_requests/{int(mr['iid'])}/commits?per_page=100"
            response = client._request("GET", f"{client.api_root}{path}")
            if not isinstance(response.data, list):
                raise RuntimeError("Неожиданный ответ GitLab commits")
            count = len(response.data)
            results.append(_result("squash", count <= 1, f"Коммитов: {count}" + (" · рекомендуется squash" if count > 1 else "")))
        except Exception as error:
            results.append(_result("squash", None, f"Не удалось получить список коммитов: {error}"))
    if enabled.get("tracker"):
        issue_key = re.search(r"(?:^|/)feature/([A-Z][A-Z0-9]*-\d+)(?:[_-]|$)", branch, re.IGNORECASE)
        if not tracker_config:
            results.append(_result("tracker", None, "Не настроены параметры Yandex Tracker"))
        elif not issue_key:
            results.append(_result("tracker", None, f"Ветка не содержит ключ задачи Tracker: {branch or 'пусто'}"))
        else:
            try:
                passed, message = YandexTrackerClient(tracker_config).check_branch_issue(issue_key.group(1))
                results.append(_result("tracker", passed, message))
            except Exception as error:
                results.append(_result("tracker", None, f"Yandex Tracker недоступен: {error}"))
    return tuple(results)


def _sonar_ref(description: str) -> tuple[str, str, str] | None:
    for candidate in re.findall(r"https?://[^\s<>]+", description):
        candidate = candidate.rstrip(".,);]")
        parsed = urllib.parse.urlsplit(candidate)
        query = urllib.parse.parse_qs(parsed.query)
        project_key = (query.get("id") or query.get("projectKey") or [""])[0]
        pull_request = (query.get("pullRequest") or [""])[0]
        if parsed.netloc and project_key and pull_request:
            return urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, "/", "", "")), project_key, pull_request
    return None
