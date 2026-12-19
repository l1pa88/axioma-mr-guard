from __future__ import annotations

import re
from datetime import datetime, timedelta, timezone
from typing import Any

from .config import TrackerConfig
from .gitlab import GitLabClient
from .yandex_tracker import YandexTrackerClient, tracker_error_hint


_AFLT_KEY = re.compile(r"\bAFLT-(\d+)\b", re.IGNORECASE)
_KAZ_BRANCH = re.compile(r"(?:^|/)feature/kaz-(\d+)(?:[_-]|$)", re.IGNORECASE)


def _references(*values: Any) -> set[str]:
    return {f"AFLT-{value.upper()}" for value in _AFLT_KEY.findall(" ".join(str(v or "") for v in values))}


def _kaz_atp(branch: str) -> str | None:
    match = _KAZ_BRANCH.search(branch)
    return f"kaz-{match.group(1)}" if match else None


def tracker_status_for_afl(state: str, merged_at: str = "", *, now: datetime | None = None) -> str:
    if state == "branch":
        return "Подготовка релиза"
    if state == "opened":
        return "Открыт MR"
    if state == "merged":
        try:
            merged = datetime.fromisoformat(merged_at.replace("Z", "+00:00"))
        except ValueError as error:
            raise ValueError("GitLab не вернул корректную дату слияния MR АФЛ.") from error
        if merged.tzinfo is None:
            raise ValueError("В дате слияния MR АФЛ не указан часовой пояс.")
        if (now or datetime.now(timezone.utc)) - merged > timedelta(days=7):
            return "Ожидает подтверждения"
        return "Готово к релизу"
    raise ValueError(f"Неподдерживаемое состояние MR АФЛ: {state or 'неизвестно'}.")


def apply_tracker_automation(
    config: TrackerConfig,
    axioma_mrs: list[dict[str, Any]],
    open_afl_mrs: list[dict[str, Any]],
    merged_afl_mrs: list[dict[str, Any]],
    afl_client: GitLabClient,
) -> tuple[str, ...]:
    """Idempotently copy AFL branch/release metadata to explicitly linked Tracker tasks."""
    if not (config.auto_set_atp or config.auto_set_release):
        return ()
    client = YandexTrackerClient(config)
    summaries: list[str] = []
    release_cache: dict[int, int | Exception] = {}
    for mr in axioma_mrs:
        task_keys = _references(mr.get("source_branch"), mr.get("title"), mr.get("description"))
        if not task_keys:
            continue
        linked_open = [
            afl for afl in open_afl_mrs
            if task_keys.intersection(_references(afl.get("source_branch"), afl.get("title")))
        ]
        linked_merged = [
            afl for afl in merged_afl_mrs
            if task_keys.intersection(_references(afl.get("source_branch"), afl.get("title")))
        ]
        atp_values = {
            _kaz_atp(str(afl.get("source_branch", "")))
            for afl in linked_open + linked_merged
        }
        atp_values.discard(None)
        desired: dict[str, str | int] = {}
        if config.auto_set_atp and len(atp_values) == 1:
            desired[config.atp_field_id] = next(iter(atp_values))  # type: ignore[assignment]
        elif config.auto_set_atp and len(atp_values) > 1:
            summaries.append(f"{', '.join(sorted(task_keys))}: несколько связанных AFL-веток; АТП пропущено")

        if config.auto_set_release and linked_merged:
            if len(linked_merged) != 1:
                summaries.append(f"{', '.join(sorted(task_keys))}: несколько смерженных AFL MR; релиз пропущен")
            else:
                merged_iid = int(linked_merged[0]["iid"])
                if merged_iid not in release_cache:
                    try:
                        release_cache[merged_iid] = afl_client.target_release_for_merged_mr(
                            merged_iid, config.release_label_pattern
                        )
                    except Exception as error:
                        release_cache[merged_iid] = error
                release_value = release_cache[merged_iid]
                if isinstance(release_value, Exception):
                    summaries.append(f"{', '.join(sorted(task_keys))}: целевой релиз не найден ({release_value})")
                else:
                    desired[config.release_field_id] = release_value
        if not desired:
            continue

        for task_key in client.related_issue_keys(tuple(sorted(task_keys))):
            try:
                changed = client.set_issue_fields(task_key, desired)
                if changed:
                    summaries.append(f"{task_key}: обновлены поля {', '.join(changed)}")
            except Exception as error:
                summaries.append(f"{task_key}: ошибка Tracker API ({error})")
    return tuple(summaries)


def apply_manual_tracker_fields(
    config: TrackerConfig,
    task_keys: tuple[str, ...],
    atp: str,
    afl_is_merged: bool,
    target_status: str,
    release_number: int | None,
) -> tuple[tuple[str, ...], tuple[str, ...], tuple[str, ...]]:
    """Manually set ATP/status and the release selected from AFL dev Git tags."""
    if not atp:
        raise ValueError("Не удалось определить АТП из связанной ветки АФЛ")
    desired: dict[str, str | int] = {config.atp_field_id: atp}
    if afl_is_merged:
        if release_number is None:
            raise RuntimeError("Для связанного МР АФЛ не найден целевой релиз по Git-тегам в dev")
        desired[config.release_field_id] = release_number

    client = YandexTrackerClient(config)
    related_keys = tuple(dict.fromkeys(task_keys))
    if not related_keys:
        raise RuntimeError("В имени ветки Аксиомы нет задач Yandex Tracker.")
    for key in related_keys:
        try:
            client.get_issue(key, fields=("key",))
        except RuntimeError as error:
            hint = tracker_error_hint(error, config.token_env)
            raise RuntimeError(f"Не удалось прочитать задачу {key}: {error}\n{hint}") from error
    summaries: list[str] = []
    failures: list[str] = []
    status_failures: list[str] = []
    for issue_key in related_keys:
        issue_messages: list[str] = []
        try:
            changed = client.set_issue_fields(issue_key, desired)
            field_values = {
                config.atp_field_id: f"АТП = {atp}",
            }
            if afl_is_merged and release_number is not None:
                field_values[config.release_field_id] = f"Релиз = {release_number}"
            updated_values = [field_values[field] for field in changed if field in field_values]
            issue_messages.append(
                f"{issue_key}: обновлено {', '.join(updated_values)}" if updated_values
                else f"{issue_key}: значения АТП/релиза уже актуальны"
            )
        except Exception as error:
            failures.append(f"{issue_key}, поля: {error}. {tracker_error_hint(error, config.token_env)}")
        try:
            changed_status = client.set_issue_status(issue_key, target_status)
            issue_messages.append(
                f"{issue_key}: статус установлен «{target_status}»" if changed_status
                else f"{issue_key}: статус уже «{target_status}»"
            )
        except Exception as error:
            failures.append(f"{issue_key}, статус: {error}. {tracker_error_hint(error, config.token_env)}")
            status_failures.append(issue_key)
        summaries.extend(issue_messages)
    return tuple(summaries), tuple(failures), tuple(status_failures)
