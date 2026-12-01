from __future__ import annotations

import hashlib
import re
from datetime import datetime, timedelta, timezone
from typing import Any

from .gitlab import GitLabClient


def _fingerprint(changes: tuple[dict[str, str], ...]) -> str:
    digest = hashlib.sha256()
    for change in sorted(changes, key=lambda item: (item["new_path"], item["old_path"])):
        digest.update(change["old_path"].encode("utf-8", errors="replace"))
        digest.update(b"\0")
        digest.update(change["new_path"].encode("utf-8", errors="replace"))
        digest.update(b"\0")
        digest.update(change["diff"].encode("utf-8", errors="replace"))
        digest.update(b"\0")
    return digest.hexdigest()


def _changed_lines(diff: str) -> set[str]:
    lines = set()
    for line in diff.splitlines():
        if line.startswith(("+", "-")) and not line.startswith(("+++", "---")):
            value = re.sub(r"\s+", " ", line[1:]).strip()
            if len(value) > 8:
                lines.add(value)
    return lines


def _compare(left: tuple[dict[str, str], ...], right: tuple[dict[str, str], ...]) -> tuple[float, int, int]:
    left_by_path = {item["new_path"]: _changed_lines(item["diff"]) for item in left if item["new_path"]}
    right_by_path = {item["new_path"]: _changed_lines(item["diff"]) for item in right if item["new_path"]}
    common = set(left_by_path) & set(right_by_path)
    if not common:
        return 0.0, 0, 0
    exact = 0
    weighted = 0.0
    total_weight = 0
    for path in common:
        a, b = left_by_path[path], right_by_path[path]
        if a and b:
            intersection = len(a & b)
            union = len(a | b)
            similarity = intersection / union if union else 0.0
            if similarity >= 0.98:
                exact += 1
            weight = max(1, min(len(a), len(b)))
        else:
            similarity, weight = 0.0, 1
        weighted += similarity * weight
        total_weight += weight
    return weighted / total_weight if total_weight else 0.0, len(common), exact


def _get_changes(
    project: str,
    mr: dict[str, Any],
    client: GitLabClient,
    cache: dict[tuple[str, str, str, str], dict[str, Any]],
) -> tuple[tuple[dict[str, str], ...], str]:
    row_id = str(mr["row_id"])
    sha = str(mr.get("sha", ""))
    cache_key = (project, row_id, sha, "")
    cached = next(
        (entry for ckey, entry in cache.items() if ckey[:3] == cache_key[:3] and "changes" in entry),
        None,
    )
    if cached:
        return cached["changes"], cached["fingerprint"]
    changes = client.get_merge_request_changes(int(mr["iid"]))
    fingerprint = _fingerprint(changes)
    cache[cache_key] = {"changes": changes, "fingerprint": fingerprint}
    return changes, fingerprint


def evaluate_linked_code_similarity(
    axioma_mrs: list[dict[str, Any]],
    afl_mrs: list[dict[str, Any]],
    axioma_client: GitLabClient,
    afl_client: GitLabClient,
    cache: dict[tuple[str, str, str, str], dict[str, Any]],
) -> list[dict[str, Any]]:
    """Score already established pairs in the background without changing their relation."""
    afl_by_id = {str(mr["row_id"]): mr for mr in afl_mrs}
    evaluations = []
    for axioma in axioma_mrs:
        linked_ids = tuple(str(value) for value in axioma.get("linked_ids", ()))
        if not linked_ids:
            continue
        for afl_id in linked_ids:
            afl = afl_by_id.get(afl_id)
            if not afl:
                continue
            evaluation = {
                "axioma_id": str(axioma["row_id"]),
                "afl_id": afl_id,
                "score": 0.0,
                "common_files": 0,
                "exact_files": 0,
                "passed": None,
                "axioma_sha": str(axioma.get("sha", "")),
                "afl_sha": str(afl.get("sha", "")),
            }
            try:
                axioma_changes, _ = _get_changes("axioma", axioma, axioma_client, cache)
                afl_changes, _ = _get_changes("afl", afl, afl_client, cache)
                score, common_files, exact_files = _compare(axioma_changes, afl_changes)
                evaluation.update({
                    "score": score,
                    "common_files": common_files,
                    "exact_files": exact_files,
                    "passed": common_files >= 1 and exact_files >= 1 and score >= 0.65,
                })
            except Exception as error:
                evaluation["error"] = str(error)
            evaluations.append(evaluation)
    return evaluations


