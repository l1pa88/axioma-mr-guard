from __future__ import annotations

import os
import re
import tomllib
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class ProjectConfig:
    name: str
    base_url: str
    project_id: str
    token_env: str
    verify_tls: bool
    ca_bundle: str | None
    audit_labels: tuple[str, ...]
    extension_label: str
    failure_label: str
    display_status_limit: float
    title_pattern: re.Pattern[str]
    title_error_message: str
    project_path: str = ""


@dataclass(frozen=True)
class LinkedGitLabConfig:
    name: str
    source_project_id: str
    base_url: str
    project_id: str
    token_env: str
    verify_tls: bool
    ca_bundle: str | None
    label: str


@dataclass(frozen=True)
class TrackerConfig:
    token_env: str
    organization_id: str
    organization_header: str
    branch_task_field: str
    expected_status: str
    atp_field_id: str
    release_field_id: str
    auto_set_atp: bool
    auto_set_release: bool
    release_label_pattern: str


@dataclass(frozen=True)
class ServiceConfig:
    poll_interval_seconds: int
    database_path: Path
    log_level: str
    projects: tuple[ProjectConfig, ...]
    linked_gitlab: LinkedGitLabConfig | None = None
    checks_enabled: dict[str, bool] | None = None
    tracker: TrackerConfig | None = None
    notify_afl_stage3: bool = True
    notify_afl_needs_attention: bool = True


def load_config(path: Path) -> ServiceConfig:
    with path.open("rb") as stream:
        raw = tomllib.load(stream)

    service = raw.get("service", {})
    interval = int(service.get("poll_interval_seconds", 120))
    if interval < 10:
        raise ValueError("poll_interval_seconds must be at least 10")

    projects: list[ProjectConfig] = []
    for item in raw.get("gitlab_projects", []):
        base_url = str(item["base_url"]).rstrip("/")
        if not base_url or not str(item.get("project_id", "")).strip():
            raise ValueError("Set the Axioma GitLab URL and project ID in config.toml")
        pattern_text = str(item["title_pattern"])
        configured_audit_labels = item["audit_labels"]
        if not isinstance(configured_audit_labels, list):
            raise ValueError("audit_labels must be a TOML array of label names")
        audit_labels = tuple(dict.fromkeys(str(label).strip() for label in configured_audit_labels if str(label).strip()))
        if not audit_labels:
            raise ValueError("Configure at least one audit label")
        projects.append(
            ProjectConfig(
                name=str(item["name"]),
                base_url=base_url,
                project_id=str(item["project_id"]),
                project_path=str(item.get("project_path", "")).strip("/"),
                token_env=str(item["token_env"]),
                verify_tls=bool(item.get("verify_tls", True)),
                ca_bundle=(str(item["ca_bundle"]) if item.get("ca_bundle") else None),
                audit_labels=audit_labels,
                extension_label=str(item.get("extension_label", "!Расширение")),
                failure_label=str(item.get("failure_label", "3- Аудит не пройден")),
                display_status_limit=float(item.get("display_status_limit", 6.5)),
                title_pattern=re.compile(pattern_text),
                title_error_message=str(
                    item.get(
                        "title_error_message",
                        "Заголовок MR не соответствует настроенному шаблону.",
                    )
                ),
            )
        )

    if not projects:
        raise ValueError("Configure at least one [[gitlab_projects]] entry")
    linked_item = raw.get("linked_gitlab")
    linked_gitlab = None
    if linked_item and (linked_item.get("base_url") or linked_item.get("project_id")):
        if not linked_item.get("base_url") or not linked_item.get("project_id"):
            raise ValueError("Configure both AFL GitLab URL and project ID, or leave both empty")
        linked_gitlab = LinkedGitLabConfig(
            name=str(linked_item.get("name", "customer-gitlab")),
            source_project_id=str(linked_item.get("source_project_id", "")),
            base_url=str(linked_item["base_url"]).rstrip("/"),
            project_id=str(linked_item["project_id"]),
            token_env=str(linked_item["token_env"]),
            verify_tls=bool(linked_item.get("verify_tls", True)),
            ca_bundle=(str(linked_item["ca_bundle"]) if linked_item.get("ca_bundle") else None),
            label=str(linked_item.get("label", "ФН КАЗ")),
        )
    tracker_item = raw.get("tracker")
    tracker = None
    if tracker_item:
        header = str(tracker_item.get("organization_header", "X-Org-ID"))
        if header not in {"X-Org-ID", "X-Cloud-Org-ID"}:
            raise ValueError("tracker.organization_header must be X-Org-ID or X-Cloud-Org-ID")
        release_pattern = str(tracker_item.get("release_label_pattern", r"(?:^|\D)(\d{3})$"))
        if re.compile(release_pattern).groups < 1:
            raise ValueError("tracker.release_label_pattern must include a capture group with the release number")
        tracker = TrackerConfig(
            token_env=str(tracker_item.get("token_env", "YANDEX_TRACKER_TOKEN")),
            organization_id=str(tracker_item.get("organization_id", "")),
            organization_header=header,
            branch_task_field=str(tracker_item.get("branch_task_field", "")),
            expected_status=str(tracker_item.get("expected_status", "Код-ревью")),
            atp_field_id=str(tracker_item.get("atp_field_id", "")),
            release_field_id=str(tracker_item.get("release_field_id", "releaseVersion")),
            auto_set_atp=bool(tracker_item.get("auto_set_atp", False)),
            auto_set_release=bool(tracker_item.get("auto_set_release", False)),
            release_label_pattern=release_pattern,
        )
    return ServiceConfig(
        poll_interval_seconds=interval,
        database_path=Path(service.get("database_path", "./data/mr_guard.sqlite3")),
        log_level=str(service.get("log_level", "INFO")).upper(),
        projects=tuple(projects),
        linked_gitlab=linked_gitlab,
        checks_enabled={str(key): bool(value) for key, value in raw.get("checks", {}).items()},
        tracker=tracker,
        notify_afl_stage3=bool(raw.get("notifications", {}).get("afl_stage3", True)),
        notify_afl_needs_attention=bool(raw.get("notifications", {}).get("afl_needs_attention", True)),
    )


def get_project_token(project: ProjectConfig | LinkedGitLabConfig) -> str:
    token = os.environ.get(project.token_env, "").strip()
    if token:
        return token

    # Windows environment variables may be set in HKCU after the parent
    # process started, so fall back to the user environment registry.
    if os.name == "nt":
        try:
            import winreg

            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                token, _ = winreg.QueryValueEx(key, project.token_env)
            if isinstance(token, str) and token.strip():
                return token.strip()
        except (OSError, ImportError):
            pass

    raise RuntimeError(f"Missing GitLab token in {project.token_env}")
