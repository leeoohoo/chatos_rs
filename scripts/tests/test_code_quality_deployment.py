"""Exercise the remote Bash program in a throwaway directory without SSH."""

from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]
PROGRAM = [
    SCRIPTS / f"deploy-production-{part}.sh"
    for part in ("operations", "release", "launch")
]


class DeploymentProgramTests(unittest.TestCase):
    def test_assembled_remote_program_parses(self):
        source = "".join(path.read_text() for path in PROGRAM)
        subprocess.run(["bash", "-n"], input=source, text=True, check=True)

    def test_background_job_forwards_scope_and_rolls_back_on_failure_or_term(self):
        # Exercise the exported functions in a new process just as the launcher
        # does. Fail at the first tool check, before any service command can run.
        bootstrap = r"""
            source "$1"
            source "$2"
            shift 2
            export -f run_deployment
            exec bash -c '
                command() {
                    if [[ "$MODE" == signal ]]; then kill -TERM "$$"; fi
                    return 1
                }
                CHATOS_DEPLOY_JOB_PID=fixture
                run_deployment "$@"
            ' bash "$@"
        """
        for mode, services, expected, code in (
            ("failure", "__CHATOS_ALL_SERVICES__", "all", 1),
            ("signal", "gateway-config", "gateway-config", 143),
        ):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                pid = root / "deploy.pid"
                pid.write_text("fixture\n")
                result = subprocess.run(
                    [
                        "bash", "-c", bootstrap, "fixture", *PROGRAM[:2],
                        "abc123", "fixture-tag", "fixture-branch", root / "absent",
                        root, services,
                    ],
                    cwd=root,
                    env={"PATH": "/usr/bin:/bin", "MODE": mode},
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(result.returncode, code, result.stderr)
                status = dict(
                    line.split("=", 1)
                    for line in (root / "deploy-status").read_text().splitlines()
                )
                self.assertEqual(status["status"], "failed")
                self.assertEqual(status["stage"], "rollback")
                self.assertEqual(status["release"], "fixture-tag")
                self.assertEqual(status["commit"], "abc123")
                self.assertEqual(status["services"], expected)
                self.assertFalse(pid.exists())
