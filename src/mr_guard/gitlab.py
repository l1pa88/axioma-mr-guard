from __future__ import annotations

import json
import html
import logging
import re
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any

from .config import ProjectConfig
from .models import LinkedMergeRequest, MergeRequest

LOGGER = logging.getLogger(__name__)


def _requires_manual_rebase(item: dict[str, Any]) -> bool:
    """Match GitLab's warning shown when an MR needs a manual rebase or has conflicts."""
    status = str(item.get("detailed_merge_status", "")).lower()
    return (
        bool(item.get("has_conflicts") or item.get("should_be_rebased"))
        or status in {"conflict", "need_rebase"}
    )


@dataclass(frozen=True)
class ApiResponse:
    data: Any
    headers: Any


class GitLabApiError(RuntimeError):
    pass


class GitLabRequestCancelled(GitLabApiError):
    """Raised when the GUI asks an in-flight polling cycle to stop."""


class GitLabClient:
    def __init__(
        self,
        config: ProjectConfig,
        token: str,
        timeout_seconds: int = 30,
        max_attempts: int = 4,
        cancel_event: threading.Event | None = None,
    ) -> None:
        self.config = config
        self.token = token
        self.timeout_seconds = timeout_seconds
        self.max_attempts = max(1, max_attempts)
        self.cancel_event = cancel_event
        self.api_root = f"{config.base_url}/api/v4"
        self.ssl_context = ssl._create_unverified_context()

    def list_merge_requests(self) -> list[MergeRequest]:
        try:
            label_colors = self._list_project_label_colors()
        except GitLabApiError as error:
            LOGGER.warning("Could not load project label colors: %s", error)
            label_colors = {}
        params = urllib.parse.urlencode(
            {
                "state": "all",
                "scope": "all",
                "per_page": "100",
            }
        )
        path = f"/projects/{urllib.parse.quote(self.config.project_id, safe='')}/merge_requests"
        url = f"{self.api_root}{path}?{params}"
        results: list[MergeRequest] = []

        while url:
            response = self._request("GET", url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing merge requests")
            results.extend(self._to_merge_request(item, label_colors) for item in response.data)
            next_page = response.headers.get("X-Next-Page", "").strip()
            if not next_page:
                break
            url = f"{self.api_root}{path}?{params}&page={urllib.parse.quote(next_page)}"
        return results

    def get_merge_request_review_state(self, iid: int) -> dict[str, str]:
        """Fetch the current diff identity used to validate a saved review report."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"{self.api_root}/projects/{project}/merge_requests/{int(iid)}"
        response = self._request("GET", path)
        item = response.data
        if not isinstance(item, dict):
            raise GitLabApiError(f"Unexpected response while reading MR !{iid}")
        diff_refs = item.get("diff_refs") or {}
        return {
            "iid": str(item.get("iid", iid)),
            "state": str(item.get("state", "")),
            "merged_at": str(item.get("merged_at") or ""),
            "source_branch": str(item.get("source_branch", "")),
            "target_branch": str(item.get("target_branch", "")),
            "sha": str(item.get("sha", "")),
            "base_sha": str(diff_refs.get("base_sha", "")),
            "start_sha": str(diff_refs.get("start_sha", "")),
            "head_sha": str(diff_refs.get("head_sha", "")),
        }

    def _afl_project_items(self, path: str, **filters: str) -> list[dict]:
        project = urllib.parse.quote(self.config.project_id, safe="")
        endpoint = f"{self.api_root}/projects/{project}/{path}"
        params = urllib.parse.urlencode({**filters, "per_page": 100})
        page = "1"
        items: list[dict] = []
        while page:
            response = self._request("GET", f"{endpoint}?{params}&page={urllib.parse.quote(page)}")
            if not isinstance(response.data, list):
                raise GitLabApiError(f"Unexpected response while reading {path}")
            items.extend(item for item in response.data if isinstance(item, dict))
            page = response.headers.get("X-Next-Page", "").strip()
        return items

    def find_afl_branches(self, task_key: str) -> set[str]:
        branches = self._afl_project_items("repository/branches", search=task_key)
        pattern = re.compile(rf"(?<![A-Z0-9]){re.escape(task_key)}(?![0-9])", re.IGNORECASE)
        return {name for item in branches if pattern.search(name := str(item.get("name", "")))}

    def get_afl_branch(self, branch: str) -> None:
        project = urllib.parse.quote(self.config.project_id, safe="")
        encoded_branch = urllib.parse.quote(branch, safe="")
        response = self._request("GET", f"{self.api_root}/projects/{project}/repository/branches/{encoded_branch}")
        if not isinstance(response.data, dict) or response.data.get("name") != branch:
            raise GitLabApiError(f"GitLab did not confirm branch {branch}")

    def list_afl_mrs_for_branch(self, branch: str) -> list[dict]:
        items = self._afl_project_items("merge_requests", source_branch=branch, scope="all", state="all")
        return [item for item in items if item.get("source_branch") == branch]

    def list_linked_merge_requests(self, label: str) -> list[LinkedMergeRequest]:
        """Load open counterpart MRs with one exact project label and their AFLT references."""
        try:
            label_colors = self._list_project_label_colors()
        except GitLabApiError as error:
            LOGGER.warning("Could not load linked project label colors: %s", error)
            label_colors = {}
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/merge_requests"
        params = urllib.parse.urlencode(
            {
                "state": "opened",
                "scope": "all",
                "labels": label,
                "per_page": "100",
            }
        )
        url = f"{self.api_root}{path}?{params}"
        results: list[LinkedMergeRequest] = []
        while url:
            response = self._request("GET", url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing linked merge requests")
            for item in response.data:
                iid = int(item["iid"])
                state = str(item.get("state", "opened"))
                labels = tuple(str(value) for value in item.get("labels", []))
                if state != "opened" or label not in labels:
                    continue
                references_text = " ".join(
                    (
                        str(item.get("source_branch", "")),
                        str(item.get("title", "")),
                        str(item.get("description", "")),
                    )
                )
                note_bodies: list[str] = []
                notes_path = f"{path}/{iid}/notes"
                notes_url = f"{self.api_root}{notes_path}?per_page=100"
                while notes_url:
                    notes_response = self._request("GET", notes_url)
                    if not isinstance(notes_response.data, list):
                        raise GitLabApiError("Unexpected response while listing linked MR notes")
                    note_bodies.extend(str(note.get("body", "")) for note in notes_response.data)
                    references_text += " " + " ".join(note_bodies)
                    next_notes_page = notes_response.headers.get("X-Next-Page", "").strip()
                    notes_url = (
                        f"{self.api_root}{notes_path}?per_page=100&page={urllib.parse.quote(next_notes_page)}"
                        if next_notes_page
                        else ""
                    )
                # A common cross-project link is recorded in the commit title even
                # when the AFL branch/title/description contain no AFLT key.
                # Fetch commits only when no textual relation has already been found.
                if not re.search(r"AFLT-(\d+)", references_text, re.IGNORECASE):
                    commits_path = f"{path}/{iid}/commits"
                    commits_url = f"{self.api_root}{commits_path}?per_page=100"
                    try:
                        while commits_url:
                            commits_response = self._request("GET", commits_url)
                            if not isinstance(commits_response.data, list):
                                raise GitLabApiError("Unexpected response while listing linked MR commits")
                            references_text += " " + " ".join(
                                str(commit.get(field, ""))
                                for commit in commits_response.data
                                for field in ("title", "message")
                            )
                            next_commits_page = commits_response.headers.get("X-Next-Page", "").strip()
                            commits_url = (
                                f"{self.api_root}{commits_path}?per_page=100&page={urllib.parse.quote(next_commits_page)}"
                                if next_commits_page
                                else ""
                            )
                    except GitLabApiError as error:
                        LOGGER.warning("Could not load commits for linked MR !%s: %s", iid, error)
                references = tuple(
                    sorted({f"AFLT-{value}" for value in re.findall(r"AFLT-(\d+)", references_text, re.IGNORECASE)})
                )
                sonar_url = ""
                sonar_project_key = ""
                sonar_pull_request = ""
                for body in (str(item.get("description", "")), *note_bodies):
                    for candidate in re.findall(r"https?://[^\s<>\"']+", html.unescape(body)):
                        candidate = candidate.rstrip(".,;)")
                        parsed = urllib.parse.urlsplit(candidate)
                        query = urllib.parse.parse_qs(parsed.query)
                        if parsed.path.rstrip("/").endswith("/dashboard") and query.get("id") and query.get("pullRequest"):
                            sonar_url = candidate
                            sonar_project_key = query["id"][0]
                            sonar_pull_request = query["pullRequest"][0]
                            break
                    if sonar_url:
                        break
                sonar_issues_url = ""
                if sonar_url:
                    parsed_sonar_url = urllib.parse.urlsplit(sonar_url)
                    sonar_context_path = parsed_sonar_url.path.removesuffix("/dashboard").rstrip("/")
                    sonar_issues_url = urllib.parse.urlunsplit((
                        parsed_sonar_url.scheme,
                        parsed_sonar_url.netloc,
                        f"{sonar_context_path}/project/issues",
                        urllib.parse.urlencode({
                            "resolved": "false",
                            "id": sonar_project_key,
                            "pullRequest": sonar_pull_request,
                        }),
                        "",
                    ))
                api_web_url = urllib.parse.urlsplit(str(item.get("web_url", "")))
                configured_base_url = urllib.parse.urlsplit(self.config.base_url)
                web_url = urllib.parse.urlunsplit(
                    (
                        configured_base_url.scheme,
                        configured_base_url.netloc,
                        api_web_url.path,
                        api_web_url.query,
                        api_web_url.fragment,
                    )
                )
                results.append(
                    LinkedMergeRequest(
                        iid=iid,
                        author_name=str((item.get("author") or {}).get("name") or (item.get("author") or {}).get("username", "")),
                        sha=str(item.get("sha", "")),
                        title=str(item.get("title", "")),
                        state=state,
                        updated_at=str(item.get("updated_at", "")),
                        labels=labels,
                        label_styles=tuple(
                            (str(value), *label_colors.get(str(value), ("#e8ecf2", "#1F1E24")))
                            for value in item.get("labels", [])
                        ),
                        source_branch=str(item.get("source_branch", "")),
                        web_url=web_url,
                        references=references,
                        sonar_url=sonar_url,
                        sonar_project_key=sonar_project_key,
                        sonar_pull_request=sonar_pull_request,
                        sonar_issues_url=sonar_issues_url,
                        milestone=str((item.get("milestone") or {}).get("title", "")),
                        detailed_merge_status=str(item.get("detailed_merge_status", "")),
                        requires_manual_rebase=_requires_manual_rebase(item),
                        **self._latest_mr_pipeline(iid, str(item.get("sha", ""))),
                    )
                )
            next_page = response.headers.get("X-Next-Page", "").strip()
            url = f"{self.api_root}{path}?{params}&page={urllib.parse.quote(next_page)}" if next_page else ""
        return results

    def _latest_mr_pipeline(self, iid: int, head_sha: str) -> dict[str, Any]:
        """Return read-only pipeline metadata for the latest MR pipeline."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/merge_requests/{iid}/pipelines"
        params = urllib.parse.urlencode({"per_page": "1"})
        try:
            response = self._request("GET", f"{self.api_root}{path}?{params}")
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing MR pipelines")
            if not response.data:
                return {"pipeline_status": "none", "pipeline_current": None}
            pipeline = response.data[0]
            pipeline_sha = str(pipeline.get("sha", ""))
            pipeline_id = pipeline.get("id")
            pipeline_url = ""
            if pipeline_id is not None:
                pipeline_url = f"{self.config.base_url}/{self.config.project_id}/-/pipelines/{pipeline_id}"
            return {
                "pipeline_status": str(pipeline.get("status", "unknown")),
                "pipeline_sha": pipeline_sha,
                "pipeline_current": bool(head_sha and pipeline_sha and head_sha == pipeline_sha),
                "pipeline_url": pipeline_url,
            }
        except Exception as error:
            LOGGER.warning("Could not load pipeline for linked MR !%s: %s", iid, error)
            return {"pipeline_error": str(error)}

    def get_merge_request_changes(self, iid: int) -> tuple[dict[str, str], ...]:
        """Fetch a compact, read-only diff representation for code-based matching."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/merge_requests/{iid}/changes"
        response = self._request("GET", f"{self.api_root}{path}")
        changes = response.data.get("changes", []) if isinstance(response.data, dict) else None
        if not isinstance(changes, list):
            raise GitLabApiError("Unexpected response while loading merge request changes")
        return tuple(
            {
                "old_path": str(change.get("old_path", "")),
                "new_path": str(change.get("new_path", "")),
                "diff": str(change.get("diff", "")),
            }
            for change in changes
            if isinstance(change, dict)
        )

    def list_recent_completed_linked_mrs(self, label: str, limit: int = 100) -> list[dict[str, Any]]:
        """Return a bounded, lightweight set of recently updated merged MRs with one exact label."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        params = urllib.parse.urlencode({
            "state": "merged", "scope": "all", "labels": label,
            "per_page": str(min(max(limit, 1), 100)), "order_by": "updated_at", "sort": "desc",
        })
        response = self._request(
            "GET", f"{self.api_root}/projects/{project}/merge_requests?{params}"
        )
        if not isinstance(response.data, list):
            raise GitLabApiError("Unexpected response while listing recent completed merge requests")
        results = []
        configured_base_url = urllib.parse.urlsplit(self.config.base_url)
        try:
            label_colors = self._list_project_label_colors()
        except GitLabApiError as error:
            LOGGER.warning("Could not load completed MR label colors: %s", error)
            label_colors = {}
        for item in response.data:
            labels = tuple(str(value) for value in item.get("labels", []))
            if label not in labels or str(item.get("state", "")) != "merged":
                continue
            api_web_url = urllib.parse.urlsplit(str(item.get("web_url", "")))
            web_url = urllib.parse.urlunsplit((
                configured_base_url.scheme, configured_base_url.netloc,
                api_web_url.path, api_web_url.query, api_web_url.fragment,
            ))
            results.append({
                "iid": int(item["iid"]),
                "title": str(item.get("title", "")),
                "source_branch": str(item.get("source_branch", "")),
                "updated_at": str(item.get("updated_at", "")),
                "merged_at": str(item.get("merged_at", "")),
                "sha": str(item.get("sha", "")),
                "web_url": web_url,
                "labels": labels,
                "label_styles": tuple(
                    (value, *label_colors.get(value, ("#e8ecf2", "#1F1E24"))) for value in labels
                ),
            })
        return results

    def enrich_completed_mr_references(self, merge_requests: list[dict[str, Any]]) -> list[dict[str, Any]]:
        """Load AFLT references from bounded merged-MR commit lists.

        GitLab retains MR metadata and commits after the source branch is deleted.
        The branch/title often only contains a KAZ key, while the originating
        AFLT task is recorded in a commit title, so inspect commits only for the
        already bounded candidates selected for background matching.
        """
        project = urllib.parse.quote(self.config.project_id, safe="")
        for mr in merge_requests:
            text = " ".join(
                str(mr.get(field, ""))
                for field in ("source_branch", "title", "description")
            )
            iid = int(mr["iid"])
            path = f"/projects/{project}/merge_requests/{iid}/commits"
            url = f"{self.api_root}{path}?per_page=100"
            try:
                while url:
                    response = self._request("GET", url)
                    if not isinstance(response.data, list):
                        raise GitLabApiError(f"Unexpected response while listing commits for merged MR !{iid}")
                    text += " " + " ".join(
                        str(commit.get(field, ""))
                        for commit in response.data
                        for field in ("title", "message")
                    )
                    next_page = response.headers.get("X-Next-Page", "").strip()
                    url = f"{self.api_root}{path}?per_page=100&page={urllib.parse.quote(next_page)}" if next_page else ""
            except GitLabApiError as error:
                LOGGER.warning("Could not load commits for merged MR !%s: %s", iid, error)
            mr["references"] = tuple(
                sorted({f"AFLT-{value}" for value in re.findall(r"AFLT-(\d+)", text, re.IGNORECASE)})
            )
        return merge_requests

    def target_release_for_merged_mr(self, iid: int, release_pattern: str) -> int:
        """Find the release tag immediately after an MR commit in the dev history.

        If no later release tag exists, return the previous tag number plus one.
        Release numbers are captured from Git tag names, never from MR labels.
        """
        project = urllib.parse.quote(self.config.project_id, safe="")
        mr_response = self._request(
            "GET", f"{self.api_root}/projects/{project}/merge_requests/{int(iid)}"
        )
        mr = mr_response.data
        if not isinstance(mr, dict) or str(mr.get("state", "")) != "merged":
            raise GitLabApiError(f"AFL MR !{iid} is not merged")
        target_sha = next((
            str(mr.get(field, "")).strip()
            for field in ("merge_commit_sha", "squash_commit_sha", "sha")
            if str(mr.get(field, "")).strip()
        ), "")
        if not target_sha:
            raise GitLabApiError(f"AFL MR !{iid} has no merge commit SHA")

        release_matcher = re.compile(release_pattern)
        tags_path = f"/projects/{project}/repository/tags"
        tags_url = f"{self.api_root}{tags_path}?{urllib.parse.urlencode({'per_page': 100})}"
        releases_by_sha: dict[str, list[int]] = {}
        while tags_url:
            response = self._request("GET", tags_url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing AFL Git tags")
            for tag in response.data:
                if not isinstance(tag, dict):
                    continue
                match = release_matcher.search(str(tag.get("name", "")))
                commit = tag.get("commit") or {}
                sha = str(commit.get("id", "")) if isinstance(commit, dict) else ""
                if not match or not sha:
                    continue
                try:
                    number = int(match.group(1))
                except (IndexError, ValueError):
                    continue
                releases_by_sha.setdefault(sha, []).append(number)
            next_page = response.headers.get("X-Next-Page", "").strip()
            tags_url = f"{self.api_root}{tags_path}?per_page=100&page={urllib.parse.quote(next_page)}" if next_page else ""

        if not releases_by_sha:
            raise GitLabApiError("No AFL release Git tags matched the configured pattern")

        # Follow the dev integration history from newest to oldest. The last
        # release tag seen before reaching the MR is the closest newer release.
        commits_path = f"/projects/{project}/repository/commits"
        params = urllib.parse.urlencode({
            "ref_name": "dev",
            "per_page": 100,
            "first_parent": "true",
        })
        url = f"{self.api_root}{commits_path}?{params}"
        upper: int | None = None
        target_seen = False
        while url:
            response = self._request("GET", url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing AFL dev commits")
            for commit in response.data:
                if not isinstance(commit, dict):
                    continue
                sha = str(commit.get("id", ""))
                tag_numbers = releases_by_sha.get(sha, ())
                if sha == target_sha:
                    target_seen = True
                    if tag_numbers:
                        return max(tag_numbers)
                    if upper is not None:
                        return upper
                elif tag_numbers:
                    if target_seen:
                        return max(tag_numbers) + 1
                    upper = max(tag_numbers)
            next_page = response.headers.get("X-Next-Page", "").strip()
            url = f"{self.api_root}{commits_path}?{params}&page={urllib.parse.quote(next_page)}" if next_page else ""

        if not target_seen:
            raise GitLabApiError(f"AFL MR !{iid} commit is not present in dev history")
        raise GitLabApiError("No release Git tag found around the AFL MR commit in dev history")

    def update_after_failed_audit(
        self,
        merge_request: MergeRequest,
        add_label: str,
        remove_labels: str,
    ) -> None:
        body: dict[str, Any] = {
            "add_labels": add_label,
            "remove_labels": remove_labels,
        }
        if merge_request.author_id is not None:
            body["assignee_id"] = merge_request.author_id
        self._request("PUT", self._mr_url(merge_request), body)

    def find_status_label(self, status: int) -> str:
        """Find the single project label for a numbered workflow status."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/labels"
        params = urllib.parse.urlencode({"per_page": "100"})
        url = f"{self.api_root}{path}?{params}"
        labels: list[str] = []
        pattern = re.compile(rf"^\s*{status}(?:\s*[-–—:]|\s*$)")
        while url:
            response = self._request("GET", url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing project labels")
            labels.extend(
                str(item.get("name", ""))
                for item in response.data
                if isinstance(item, dict) and pattern.match(str(item.get("name", "")))
            )
            next_page = response.headers.get("X-Next-Page", "").strip()
            url = f"{self.api_root}{path}?{params}&page={urllib.parse.quote(next_page)}" if next_page else ""
        if len(labels) != 1:
            raise GitLabApiError(
                f"Expected one project label for status {status}, found {len(labels)}"
            )
        return labels[0]

    def replace_merge_request_labels(self, iid: int, labels: tuple[str, ...]) -> tuple[str, ...]:
        """Replace all labels on a merge request with the supplied exact set."""
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/merge_requests/{iid}"
        response = self._request("PUT", f"{self.api_root}{path}", {"labels": ",".join(labels)})
        if isinstance(response.data, dict) and isinstance(response.data.get("labels"), list):
            applied = tuple(str(value) for value in response.data["labels"])
            if set(applied) != set(labels):
                raise GitLabApiError(
                    f"GitLab returned unexpected labels after update: {', '.join(applied)}"
                )
            return applied
        return labels

    def add_note(self, merge_request: MergeRequest, note: str) -> None:
        self._request("POST", f"{self._mr_url(merge_request)}/notes", {"body": note})

    def _mr_url(self, merge_request: MergeRequest) -> str:
        project = urllib.parse.quote(merge_request.project_id, safe="")
        return f"{self.api_root}/projects/{project}/merge_requests/{merge_request.iid}"

    def _request(self, method: str, url: str, body: dict[str, Any] | None = None) -> ApiResponse:
        payload = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
        headers = {
            "PRIVATE-TOKEN": self.token,
            "Accept": "application/json",
            "User-Agent": "axioma-mr-guard/0.1",
        }
        if payload is not None:
            headers["Content-Type"] = "application/json"

        for attempt in range(self.max_attempts):
            if self.cancel_event and self.cancel_event.is_set():
                raise GitLabRequestCancelled("GitLab request cancelled")
            request = urllib.request.Request(url, data=payload, headers=headers, method=method)
            request_started = time.monotonic()
            try:
                with urllib.request.urlopen(
                    request,
                    timeout=self.timeout_seconds,
                    context=self.ssl_context,
                ) as response:
                    raw = response.read()
                    parsed = json.loads(raw.decode("utf-8")) if raw else None
                    elapsed = time.monotonic() - request_started
                    if elapsed >= 5:
                        LOGGER.warning(
                            "Slow GitLab API request: %s %s took %.1fs",
                            method,
                            urllib.parse.urlsplit(url).path,
                            elapsed,
                        )
                    return ApiResponse(parsed, response.headers)
            except urllib.error.HTTPError as error:
                response_text = error.read().decode("utf-8", errors="replace")[:1000]
                if method != "POST" and (error.code == 429 or error.code >= 500) and attempt < self.max_attempts - 1:
                    if self.cancel_event and self.cancel_event.is_set():
                        raise GitLabRequestCancelled("GitLab request cancelled")
                    delay = self._retry_delay(error.headers, attempt)
                    LOGGER.warning("GitLab returned HTTP %s; retrying in %s seconds", error.code, delay)
                    self._wait_before_retry(delay)
                    continue
                raise GitLabApiError(
                    f"GitLab API returned HTTP {error.code}: {response_text}"
                ) from None
            except (urllib.error.URLError, TimeoutError) as error:
                elapsed = time.monotonic() - request_started
                LOGGER.warning(
                    "GitLab API request failed: %s %s after %.1fs: %s",
                    method,
                    urllib.parse.urlsplit(url).path,
                    elapsed,
                    error,
                )
                if self.cancel_event and self.cancel_event.is_set():
                    raise GitLabRequestCancelled("GitLab request cancelled") from None
                if method == "POST" or attempt == self.max_attempts - 1:
                    raise GitLabApiError(f"GitLab API request failed: {error}") from None
                delay = self._retry_delay({}, attempt)
                LOGGER.warning("GitLab request failed; retrying in %s seconds", delay)
                self._wait_before_retry(delay)
        raise GitLabApiError("GitLab API request exhausted retries")

    def _wait_before_retry(self, delay: float) -> None:
        if self.cancel_event:
            if self.cancel_event.wait(delay):
                raise GitLabRequestCancelled("GitLab request cancelled")
        else:
            time.sleep(delay)

    @staticmethod
    def _retry_delay(headers: Any, attempt: int) -> float:
        retry_after = headers.get("Retry-After") if headers else None
        try:
            return min(max(float(retry_after), 1.0), 60.0) if retry_after else min(2**attempt, 30)
        except (TypeError, ValueError):
            return min(2**attempt, 30)

    def _list_project_label_colors(self) -> dict[str, tuple[str, str]]:
        project = urllib.parse.quote(self.config.project_id, safe="")
        path = f"/projects/{project}/labels"
        params = urllib.parse.urlencode({"per_page": "100"})
        url = f"{self.api_root}{path}?{params}"
        colors: dict[str, tuple[str, str]] = {}
        while url:
            response = self._request("GET", url)
            if not isinstance(response.data, list):
                raise GitLabApiError("Unexpected response while listing project labels")
            for label in response.data:
                name = str(label.get("name", ""))
                color = str(label.get("color", ""))
                text_color = str(label.get("text_color", ""))
                if name and re.fullmatch(r"#[0-9a-fA-F]{6}", color):
                    if not re.fullmatch(r"#[0-9a-fA-F]{6}", text_color):
                        text_color = "#1F1E24"
                    colors[name] = (color, text_color)
            next_page = response.headers.get("X-Next-Page", "").strip()
            url = f"{self.api_root}{path}?{params}&page={urllib.parse.quote(next_page)}" if next_page else ""
        return colors

    def _to_merge_request(
        self,
        item: dict[str, Any],
        label_colors: dict[str, tuple[str, str]],
    ) -> MergeRequest:
        author = item.get("author") or {}
        labels = tuple(str(label) for label in item.get("labels", []))
        label_styles = tuple(
            (label, *label_colors.get(label, ("#e8ecf2", "#1F1E24")))
            for label in labels
        )
        numbered_labels = [
            (float(match.group(1)), label)
            for label in labels
            if (match := re.match(r"^\s*(\d+(?:\.\d+)?)\s*[-–—]", label))
        ]
        highlight_label = max(numbered_labels, key=lambda item: item[0])[1] if numbered_labels else next(iter(labels), "")
        highlight_color, highlight_text_color = label_colors.get(
            highlight_label,
            ("#e8ecf2", "#1F1E24"),
        )
        api_web_url = urllib.parse.urlsplit(str(item.get("web_url", "")))
        configured_base_url = urllib.parse.urlsplit(self.config.base_url)
        web_url = urllib.parse.urlunsplit(
            (
                configured_base_url.scheme,
                configured_base_url.netloc,
                api_web_url.path,
                api_web_url.query,
                api_web_url.fragment,
            )
        )
        return MergeRequest(
            project_id=self.config.project_id,
            state_key=f"{self.config.base_url}::{self.config.project_id}",
            iid=int(item["iid"]),
            author_id=(int(author["id"]) if author.get("id") is not None else None),
            author_username=str(author.get("username", "")),
            author_name=str(author.get("name") or author.get("username", "")),
            state=str(item.get("state", "opened")),
            title=str(item.get("title", "")),
            labels=labels,
            label_styles=label_styles,
            highlight_color=highlight_color,
            highlight_text_color=highlight_text_color,
            updated_at=str(item.get("updated_at", "")),
            web_url=web_url,
            source_branch=str(item.get("source_branch", "")),
            sha=str(item.get("sha", "")),
            detailed_merge_status=str(item.get("detailed_merge_status", "")),
            requires_manual_rebase=_requires_manual_rebase(item),
            description=str(item.get("description", "") or ""),
            milestone=str((item.get("milestone") or {}).get("title", "")),
        )
