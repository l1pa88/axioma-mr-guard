from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class MergeRequest:
    project_id: str
    state_key: str
    iid: int
    author_id: int | None
    author_username: str
    state: str
    title: str
    labels: tuple[str, ...]
    label_styles: tuple[tuple[str, str, str], ...]
    highlight_color: str
    highlight_text_color: str
    updated_at: str
    web_url: str
    source_branch: str
    sha: str
    detailed_merge_status: str
    requires_manual_rebase: bool
    description: str = ""
    milestone: str = ""
    author_name: str = ""


@dataclass(frozen=True)
class LinkedMergeRequest:
    iid: int
    sha: str
    title: str
    state: str
    updated_at: str
    labels: tuple[str, ...]
    label_styles: tuple[tuple[str, str, str], ...]
    source_branch: str
    web_url: str
    references: tuple[str, ...]
    sonar_url: str
    sonar_project_key: str
    sonar_pull_request: str
    sonar_issue_count: int | None = None
    sonar_severity_counts: tuple[tuple[str, int], ...] = ()
    sonar_issues_url: str = ""
    sonar_error: str = ""
    pipeline_status: str = ""
    pipeline_sha: str = ""
    pipeline_current: bool | None = None
    pipeline_url: str = ""
    pipeline_error: str = ""
    milestone: str = ""
    detailed_merge_status: str = ""
    requires_manual_rebase: bool = False
    author_name: str = ""


@dataclass(frozen=True)
class CheckResult:
    rule: str
    passed: bool
    message: str


@dataclass(frozen=True)
class Evaluation:
    merge_request: MergeRequest
    checks: tuple[CheckResult, ...]

    @property
    def passed(self) -> bool:
        return all(check.passed for check in self.checks)

    @property
    def summary(self) -> str:
        return "; ".join(check.message for check in self.checks if not check.passed)
