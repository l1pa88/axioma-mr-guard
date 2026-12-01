from __future__ import annotations

from typing import Protocol

from .config import ProjectConfig
from .models import CheckResult, MergeRequest


class MergeRequestRule(Protocol):
    name: str

    def evaluate(self, merge_request: MergeRequest) -> CheckResult: ...


class TitlePatternRule:
    name = "title-pattern"

    def __init__(self, project: ProjectConfig) -> None:
        self.pattern = project.title_pattern
        self.error_message = project.title_error_message

    def evaluate(self, merge_request: MergeRequest) -> CheckResult:
        passed = self.pattern.fullmatch(merge_request.title) is not None
        if passed:
            return CheckResult(self.name, True, "Заголовок соответствует шаблону")
        return CheckResult(self.name, False, self.error_message)


def build_rules(project: ProjectConfig) -> tuple[MergeRequestRule, ...]:
    """Add checks here as independent rules, without changing polling."""
    return (TitlePatternRule(project),)