def find_code_matches(
    axioma_mrs: list[dict[str, Any]],
    afl_mrs: list[dict[str, Any]],
    axioma_client: GitLabClient,
    afl_client: GitLabClient,
    cache: dict[tuple[str, str, str, str], dict[str, Any]],
) -> list[dict[str, Any]]:
    """Find likely counterparts; bounded work keeps background API traffic finite."""
    matches: list[dict[str, Any]] = []
    completed_times = []
    for mr in afl_mrs:
        if not str(mr.get("row_id", "")).startswith("afl-completed-"):
            continue
        raw = str(mr.get("merged_at") or mr.get("updated_at") or "")
        try:
            moment = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if moment.tzinfo is None:
                moment = moment.replace(tzinfo=timezone.utc)
            completed_times.append(moment)
        except ValueError:
            pass

    def date_priority(mr: dict[str, Any]) -> float:
        if not completed_times:
            return float("inf")
        try:
            moment = datetime.fromisoformat(str(mr.get("updated_at", "")).replace("Z", "+00:00"))
            if moment.tzinfo is None:
                moment = moment.replace(tzinfo=timezone.utc)
            return min(abs((moment - other).total_seconds()) for other in completed_times)
        except ValueError:
            return float("inf")

    # Search all displayed MRs that still lack an open-MR relation. An AFLT key
    # found in a merged AFL MR's commits is authoritative and takes precedence
    # over code similarity (including when multiple Axioma MRs share that task).
    axioma_candidates = sorted(
        (mr for mr in axioma_mrs if not mr.get("linked_ids")), key=date_priority
    )
    open_candidates = [mr for mr in afl_mrs if not str(mr.get("row_id", "")).startswith("afl-completed-")][:10]
    completed_candidates = [mr for mr in afl_mrs if str(mr.get("row_id", "")).startswith("afl-completed-")][:30]
    afl_candidates = open_candidates + completed_candidates

    def parse_moment(raw: str) -> datetime | None:
        try:
            moment = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)
        except ValueError:
            return None

    reference_matches: list[dict[str, Any]] = []
    unresolved_axioma: list[dict[str, Any]] = []
    authoritative_afl_ids: set[str] = set()
    for axioma in axioma_candidates:
        key = str(axioma["row_id"])
        refs = {
            f"AFLT-{value}"
            for value in re.findall(
                r"AFLT-(\d+)",
                f"{axioma.get('source_branch', '')} {axioma.get('title', '')}",
                re.IGNORECASE,
            )
        }
        exact = [
            afl for afl in completed_candidates
            if refs.intersection(str(value) for value in afl.get("references", ()))
        ]
        if exact:
            authoritative_afl_ids.update(str(afl["row_id"]) for afl in exact)
            # If duplicate completed AFL MRs carry the same task key, select the
            # one closest in time to this Axioma MR. Duplicate Axioma MRs for the
            # same task remain linked to that same authoritative AFL MR.
            axioma_time = parse_moment(str(axioma.get("updated_at", "")))

            def distance(afl: dict[str, Any]) -> float:
                afl_time = parse_moment(str(afl.get("merged_at") or afl.get("updated_at", "")))
                if not axioma_time or not afl_time:
                    return float("inf")
                return abs((afl_time - axioma_time).total_seconds())

            selected = min(
                exact,
                key=distance,
            )
            afl_id = str(selected["row_id"])
            reference_matches.append({
                "axioma_id": key,
                "afl_id": afl_id,
                "match_type": "reference",
                "score": None,
                "common_files": 0,
                "exact_files": 0,
                "axioma_sha": str(axioma.get("sha", "")),
                "afl_sha": str(selected.get("sha", "")),
            })
        else:
            unresolved_axioma.append(axioma)

    # Do not let a code-only guess attach another Axioma MR to an AFL MR that
    # already has an authoritative AFLT relation.
    code_afl_candidates = [
        afl for afl in afl_candidates if str(afl["row_id"]) not in authoritative_afl_ids
    ]
    afl_changes: dict[str, tuple[dict[str, str], ...]] = {}
    afl_fingerprints: dict[str, str] = {}
    for afl in code_afl_candidates:
        key = str(afl["row_id"])
        afl_changes[key], afl_fingerprints[key] = _get_changes("afl", afl, afl_client, cache)

    for axioma in unresolved_axioma:
        akey = str(axioma["row_id"])
        axioma_changes, axioma_fingerprint = _get_changes("axioma", axioma, axioma_client, cache)
        best_strong: tuple[float, int, int, dict[str, Any]] | None = None
        best_doubtful: tuple[float, int, int, dict[str, Any]] | None = None
        for afl in code_afl_candidates:
            fkey = str(afl["row_id"])
            score, common_files, exact_files = _compare(axioma_changes, afl_changes[fkey])
            if common_files < 1:
                continue
            candidate = (score, common_files, exact_files, afl)
            if exact_files >= 1 and score >= 0.65:
                if best_strong is None or candidate[:3] > best_strong[:3]:
                    best_strong = candidate
            elif score >= 0.50:
                if best_doubtful is None or candidate[:3] > best_doubtful[:3]:
                    best_doubtful = candidate
        best = best_strong or best_doubtful
        if best:
            score, common_files, exact_files, afl = best
            matches.append({
                "axioma_id": akey,
                "afl_id": str(afl["row_id"]),
                "match_type": "code" if best_strong else "doubtful_code",
                "score": score,
                "common_files": common_files,
                "exact_files": exact_files,
                "axioma_fingerprint": axioma_fingerprint,
                "afl_fingerprint": afl_fingerprints[str(afl["row_id"])],
                "axioma_sha": str(axioma.get("sha", "")),
                "afl_sha": str(afl.get("sha", "")),
            })
    return reference_matches + matches


def limit_completed_candidates(
    axioma_mrs: list[dict[str, Any]], completed_mrs: list[dict[str, Any]], days: int = 45, limit: int = 30
) -> list[dict[str, Any]]:
    """Keep recent completed AFL MRs near displayed Axioma MRs without a relation."""
    windows: list[tuple[datetime, datetime]] = []
    for mr in axioma_mrs:
        if mr.get("linked_ids"):
            continue
        raw = str(mr.get("updated_at", ""))
        try:
            moment = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if moment.tzinfo is None:
                moment = moment.replace(tzinfo=timezone.utc)
            windows.append((moment - timedelta(days=days), moment + timedelta(days=days)))
        except ValueError:
            continue
    candidates = []
    for mr in completed_mrs:
        raw = str(mr.get("merged_at") or mr.get("updated_at") or "")
        try:
            moment = datetime.fromisoformat(raw.replace("Z", "+00:00"))
            if moment.tzinfo is None:
                moment = moment.replace(tzinfo=timezone.utc)
        except ValueError:
            continue
        if any(start <= moment <= end for start, end in windows):
            row = dict(mr)
            row["row_id"] = f"afl-completed-{mr['iid']}"
            candidates.append(row)
    candidates.sort(key=lambda item: str(item.get("merged_at", "")), reverse=True)
    return candidates[:limit]
