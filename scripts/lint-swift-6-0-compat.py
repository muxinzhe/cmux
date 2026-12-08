#!/usr/bin/env python3
"""Enforce Swift 6.0 compatibility in app-linked Swift code.

Replaces prose in skills/cmux-architecture/references/swift-6-0-compatibility.md
and .github/review-bot-rules/swift-concurrent-annotation.md:
1. No `nonisolated` on struct/enum/class/protocol/actor declarations (SE-0449, Swift 6.1).
2. No bare `@concurrent` outside `#if compiler(>=6.2)` (SE-0461, Swift 6.2).
3. No unboxed `@TaskLocal` storing Foundation dynamic-size types (UUID, Date, URL).
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import sys

RE_NONISO_TYPE = re.compile(
    r"^\s*(?:(?:public|internal|private|fileprivate|package)\s+)*"
    r"nonisolated\s+(?:final\s+|indirect\s+|open\s+)*"
    r"(?:struct|enum|class|protocol|actor)\b"
)
RE_CONCURRENT = re.compile(r"@concurrent\b")
RE_UNBOXED_TASKLOCAL = re.compile(
    r"@TaskLocal\b[^\n]*\b(?:var|let)\s+\w+\s*:\s*(?:Foundation\.)?(?:UUID|Date|URL)\b"
)


def iter_app_swift_files(repo_root: Path) -> list[Path]:
    roots = [repo_root / "Sources", repo_root / "CLI"]
    for pkg_group in ("Packages/macOS", "Packages/Shared"):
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
            dns[:] = sorted(d for d in dns if d not in (".build", "Tests"))
            for fn in sorted(fns):
                if fn.endswith(".swift"):
                    files.append(Path(dp) / fn)
    return files


def scan_text(rel_path: str, text: str) -> list[tuple[str, str]]:
    """Return list of (fingerprint, message) violations."""
    findings: list[tuple[str, str]] = []
    compiler_62_depth = 0
    for lineno, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("*"):
            continue
        if re.match(r"^#if\s+compiler\(>=6\.2\)", stripped):
            compiler_62_depth += 1
            continue
        if stripped.startswith("#else") or stripped.startswith("#endif"):
            if compiler_62_depth > 0:
                compiler_62_depth -= 1
            continue
        if RE_NONISO_TYPE.search(line):
            fp = f"nonisolated-type:{rel_path}:{stripped}"
            findings.append((fp, f"{rel_path}:{lineno}: SE-0449 nonisolated type decl breaks Swift 6.0: {stripped}"))
        if RE_CONCURRENT.search(line) and compiler_62_depth == 0:
            fp = f"bare-concurrent:{rel_path}:{stripped}"
            findings.append((fp, f"{rel_path}:{lineno}: bare @concurrent must be gated by #if compiler(>=6.2): {stripped}"))
        if RE_UNBOXED_TASKLOCAL.search(line):
            fp = f"unboxed-tasklocal:{rel_path}:{stripped}"
            findings.append((fp, f"{rel_path}:{lineno}: @TaskLocal with UUID/Date/URL must box via TaskLocalReference: {stripped}"))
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
    baseline_path = args.baseline or (repo / "scripts" / "lint-swift-6-0-compat-baseline.txt")

    all_findings: list[tuple[str, str]] = []
    for path in iter_app_swift_files(repo):
        rel = path.relative_to(repo).as_posix()
        all_findings.extend(scan_text(rel, path.read_text(encoding="utf-8", errors="replace")))

    if args.write_baseline:
        fps = sorted({fp for fp, _ in all_findings})
        baseline_path.write_text(
            "# Baseline allowlist for pre-existing Swift 6.0 compat debt (do not add new entries)\n"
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
        print(f"lint-swift-6-0-compat: {len(active)} active violation(s)", file=sys.stderr)
        return 1
    print(f"lint-swift-6-0-compat: ok ({len(all_findings)} baselined, 0 active)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
