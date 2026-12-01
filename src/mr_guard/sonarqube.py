from __future__ import annotations

import base64
import json
import os
import ssl
import urllib.error
import urllib.parse
import urllib.request


class SonarQubeApiError(RuntimeError):
    pass


def get_sonarqube_token() -> str:
    token = os.environ.get("SONARQUBE_API_TOKEN", "").strip()
    if token:
        return token
    if os.name == "nt":
        try:
            import winreg

            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                token, _ = winreg.QueryValueEx(key, "SONARQUBE_API_TOKEN")
            if isinstance(token, str) and token.strip():
                return token.strip()
        except (OSError, ImportError):
            pass
    raise RuntimeError("Missing SonarQube token in SONARQUBE_API_TOKEN")


class SonarQubeClient:
    """Read-only SonarQube issues client for analyzed pull requests."""

    def __init__(self, token: str, timeout_seconds: int = 20) -> None:
        self.token = token
        self.timeout_seconds = timeout_seconds

    def get_open_issue_summary(
        self,
        sonar_url: str,
        project_key: str,
        pull_request: str,
    ) -> tuple[int, tuple[tuple[str, int], ...]]:
        parsed = urllib.parse.urlsplit(sonar_url)
        params = urllib.parse.urlencode(
            {
                "componentKeys": project_key,
                "pullRequest": pull_request,
                "resolved": "false",
                "types": "BUG,VULNERABILITY,CODE_SMELL",
                "facets": "severities",
                "ps": "1",
            }
        )
        url = urllib.parse.urlunsplit(
            (parsed.scheme, parsed.netloc, "/api/issues/search", params, "")
        )
        credentials = base64.b64encode(f"{self.token}:".encode("utf-8")).decode("ascii")
        request = urllib.request.Request(
            url,
            headers={
                "Authorization": f"Basic {credentials}",
                "Accept": "application/json",
                "User-Agent": "axioma-mr-guard/0.1",
            },
        )
        parsed_url = urllib.parse.urlsplit(url)
        context = ssl.create_default_context() if parsed_url.scheme == "https" else None
        try:
            with urllib.request.urlopen(
                request,
                timeout=self.timeout_seconds,
                context=context,
            ) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            error.read()
            raise SonarQubeApiError(f"SonarQube API returned HTTP {error.code}") from None
        except (urllib.error.URLError, TimeoutError) as error:
            raise SonarQubeApiError(f"SonarQube API request failed: {error}") from None
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise SonarQubeApiError(f"Unexpected SonarQube API response: {error}") from None

        total = payload.get("total")
        if not isinstance(total, int):
            raise SonarQubeApiError("SonarQube response has no issue total")
        severities: dict[str, int] = {}
        for facet in payload.get("facets", []):
            if facet.get("property") == "severities":
                severities = {
                    str(item.get("val", "")).upper(): int(item.get("count", 0))
                    for item in facet.get("values", [])
                }
                break
        return total, tuple(sorted(severities.items()))

    def get_quality_gate_status(self, sonar_url: str, project_key: str, pull_request: str) -> str:
        parsed = urllib.parse.urlsplit(sonar_url)
        params = urllib.parse.urlencode({"projectKey": project_key, "pullRequest": pull_request})
        url = urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, "/api/qualitygates/project_status", params, ""))
        credentials = base64.b64encode(f"{self.token}:".encode("utf-8")).decode("ascii")
        request = urllib.request.Request(url, headers={
            "Authorization": f"Basic {credentials}",
            "Accept": "application/json",
            "User-Agent": "axioma-mr-guard/0.1",
        })
        parsed_url = urllib.parse.urlsplit(url)
        context = ssl.create_default_context() if parsed_url.scheme == "https" else None
        try:
            with urllib.request.urlopen(request, timeout=self.timeout_seconds, context=context) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            error.read()
            raise SonarQubeApiError(f"SonarQube quality gate returned HTTP {error.code}") from None
        except (urllib.error.URLError, TimeoutError) as error:
            raise SonarQubeApiError(f"SonarQube quality gate request failed: {error}") from None
        status = str((payload.get("projectStatus") or {}).get("status", "")).upper()
        if status not in {"OK", "ERROR", "WARN", "NONE"}:
            raise SonarQubeApiError("SonarQube returned no quality gate status")
        return status
