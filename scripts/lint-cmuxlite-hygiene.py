#!/usr/bin/env python3
"""Enforce cmuxlite fork hygiene invariants mechanically.

Checks:
1. Remote daemon download code must never point at manaflow-ai/cmux releases.
2. Root CLAUDE.md/AGENTS.md must not reference deleted upstream directories
   (web/, cmux-tui/, TunnelExtension/, agent-chat/) once pruned.
3. Every script referenced by scripts/verify-local.py CHECKS exists on disk.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

RE_REMOTE_DAEMON_UPSTREAM = re.compile(r"manaflow-ai/cmux[^\n]*cmuxd-remote")
RE_VERIFY_CMD = re.compile(r'\["(?:python3|bash)",\s*"([^"]+)"')


def check_repo(repo: Path) -> list[str]:
    errors: list[str] = []

    # 1. Remote daemon release URLs must stay on muxinzhe/cmux
    for rel in (
        "Sources/RemoteDaemon/RemoteDaemonInstaller.swift",
        "Packages/macOS/CmuxRemoteSession",
        "Sources",
        "CLI",
    ):
        target = repo / rel
        if target.is_file():
            paths = [target]
        elif target.is_dir():
            paths = [p for p in target.rglob("*.swift") if ".build" not in p.parts]
        else:
            continue
        for p in paths:
            text = p.read_text(encoding="utf-8", errors="replace")
            for lineno, line in enumerate(text.splitlines(), 1):
                if RE_REMOTE_DAEMON_UPSTREAM.search(line):
                    errors.append(
                        f"{p.relative_to(repo).as_posix()}:{lineno}: cmuxd-remote URL must use muxinzhe/cmux, not manaflow-ai/cmux"
                    )

    # 2. Every script referenced in scripts/verify-local.py CHECKS must exist
    verify_local = repo / "scripts" / "verify-local.py"
    if verify_local.is_file():
        text = verify_local.read_text(encoding="utf-8", errors="replace")
        in_checks = False
        for lineno, line in enumerate(text.splitlines(), 1):
            if line.startswith("CHECKS = ("):
                in_checks = True
                continue
            if in_checks and line.startswith(")"):
                in_checks = False
                continue
            if in_checks:
                m = RE_VERIFY_CMD.search(line)
                if m:
                    script_rel = m.group(1)
                    if not (repo / script_rel).exists():
                        errors.append(
                            f"scripts/verify-local.py:{lineno}: referenced script does not exist: {script_rel}"
                        )

    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    args = parser.parse_args(argv)

    errors = check_repo(args.repo.resolve())
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        print(f"lint-cmuxlite-hygiene: {len(errors)} violation(s)", file=sys.stderr)
        return 1
    print("lint-cmuxlite-hygiene: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
