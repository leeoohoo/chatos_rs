# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Exercise the actual Cargo/Clippy policy on small, dependency-free crates."""

import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/check-non-test-unwrap-expect.py"
POLICY = runpy.run_path(str(SCRIPT))


class RustProductionPolicyTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="chatos rust policy ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.env = dict(os.environ, CARGO_NET_OFFLINE="true", CARGO_TARGET_DIR=str(self.root / "target"))
        self.script = self.root / "scripts" / SCRIPT.name
        self.script.parent.mkdir()
        self.baseline = self.script.with_name("non-test-unwrap-expect.json")
        self.baseline.write_text("{}")
        shutil.copyfile(SCRIPT, self.script)
        shutil.copyfile(ROOT / "rust-toolchain.toml", self.root / "rust-toolchain.toml")
        subprocess.run(["git", "init", "-q"], check=True, cwd=self.root)
        self.windows = self.root / POLICY["WINDOWS"]
        self.windows.mkdir(parents=True)
        (self.windows / "Cargo.lock").touch()

    def make_crate(self, source, entry="lib.rs", directory=None):
        workspace = directory or self.root
        (workspace / "src").mkdir()
        (workspace / "src" / entry).write_text(source, encoding="utf-8")
        (workspace / "Cargo.toml").write_text(
            '[package]\nname = "policy_fixture"\nversion = "0.1.0"\nedition = "2021"\n[workspace]\n'
        )
        subprocess.run(
            ["cargo", "generate-lockfile", "--offline"], cwd=workspace, env=self.env, check=True
        )

    def check(self, expected, *args):
        result = subprocess.run(
            [sys.executable, str(self.script), *args], cwd=self.root, env=self.env,
            capture_output=True, text=True,
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, expected, output)
        return output

    def test_test_code_comments_strings_and_unrelated_methods_are_ignored(self):
        self.make_crate('''
            #[cfg(test)] mod tests { fn bad(x: Option<i32>) { x.unwrap(); } }
            // unwrap() and expect()
            pub fn example() -> &'static str { r#"option.unwrap()"# }
            pub struct Parser;
            impl Parser { pub fn expect(&self) {} }
            pub fn parse(p: Parser) { p.expect(); }
        ''')
        (self.root / "tests").mkdir()
        (self.root / "tests/check.rs").write_text("fn test(x: Option<i32>) { x.unwrap(); }")
        for _ in range(2):
            self.assertIn("Rust files checked=1", self.check(0, "--scope", "portable"))

    def test_production_after_test_module_and_included_files_are_checked(self):
        self.make_crate('''
            #[cfg(test)] mod tests { fn ignored(x: Option<u8>) { x.unwrap(); } }
            #[cfg(not(test))]
            pub fn bad(x: Option<u8>) -> u8 { x
                .unwrap() }
            #[path = "latest_tests.rs"] mod production;
            include!("extra.rs");
        ''')
        (self.root / "src/latest_tests.rs").write_text(
            'pub fn bad(x: Result<u8, ()>) -> u8 { x.expect("production") }'
        )
        (self.root / "src/extra.rs").write_text('pub fn bad2(x: Option<u8>) -> u8 { x.unwrap() }')
        for _ in range(2):
            output = self.check(1, "--scope", "portable")
            self.assertIn("Rust files=3, calls=3", output)
            self.assertIn("src/lib.rs:", output)
            self.assertIn("src/latest_tests.rs:", output)
            self.assertIn("src/extra.rs:", output)

    def test_one_existing_call_cannot_hide_another_or_a_changed_receiver(self):
        self.make_crate("fn main() { let _ = f(Some(1)); }\nfn f(x: Option<u8>) -> u8 { x.unwrap() }", "main.rs")
        self.baseline.write_text(json.dumps({"src/main.rs": ["clippy::unwrap_used x.unwrap()"]}))
        self.assertIn("existing unwrap/expect calls=1", self.check(0, "--scope", "portable"))
        self.assertIn("rejected=1", self.check(1, "--scope", "portable", "--strict"))
        main = self.root / "src/main.rs"
        main.write_text(main.read_text() + "\nfn g(x: Option<u8>) -> u8 { x.unwrap() }\n")
        self.assertIn("rejected=1", self.check(1, "--scope", "portable"))
        main.write_text(main.read_text().replace("x:", "y:").replace("x.unwrap()", "y.unwrap()"))
        self.assertIn("rejected=2", self.check(1, "--scope", "portable"))

    def test_removing_an_existing_call_requires_retiring_its_exception(self):
        self.make_crate("pub fn f(x: Option<u8>) -> u8 { x.unwrap_or(0) }")
        self.baseline.write_text(json.dumps({"src/lib.rs": ["clippy::unwrap_used x.unwrap()"]}))
        self.assertIn("unused baseline entries=1", self.check(1, "--scope", "portable"))
        self.baseline.write_text("{}")
        self.check(0, "--scope", "portable")

    def test_multiple_binaries_count_each_source_location_once(self):
        self.make_crate('include!("common.rs"); fn main() {}', "main.rs")
        (self.root / "src/common.rs").write_text("fn f(x: Option<u8>) -> u8 { x.unwrap() }")
        (self.root / "src/bin").mkdir()
        (self.root / "src/bin/second.rs").write_text('include!("../common.rs"); fn main() {}')
        output = self.check(1, "--scope", "portable")
        self.assertIn("production targets=2, Rust files=3, calls=1", output)

    def test_windows_job_covers_its_own_workspace(self):
        self.make_crate("fn main() {}", "main.rs")
        self.make_crate("pub fn f(x: Option<u8>) -> u8 { x.unwrap() }", directory=self.windows)
        self.check(0, "--scope", "portable")
        for args in (("--scope", "windows"), ()):
            self.assertIn("clients/windows-react/src-tauri/src/lib.rs:", self.check(1, *args))

    def test_empty_and_missing_workspaces_fail(self):
        self.assertIn("Missing root", self.check(2))
        (self.root / "Cargo.lock").touch()
        self.assertIn("Cargo.toml", self.check(2, "--scope", "portable"))
        (self.root / "Cargo.toml").write_text('[workspace]\nmembers = []\nresolver = "2"\n')
        self.assertIn("No production Rust targets", self.check(2, "--scope", "portable"))

    def test_compiler_errors_cannot_pass(self):
        self.make_crate("pub fn fail() { missing_function(); }")
        output = self.check(2, "--scope", "portable")
        self.assertIn("missing_function", output)
        self.assertIn("Clippy failed", output)

    def test_success_without_artifacts_or_dep_info_fails(self):
        with self.assertRaisesRegex(ValueError, "Incomplete Clippy coverage"):
            POLICY["read_results"](self.root, self.root, {("pkg", "bin", ("bin",))},
                                   '{"reason":"build-finished","success":true}')
        with self.assertRaisesRegex(ValueError, "Missing Rust source coverage"):
            POLICY["compiled_sources"](self.root, {"target": {"src_path": "lib.rs"}, "filenames": []})


if __name__ == "__main__":
    unittest.main()
