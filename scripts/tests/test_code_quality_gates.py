# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

from __future__ import annotations

import sys
import unittest
from pathlib import Path


SCRIPTS_DIR = Path(__file__).resolve().parents[1]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from check_new_code_clones import build_source_sequence, find_clone_violations
from check_source_size_policy import evaluate_source_sizes
from code_quality_common import (
    is_owned_source,
    is_production_source,
    parse_unified_diff_added_lines,
)


class CodeQualityCommonTests(unittest.TestCase):
    def test_production_scope_excludes_test_and_generated_files(self) -> None:
        self.assertTrue(is_production_source("service/src/api.rs"))
        self.assertTrue(is_production_source("frontend/src/App.tsx"))
        self.assertTrue(is_production_source("clients/windows-react/src/App.tsx"))
        self.assertTrue(is_production_source("clients/windows-react/src-tauri/src/main.rs"))
        self.assertTrue(is_production_source("clients/macos/Sources/AppView.swift"))
        self.assertFalse(is_production_source("service/src/api/tests.rs"))
        self.assertFalse(is_production_source("frontend/src/App.test.tsx"))
        self.assertFalse(is_production_source("clients/windows-react/tests/app.test.tsx"))
        self.assertFalse(is_production_source("clients/windows-react/node_modules/library/index.js"))
        self.assertFalse(is_production_source("clients/windows-react/dist/index.js"))
        self.assertFalse(is_production_source("clients/macos/.build/AppView.swift"))
        self.assertFalse(is_production_source("service/tests/integration.rs"))
        self.assertFalse(is_production_source("frontend/dist/index.js"))
        self.assertFalse(is_production_source("frontend/src/icons.generated.ts"))
        self.assertFalse(is_production_source("frontend/src/schema.GENERATED.tsx"))

    def test_owned_scope_includes_tests_but_excludes_generated_and_external_files(self) -> None:
        self.assertTrue(is_owned_source("service/src/api/tests.rs"))
        self.assertTrue(is_owned_source("clients/macos/Tests/AppTests.swift"))
        self.assertTrue(is_owned_source("plugins/studio/test/schema.test.mjs"))
        self.assertFalse(is_owned_source("frontend/src/schema.generated.ts"))
        self.assertFalse(is_owned_source("frontend/node_modules/library/index.js"))
        self.assertFalse(is_owned_source("service/fixtures/large_fixture.rs"))

    def test_unified_diff_parser_tracks_only_added_head_lines(self) -> None:
        diff = """diff --git a/src/app.rs b/src/app.rs
--- a/src/app.rs
+++ b/src/app.rs
@@ -2,0 +3,2 @@
+first
+second
@@ -8,1 +10,0 @@
-removed
"""
        self.assertEqual(parse_unified_diff_added_lines(diff), {"src/app.rs": {3, 4}})


class SourceSizePolicyTests(unittest.TestCase):
    def test_only_new_files_above_500_warn(self) -> None:
        warnings, errors = evaluate_source_sizes(
            {"a": 500, "b": 501, "existing": 799}, warning_paths={"a", "b"},
        )
        self.assertEqual(warnings, ["b: 501 lines (warning threshold 500)"])
        self.assertEqual(errors, [])

    def test_hard_limit_also_applies_to_unchanged_files(self) -> None:
        warnings, errors = evaluate_source_sizes(
            {"old": 800, "new": 801, "small": 799}, warning_paths={"new"},
        )
        self.assertEqual(warnings, [])
        self.assertEqual(errors, [
            "new: 801 lines reaches hard limit 800",
            "old: 800 lines reaches hard limit 800",
        ])

    def test_ties_are_reported_in_path_order(self) -> None:
        _, errors = evaluate_source_sizes({"b": 800, "a": 800})
        self.assertEqual([error.split(":")[0] for error in errors], ["a", "b"])


class NewClonePolicyTests(unittest.TestCase):
    def test_finds_clone_only_when_duplicate_touches_added_lines(self) -> None:
        block = [f"let value_{index} = source_{index};" for index in range(30)]
        sequences = {
            "existing.rs": build_source_sequence("existing.rs", block),
            "new.rs": build_source_sequence("new.rs", block),
        }
        violations = find_clone_violations(
            sequences,
            {"new.rs": set(range(1, 31))},
            minimum_lines=25,
        )
        self.assertEqual(len(violations), 1)
        self.assertEqual(violations[0].significant_lines, 30)
        self.assertEqual(
            find_clone_violations(sequences, {}, minimum_lines=25),
            [],
        )


if __name__ == "__main__":
    unittest.main()
