from __future__ import annotations

import hashlib
import sqlite3
from pathlib import Path

from .models import Evaluation


class StateStore:
    def __init__(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        self.connection = sqlite3.connect(path)
        self.connection.execute(
            """CREATE TABLE IF NOT EXISTS evaluations (
                project_id TEXT NOT NULL,
                mr_iid INTEGER NOT NULL,
                signature TEXT NOT NULL,
                outcome TEXT NOT NULL,
                processed_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                PRIMARY KEY (project_id, mr_iid, signature)
            )"""
        )
        self.connection.commit()

    def has_seen(
        self,
        project_id: str,
        mr_iid: int,
        signature: str,
        include_dry_run: bool = True,
    ) -> bool:
        outcomes = "('passed', 'remediated', 'dry-run-failed')" if include_dry_run else "('passed', 'remediated')"
        row = self.connection.execute(
            f"""SELECT 1 FROM evaluations
               WHERE project_id=? AND mr_iid=? AND signature=?
                 AND outcome IN {outcomes}""",
            (project_id, mr_iid, signature),
        ).fetchone()
        return row is not None

    def record(self, evaluation: Evaluation, outcome: str) -> None:
        self.connection.execute(
            "INSERT OR REPLACE INTO evaluations(project_id,mr_iid,signature,outcome) VALUES(?,?,?,?)",
            (
                evaluation.merge_request.state_key,
                evaluation.merge_request.iid,
                evaluation_signature(evaluation),
                outcome,
            ),
        )
        self.connection.commit()

    def close(self) -> None:
        self.connection.close()


def evaluation_signature(evaluation: Evaluation) -> str:
    mr = evaluation.merge_request
    check_state = "\0".join(
        f"{check.rule}:{check.passed}:{check.message}" for check in evaluation.checks
    )
    source = "\0".join((mr.title, mr.updated_at, ",".join(mr.labels), mr.sha, check_state))
    return hashlib.sha256(source.encode("utf-8")).hexdigest()
