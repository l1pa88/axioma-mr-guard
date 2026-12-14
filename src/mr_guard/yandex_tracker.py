from __future__ import annotations

import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request

from .config import TrackerConfig

_AFLT_ISSUE_KEY = re.compile(r"^AFLT-(\d+)$", re.IGNORECASE)


class TrackerHttpError(RuntimeError):
    def __init__(self, status: int, detail: str) -> None:
        self.status = status
        super().__init__(f"Tracker API HTTP {status}: {detail}")


def tracker_error_hint(error: Exception, token_env: str) -> str:
    if isinstance(error, TrackerHttpError):
        if error.status == 401:
            return f"Обновите OAuth-токен {token_env} во вкладке «Токены»."
        if error.status in (400, 403, 404):
            return ("Сверьте ID и заголовок организации во вкладке «Yandex Tracker». "
                    "Проверьте доступ владельца токена к организации и право на нужное действие в задаче.")
        if error.status == 429 or error.status >= 500:
            return "Повторите попытку позже."
    if isinstance(error.__cause__, (urllib.error.URLError, TimeoutError)):
        return "Проверьте доступ к api.tracker.yandex.net, VPN и настройки прокси."
    return "Проверьте настройки подключения и права на действие в Yandex Tracker."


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
            detail = error.read().decode("utf-8", errors="replace").replace(token, "[скрыто]")[:500]
            raise TrackerHttpError(error.code, detail) from error
        except (urllib.error.URLError, TimeoutError) as error:
            raise RuntimeError(f"Tracker API недоступен: {error}") from error

    def check_access(self) -> None:
        user = self._request("GET", "/v3/myself")
        if not isinstance(user, dict) or not user.get("uid", user.get("id")):
            raise RuntimeError("Tracker API вернул неожиданный ответ на проверку доступа")

    def get_issue(self, key: str, fields: tuple[str, ...] = ()) -> dict:
        encoded_key = urllib.parse.quote(key, safe="")
        query = "?" + urllib.parse.urlencode({"fields": ",".join(fields)}) if fields else ""
        payload = self._request("GET", f"/v3/issues/{encoded_key}{query}")
        if not isinstance(payload, dict):
            raise RuntimeError("Tracker API вернул неожиданный ответ")
        return payload

    def set_issue_status(self, issue_key: str, target_display: str) -> bool:
        """Follow an unambiguous workflow route to the requested display status."""
        encoded_key = urllib.parse.quote(issue_key, safe="")
        target_folded = target_display.strip().casefold()
        changed = False
        visited: set[str] = set()

        for _step_number in range(32):
            issue = self.get_issue(issue_key)
            current_status = issue.get("status") or {}
            if not isinstance(current_status, dict):
                raise RuntimeError(f"Tracker не вернул статус для {issue_key}")
            current_id = str(current_status.get("id") or current_status.get("key") or "")
            current_display = str(current_status.get("display") or "")
            if current_display.strip().casefold() == target_folded:
                return changed
            if not current_id:
                raise RuntimeError(f"Tracker не вернул идентификатор статуса для {issue_key}")
            if current_id in visited:
                raise RuntimeError(f"Маршрут статусов для {issue_key} зациклился на «{current_display}»")
            visited.add(current_id)

            available = self._issue_transitions(issue_key, encoded_key)
            direct = [
                item for item in available
                if self._status_display(item.get("to")).strip().casefold() == target_folded
            ]
            if len(direct) == 1:
                self._execute_issue_transition(issue_key, encoded_key, direct[0])
                changed = True
                continue
            if len(direct) > 1:
                raise RuntimeError(
                    f"Для {issue_key} доступно несколько переходов в «{target_display}»"
                )

            route = self._workflow_route(issue, current_id, target_folded)
            if not route:
                raise RuntimeError(
                    f"В рабочем процессе не найден маршрут из «{current_display}» "
                    f"в «{target_display}» для {issue_key}"
                )
            if len(route) > 1:
                shortest_length = len(route[0])
                shortest = [candidate for candidate in route if len(candidate) == shortest_length]
                if len(shortest) != 1:
                    raise RuntimeError(
                        f"Для {issue_key} найдено несколько одинаково коротких маршрутов "
                        f"в «{target_display}»; требуется ручной выбор"
                    )
                route = shortest

            first_action = route[0][0]
            action_id = str(first_action.get("id") or "")
            next_status_id = self._status_id(first_action.get("target"))
            executable = [
                item for item in available
                if str(item.get("id") or "") == action_id
                and self._status_id(item.get("to")) == next_status_id
            ]
            if len(executable) != 1:
                path = " → ".join(
                    str(entry.get("display") or "?")
                    for entry in [current_status] + [edge.get("target", {}) for edge in route[0]]
                )
                raise RuntimeError(
                    f"Следующий шаг маршрута для {issue_key} сейчас недоступен: {path}"
                )
            self._execute_issue_transition(issue_key, encoded_key, executable[0])
            changed = True

        raise RuntimeError(f"Для {issue_key} превышен лимит шагов маршрута к «{target_display}»")

    @staticmethod
    def _status_id(status: object) -> str:
        if isinstance(status, dict):
            return str(status.get("id") or status.get("key") or "")
        return str(status or "")

    @staticmethod
    def _status_display(status: object) -> str:
        if isinstance(status, dict):
            return str(status.get("display") or "")
        return str(status or "")

    def _issue_transitions(self, issue_key: str, encoded_key: str | None = None) -> list[dict]:
        encoded_key = encoded_key or urllib.parse.quote(issue_key, safe="")
        payload = self._request("GET", f"/v3/issues/{encoded_key}/transitions")
        if not isinstance(payload, list):
            raise RuntimeError(f"Tracker API не вернул переходы для {issue_key}")
        return [item for item in payload if isinstance(item, dict)]

    def _execute_issue_transition(self, issue_key: str, encoded_key: str, transition: dict) -> None:
        transition_id = transition.get("id") or transition.get("key")
        if transition_id is None:
            raise RuntimeError(f"У перехода Tracker для {issue_key} отсутствует ID")
        encoded_transition = urllib.parse.quote(str(transition_id), safe="")
        self._request(
            "POST", f"/v3/issues/{encoded_key}/transitions/{encoded_transition}/_execute", {}
        )

    def _workflow_route(
        self,
        issue: dict,
        current_status_id: str,
        target_display_folded: str,
    ) -> list[list[dict]]:
        queue = issue.get("queue") or {}
        issue_type = issue.get("type") or {}
        if not isinstance(queue, dict) or not isinstance(issue_type, dict):
            return []
        queue_key = str(queue.get("key") or queue.get("id") or "").strip()
        type_ids = {
            value.strip().casefold()
            for value in (str(issue_type.get("key") or ""), str(issue_type.get("id") or ""))
            if value.strip()
        }
        if not queue_key or not type_ids:
            return []

        encoded_queue = urllib.parse.quote(queue_key, safe="")
        workflow_map = self._request("GET", f"/v3/queues/{encoded_queue}/workflows")
        if not isinstance(workflow_map, dict):
            return []
        workflow_ids = [
            str(workflow_id)
            for workflow_id, types in workflow_map.items()
            if isinstance(types, list)
            and any(
                isinstance(item, dict)
                and type_ids.intersection(
                    {str(item.get("key") or "").casefold(), str(item.get("id") or "").casefold()}
                )
                for item in types
            )
        ]
        if len(workflow_ids) != 1:
            return []

        workflow_id = urllib.parse.quote(workflow_ids[0], safe="")
        workflow = self._request("GET", f"/v3/workflows/{workflow_id}")
        if not isinstance(workflow, dict) or not isinstance(workflow.get("steps"), list):
            return []
        graph: dict[str, list[dict]] = {}
        target_ids: set[str] = set()
        for step in workflow["steps"]:
            if not isinstance(step, dict):
                continue
            status = step.get("status") or {}
            source_id = self._status_id(status)
            if not source_id:
                continue
            if self._status_display(status).strip().casefold() == target_display_folded:
                target_ids.add(source_id)
            actions = step.get("actions") or []
            if isinstance(actions, list):
                graph[source_id] = [
                    action for action in actions
                    if isinstance(action, dict)
                    and action.get("id") is not None
                    and self._status_id(action.get("target"))
                ]
        if not target_ids:
            return []

        queue_nodes: list[tuple[str, list[dict]]] = [(current_status_id, [])]
        visited_depth: dict[str, int] = {current_status_id: 0}
        found: list[list[dict]] = []
        target_depth: int | None = None
        cursor = 0
        while cursor < len(queue_nodes):
            status_id, path = queue_nodes[cursor]
            cursor += 1
            if target_depth is not None and len(path) >= target_depth:
                continue
            for action in graph.get(status_id, []):
                target_id = self._status_id(action.get("target"))
                next_path = path + [action]
                if target_id in target_ids:
                    target_depth = len(next_path)
                    found.append(next_path)
                    continue
                depth = len(next_path)
                if depth <= visited_depth.get(target_id, 10**9):
                    visited_depth[target_id] = depth
                    queue_nodes.append((target_id, next_path))
        if not found:
            return []
        shortest_length = min(len(path) for path in found)
        return [path for path in found if len(path) == shortest_length]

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

    def related_issue_keys(self, issue_keys: tuple[str, ...], *, strict: bool = False) -> tuple[str, ...]:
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
            except Exception as error:
                if strict:
                    raise RuntimeError(f"Не удалось прочитать задачу {key}: {error}") from error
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
