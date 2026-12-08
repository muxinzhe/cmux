#!/usr/bin/env python3
"""Reject new test-only or debug-only seams in production Swift Sources/.

Replaces prose in .github/review-bot-rules/no-test-debug-seam-in-production-source.md
and REVIEW.md section 8.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import sys

RE_TEST_SEAM = re.compile(
    r"\b(?:func|var|let)\s+([A-Za-z_]\w*(?:ForTesting|ForTests|TestHook|TestSeam)|(?:testOnly|_test)[A-Za-z0-9_]*)\b"
)


def iter_production_swift(repo_root: Path) -> list[Path]:
    roots = [repo_root / "Sources", repo_root / "CLI"]
    for pkg_group in ("Packages/macOS", "Packages/Shared", "Packages/iOS"):
        group_dir = repo_root / pkg_group
        if group_dir.is_dir():
            for pkg in sorted(group_dir.iterdir()):
                src = pkg / "Sources"
                if src.is_dir():
                    roots.append(src)
    files: list[Path] = []
    for base in roots:
        if not base.is_dir():
            continue
        for dp, dns, fns in os.walk(base):
            dns[:] = sorted(d for d in dns if d not in (".build", "Tests", "Debug"))
            for fn in sorted(fns):
                if fn.endswith(".swift"):
                    files.append(Path(dp) / fn)
    return files


def scan_text(rel_path: str, text: str) -> list[tuple[str, str]]:
    findings: list[tuple[str, str]] = []
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("*"):
            continue
        m = RE_TEST_SEAM.search(line)
        if m:
            sym = m.group(1)
            fp = f"{rel_path}:{sym}"
            findings.append(
                (fp, f"{rel_path}:{lineno}: test/debug seam '{sym}' in production source (use @testable import instead)")
            )
    return findings


def load_baseline(path: Path) -> set[str]:
    if not path.is_file():
        return set()
    return {
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--baseline", type=Path, default=None)
    parser.add_argument("--write-baseline", action="store_true")
    args = parser.parse_args(argv)

    repo = args.repo.resolve()
    baseline_path = args.baseline or (repo / "scripts" / "lint-no-test-seams-baseline.txt")

    all_findings: list[tuple[str, str]] = []
    for path in iter_production_swift(repo):
        rel = path.relative_to(repo).as_posix()
        all_findings.extend(scan_text(rel, path.read_text(encoding="utf-8", errors="replace")))

    if args.write_baseline:
        fps = sorted({fp for fp, _ in all_findings})
        baseline_path.write_text(
            "# Baseline allowlist for pre-existing test seams (do not add new entries)\n"
            + "\n".join(fps)
            + ("\n" if fps else ""),
            encoding="utf-8",
        )
        print(f"Wrote {len(fps)} baseline entries to {baseline_path}")
        return 0

    baseline = load_baseline(baseline_path)
    active = [(fp, msg) for fp, msg in all_findings if fp not in baseline]
    if active:
        for _, msg in active:
            print(msg, file=sys.stderr)
        print(f"lint-no-test-seams: {len(active)} active violation(s)", file=sys.stderr)
        return 1
    print(f"lint-no-test-seams: ok ({len(all_findings)} baselined, 0 active)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
