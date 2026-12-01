from __future__ import annotations

import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request

from .config import TrackerConfig

_AFLT_ISSUE_KEY = re.compile(r"^AFLT-(\d+)$", re.IGNORECASE)


class YandexTrackerClient:
    """Read Tracker issues and expose related task links through its v3 API."""

    def __init__(self, config: TrackerConfig, timeout_seconds: int = 10) -> None:
        self.config = config
        self.timeout_seconds = timeout_seconds

    def _request(self, method: str, path: str, payload: dict | None = None) -> object:
        token = os.environ.get(self.config.token_env, "").strip()
        if not token:
            raise RuntimeError(f"Не задана переменная токена {self.config.token_env}")
        if not self.config.organization_id.strip():
            raise RuntimeError("Не указан ID организации Yandex Tracker")
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8") if payload is not None else None
        request = urllib.request.Request(
            f"https://api.tracker.yandex.net{path}",
            data=data,
            headers={
                "Authorization": f"OAuth {token}",
                self.config.organization_header: self.config.organization_id.strip(),
                "Accept": "application/json",
                **({"Content-Type": "application/json"} if data is not None else {}),
            },
            method=method,
        )
        try:
            with urllib.request.urlopen(request, timeout=self.timeout_seconds) as response:
                raw = response.read()
            return json.loads(raw.decode("utf-8")) if raw else {}
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", errors="replace")[:500]
            raise RuntimeError(f"Tracker API HTTP {error.code}: {detail}") from error
        except (urllib.error.URLError, TimeoutError) as error:
            raise RuntimeError(f"Tracker API недоступен: {error}") from error

    def get_issue(self, key: str, fields: tuple[str, ...] = ()) -> dict:
        encoded_key = urllib.parse.quote(key, safe="")
        query = "?" + urllib.parse.urlencode({"fields": ",".join(fields)}) if fields else ""
        payload = self._request("GET", f"/v3/issues/{encoded_key}{query}")
        if not isinstance(payload, dict):
            raise RuntimeError("Tracker API вернул неожиданный ответ")
        return payload

    def set_issue_status(self, issue_key: str, target_display: str) -> bool:
        """Move an issue through an available Tracker transition by target display name."""
        issue = self.get_issue(issue_key)
        current = issue.get("status") or {}
        current_display = str(current.get("display", "") if isinstance(current, dict) else current)
        if current_display.strip().casefold() == target_display.casefold():
            return False

        encoded_key = urllib.parse.quote(issue_key, safe="")
        transitions = self._request("GET", f"/v3/issues/{encoded_key}/transitions")
        if not isinstance(transitions, list):
            raise RuntimeError(f"Tracker API не вернул переходы для {issue_key}")
        transition_id = None
        for transition in transitions:
            if not isinstance(transition, dict):
                continue
            destination = transition.get("to") or {}
            display = destination.get("display", "") if isinstance(destination, dict) else destination
            if str(display).strip().casefold() == target_display.casefold():
                transition_id = transition.get("id") or transition.get("key")
                if transition_id is not None:
                    break
        if transition_id is None:
            raise RuntimeError(f"Для {issue_key} нет доступного перехода в статус «{target_display}»")
        encoded_transition = urllib.parse.quote(str(transition_id), safe="")
        self._request(
            "POST", f"/v3/issues/{encoded_key}/transitions/{encoded_transition}/_execute", {}
        )
        return True

    def set_issue_fields(self, issue_key: str, values: dict[str, str | int]) -> tuple[str, ...]:
        """Set configured issue fields only when their current value differs."""
        current = self.get_issue(issue_key, fields=tuple(values))
        changes = {
            field: value for field, value in values.items()
            if str(current.get(field) if current.get(field) is not None else "").strip() != str(value)
        }
        if not changes:
            return ()
        encoded_key = urllib.parse.quote(issue_key, safe="")
        self._request("PATCH", f"/v3/issues/{encoded_key}", changes)
        return tuple(changes)

    def check_branch_issue(self, issue_key: str) -> tuple[bool, str]:
        issue = self.get_issue(issue_key)
        status = issue.get("status") or {}
        status_name = str(status.get("display", "") if isinstance(status, dict) else status)
        field_result = ""
        field_id = self.config.branch_task_field.strip()
        if field_id:
            value = issue.get(field_id)
            if isinstance(value, dict):
                value = value.get("key") or value.get("display") or value.get("value") or value
            if isinstance(value, list):
                normalized = [str(item.get("key", item.get("display", item))) if isinstance(item, dict) else str(item) for item in value]
                field_result = ", ".join(normalized)
            else:
                field_result = str(value or "")
        status_ok = status_name.casefold() == self.config.expected_status.casefold()
        relation_ok = not field_id or bool(field_result.strip())
        details = [f"{issue_key}: статус «{status_name or 'неизвестен'}»"]
        if field_id:
            details.append(f"поле {field_id}: {field_result or 'пусто'}")
        if field_id:
            details.append("связь заполнена" if relation_ok else "связь не заполнена")
        return status_ok and relation_ok, "; ".join(details)

    def related_issue_keys(self, issue_keys: tuple[str, ...]) -> tuple[str, ...]:
        """Include branch issues and their taskBranch references, without duplicates."""
        found: list[str] = []
        for value in issue_keys:
            match = _AFLT_ISSUE_KEY.fullmatch(str(value).strip())
            if match:
                key = f"AFLT-{match.group(1)}"
                if key not in found:
                    found.append(key)
        for key in tuple(found):
            try:
                issue = self.get_issue(key)
            except Exception:
                continue
            task_branch = issue.get(self.config.branch_task_field)
            candidates: list[str] = []
            if isinstance(task_branch, dict):
                candidates.extend(str(task_branch.get(item, "")) for item in ("key", "display", "self", "url"))
            elif isinstance(task_branch, list):
                for item in task_branch:
                    if isinstance(item, dict):
                        candidates.extend(
                            str(item.get(field, ""))
                            for field in ("key", "display", "self", "url")
                        )
                    elif item:
                        candidates.append(str(item))
            elif task_branch:
                candidates.append(str(task_branch))
            for candidate in candidates:
                for match in re.finditer(r"\b(AFLT-\d+)\b", candidate, re.IGNORECASE):
                    referenced_key = f"AFLT-{match.group(1).split('-', 1)[1]}"
                    if referenced_key not in found:
                        found.append(referenced_key)
        return tuple(found)
