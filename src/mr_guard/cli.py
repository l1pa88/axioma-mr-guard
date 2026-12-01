from __future__ import annotations

import argparse
import logging
from pathlib import Path

from .config import load_config
from .service import PollingService


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Poll Axioma GitLab MR audit labels and validate titles"
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=Path("config.toml"),
        help="TOML configuration path (default: ./config.toml)",
    )
    parser.add_argument("--once", action="store_true", help="Poll once and exit")
    parser.add_argument(
        "--apply",
        action="store_true",
        help="Apply configured label/comment actions for failed checks",
    )
    args = parser.parse_args()

    config = load_config(args.config)
    logging.basicConfig(
        level=getattr(logging, config.log_level, logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    if args.apply:
        logging.warning("Apply mode is ON: invalid MR titles can be commented and relabeled")

    PollingService(config, apply_changes=args.apply).run(once=args.once)
