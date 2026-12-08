#!/usr/bin/env python3
"""Unit tests for the mechanical enforcement linters that replace prose rules."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parent.parent


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestSwift60CompatLint(unittest.TestCase):
    def setUp(self):
        self.mod = load_module("lint_swift_6_0_compat", "lint-swift-6-0-compat.py")

    def test_rejects_nonisolated_type_decl(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "public nonisolated struct Foo {}\n")
        self.assertEqual(len(hits), 1)
        self.assertIn("SE-0449", hits[0][1])

    def test_allows_nonisolated_member(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "struct Foo {\n    nonisolated func bar() {}\n}\n")
        self.assertEqual(hits, [])

    def test_rejects_bare_concurrent_allows_guarded(self):
        bad = self.mod.scan_text("Sources/Foo.swift", "@concurrent func work() async {}\n")
        self.assertEqual(len(bad), 1)
        good = self.mod.scan_text(
            "Sources/Foo.swift",
            "#if compiler(>=6.2)\n@concurrent func work() async {}\n#else\n@Sendable func work() async {}\n#endif\n",
        )
        self.assertEqual(good, [])

    def test_rejects_unboxed_tasklocal_uuid(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "@TaskLocal static var currentId: UUID?\n")
        self.assertEqual(len(hits), 1)
        ok = self.mod.scan_text("Sources/Foo.swift", "@TaskLocal static var currentId: TaskLocalReference<UUID>?\n")
        self.assertEqual(ok, [])


class TestNoTestSeamsLint(unittest.TestCase):
    def setUp(self):
        self.mod = load_module("lint_no_test_seams", "lint-no-test-seams.py")

    def test_rejects_for_testing_seam(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "func resetCacheForTesting() {}\n")
        self.assertEqual(len(hits), 1)

    def test_allows_normal_production_func(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "func resetCache() {}\n")
        self.assertEqual(hits, [])


class TestSwiftBlockingRuntimeLint(unittest.TestCase):
    def setUp(self):
        self.mod = load_module("lint_swift_blocking_runtime", "lint-swift-blocking-runtime.py")

    def test_rejects_thread_sleep(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "Thread.sleep(forTimeInterval: 0.1)\n")
        self.assertEqual(len(hits), 1)

    def test_allows_async_task_sleep_and_comments(self):
        hits = self.mod.scan_text("Sources/Foo.swift", "// Thread.sleep(forTimeInterval: 0.1)\ntry await Task.sleep(for: .milliseconds(10))\n")
        self.assertEqual(hits, [])


class TestCmuxliteHygieneLint(unittest.TestCase):
    def setUp(self):
        self.mod = load_module("lint_cmuxlite_hygiene", "lint-cmuxlite-hygiene.py")

    def test_rejects_manaflow_remote_daemon_url(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "Sources").mkdir()
            (repo / "Sources" / "Installer.swift").write_text(
                'let url = "https://github.com/manaflow-ai/cmux/releases/download/v0.1.0/cmuxd-remote"\n',
                encoding="utf-8",
            )
            errs = self.mod.check_repo(repo)
            self.assertEqual(len(errs), 1)

    def test_accepts_muxinzhe_remote_daemon_url(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "Sources").mkdir()
            (repo / "Sources" / "Installer.swift").write_text(
                'let url = "https://github.com/muxinzhe/cmux/releases/download/v0.1.0/cmuxd-remote"\n',
                encoding="utf-8",
            )
            errs = self.mod.check_repo(repo)
            self.assertEqual(errs, [])


if __name__ == "__main__":
    unittest.main()
