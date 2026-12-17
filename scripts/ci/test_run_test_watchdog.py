#!/usr/bin/env python3
"""Tests for the pseudo-terminal test runner and its silence watchdog."""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_test_watchdog as watchdog  # noqa: E402

HERE = Path(__file__).resolve().parent
RUNNER = HERE / "run_test_watchdog.py"


def run_runner(
    log: Path, sample: Path, limit: float, script: str
) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            sys.executable,
            str(RUNNER),
            "--log",
            str(log),
            "--sample",
            str(sample),
            "--silence-limit",
            str(limit),
            "--",
            sys.executable,
            "-c",
            script,
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )


class LineSplitterTests(unittest.TestCase):
    def test_carriage_returns_and_escapes_leave_a_plain_line(self) -> None:
        splitter = watchdog.LineSplitter()
        lines = splitter.feed(b"\x1b[2KTest Case '-[A b c]' started.\r\nnext\r\n")
        self.assertEqual(
            lines,
            [b"Test Case '-[A b c]' started.", b"next"],
        )

    def test_a_partial_line_waits_for_its_newline(self) -> None:
        splitter = watchdog.LineSplitter()
        self.assertEqual(splitter.feed(b"Test Case '-[A b "), [])
        self.assertEqual(
            splitter.feed(b"c]' passed (1.0 seconds).\r\n"),
            [b"Test Case '-[A b c]' passed (1.0 seconds)."],
        )

    def test_flush_returns_the_last_unterminated_line(self) -> None:
        splitter = watchdog.LineSplitter()
        self.assertEqual(splitter.feed(b"tail without a newline"), [])
        self.assertEqual(splitter.flush(), [b"tail without a newline"])
        self.assertEqual(splitter.flush(), [])

    def test_operating_system_commands_are_dropped(self) -> None:
        splitter = watchdog.LineSplitter()
        lines = splitter.feed(b"\x1b]0;title\x07report\r\n")
        self.assertEqual(lines, [b"report"])

    def test_a_hard_break_progress_line_keeps_its_text(self) -> None:
        splitter = watchdog.LineSplitter()
        lines = splitter.feed(b"progress 10%\rprogress 20%\r\n")
        self.assertEqual(lines, [b"progress 10%progress 20%"])


class RunTests(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.log = self.root / "test-1.log"
        self.sample = self.root / "test-1-main-thread-sample.log"

    def test_a_green_run_keeps_every_line_and_exits_zero(self) -> None:
        script = (
            "import sys\n"
            "print(\"Test Case '-[DotTests.ProbeTests testItPasses]' started.\")\n"
            "print(\"Test Case '-[DotTests.ProbeTests testItPasses]' passed (0.001 seconds).\")\n"
            "sys.exit(0)\n"
        )
        finished = run_runner(self.log, self.sample, 5.0, script)
        self.assertEqual(finished.returncode, 0, finished.stderr)
        self.assertEqual(
            self.log.read_text(encoding="utf-8").splitlines(),
            [
                "Test Case '-[DotTests.ProbeTests testItPasses]' started.",
                "Test Case '-[DotTests.ProbeTests testItPasses]' passed (0.001 seconds).",
            ],
        )
        self.assertFalse(self.sample.exists())
        self.assertNotIn("::error::", finished.stdout)

    def test_a_silent_run_names_the_last_started_case_and_exits_nonzero(self) -> None:
        script = (
            "import time\n"
            "print(\"Test Case '-[DotTests.ProbeTests testTheMainThreadBlocks]' started.\")\n"
            "time.sleep(120)\n"
        )
        finished = run_runner(self.log, self.sample, 1.0, script)
        self.assertNotEqual(finished.returncode, 0)
        self.assertIn(
            "::error::swift test printed nothing for 1.0 s (silence limit 1.0 s): "
            "DotTests.ProbeTests testTheMainThreadBlocks had been running for",
            finished.stdout,
        )
        self.assertEqual(
            self.log.read_text(encoding="utf-8").splitlines(),
            ["Test Case '-[DotTests.ProbeTests testTheMainThreadBlocks]' started."],
        )
        # sample(1) exists only on macOS; elsewhere the runner says so and still kills.
        self.assertTrue(
            self.sample.exists() or "no stack for xctest pid" in finished.stdout,
            finished.stdout,
        )

    def test_the_test_command_status_is_reported_the_way_a_shell_does(self) -> None:
        finished = run_runner(self.log, self.sample, 30.0, "import sys; sys.exit(3)")
        self.assertEqual(finished.returncode, 3)


if __name__ == "__main__":
    unittest.main()
