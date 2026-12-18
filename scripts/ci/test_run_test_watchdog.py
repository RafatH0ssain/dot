#!/usr/bin/env python3
"""Tests for the pseudo-terminal test runner and its silence watchdog."""

from __future__ import annotations

import io
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_test_watchdog as watchdog  # noqa: E402

HERE = Path(__file__).resolve().parent
RUNNER = HERE / "run_test_watchdog.py"
PROGRAM = os.path.basename(sys.executable)


def runner_command(
    log: Path, sample: Path, limit: float, script: str, arguments: list[str] | None = None
) -> list[str]:
    return [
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
        *(arguments or []),
    ]


def run_runner(
    log: Path,
    sample: Path,
    limit: float,
    script: str,
    arguments: list[str] | None = None,
    environment: dict[str, str] | None = None,
    timeout: float = 120,
) -> subprocess.CompletedProcess:
    return subprocess.run(
        runner_command(log, sample, limit, script, arguments),
        capture_output=True,
        text=True,
        timeout=timeout,
        env=environment,
    )


def wait_for_file(path: Path, seconds: float = 10.0) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if path.exists() and path.read_text().strip():
            return True
        time.sleep(0.05)
    return False


def wait_for_exit(pid: int, seconds: float = 5.0) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


def kill_pid_file(path: Path) -> None:
    """SIGKILL the pid written in path, for cleaning up after a failed test."""
    try:
        pid = int(path.read_text().strip())
    except (OSError, ValueError):
        return
    try:
        os.kill(pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


class SignalTests(unittest.TestCase):
    def test_an_already_reaped_child_is_not_signalled(self) -> None:
        # Our parent is not our child, so waitpid reports nothing left to
        # signal: killing that pid could hit another process that reused it.
        parent = os.getppid()
        watchdog.kill_test_process(parent)
        os.kill(parent, 0)

    def test_a_live_child_is_killed(self) -> None:
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])

        def stop_child() -> None:
            if child.poll() is None:
                child.kill()
            child.wait()

        self.addCleanup(stop_child)
        watchdog.kill_test_process(child.pid)
        self.assertEqual(child.wait(timeout=5), -signal.SIGKILL)


class DrainTests(unittest.TestCase):
    def test_the_drain_ends_at_the_cap_or_when_the_output_closes(self) -> None:
        cap = watchdog.DRAIN_SECONDS
        self.assertTrue(watchdog.drain_finished(100.0, 100.0, True))
        self.assertFalse(watchdog.drain_finished(100.0, 100.0 + cap - 0.1, False))
        self.assertTrue(watchdog.drain_finished(100.0, 100.0 + cap, False))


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

    def test_backspaces_are_dropped(self) -> None:
        self.assertEqual(watchdog.clean(b"progress\x08\x08\x08 50%"), b"progress 50%")

    def test_a_progress_fragment_before_a_case_line_keeps_the_case(self) -> None:
        splitter = watchdog.LineSplitter()
        lines = splitter.feed(b"progress 10%\rTest Case '-[X y]' started.\r\n")
        self.assertEqual(len(lines), 1)
        self.assertRegex(lines[0], rb"Test Case '-\[X y\]' started\.")

    def test_a_twenty_megabyte_line_arrives_in_linear_time(self) -> None:
        splitter = watchdog.LineSplitter()
        chunk = b"x" * 4096
        started = time.monotonic()
        for _ in range(5120):
            self.assertEqual(splitter.feed(chunk), [])
        lines = splitter.flush()
        elapsed = time.monotonic() - started
        self.assertEqual(len(lines), 1)
        self.assertEqual(len(lines[0]), 5120 * 4096)
        self.assertLess(elapsed, 2.0, f"one 20 MB line took {elapsed:.1f} s")


class OutputCloseTests(unittest.TestCase):
    def test_the_pty_master_stays_open_while_the_child_lives(self) -> None:
        # Closing the master hangs up the slave, and on Linux pty_close calls
        # tty_vhangup, which sends SIGHUP to the session leader: a runner that
        # closed the master after EOF would kill the live child it is about to
        # report. macOS does not signal the child, so this watches the close.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script = (
                "import os, time\n"
                "print(\"Test Case '-[DotTests.ProbeTests testClosesItsOutput]' started.\","
                "      flush=True)\n"
                "os.close(0)\n"
                "os.close(1)\n"
                "os.close(2)\n"
                "time.sleep(20)\n"
            )
            masters: list[int] = []
            closes: list[int] = []
            original_spawn = watchdog.spawn
            original_close = os.close

            def recording_spawn(command: list[str]) -> tuple[int, int]:
                pid, master = original_spawn(command)
                masters.append(master)
                return pid, master

            def recording_close(fd: int) -> None:
                closes.append(fd)
                original_close(fd)

            class Capture:
                def __init__(self) -> None:
                    self.buffer = io.BytesIO()

            capture = Capture()
            handlers = {
                signum: signal.getsignal(signum)
                for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
            }
            stdout = sys.stdout
            sys.stdout = capture  # type: ignore[assignment]
            try:
                with mock.patch.object(watchdog, "spawn", recording_spawn), mock.patch.object(
                    os, "close", recording_close
                ), mock.patch.object(
                    watchdog, "sample_report", lambda pid: ("", "stubbed")
                ):
                    code = watchdog.run(
                        command=[sys.executable, "-c", script],
                        log_path=root / "test-1.log",
                        sample_path=root / "test-1-main-thread-sample.log",
                        limit=1.0,
                    )
            finally:
                sys.stdout = stdout
                for signum, handler in handlers.items():
                    signal.signal(signum, handler)
            self.assertNotEqual(code, 0)
            self.assertIn(
                "::error::swift test printed nothing for 1.0 s",
                capture.buffer.getvalue().decode("utf-8", "replace"),
            )
            self.assertEqual(len(masters), 1)
            self.assertNotIn(masters[0], closes)
            if masters[0] not in closes:
                original_close(masters[0])


class DescendantsTests(unittest.TestCase):
    def test_descendants_is_empty_when_ps_cannot_run(self) -> None:
        with tempfile.TemporaryDirectory() as empty:
            with mock.patch.dict(os.environ, {"PATH": empty}):
                self.assertEqual(watchdog.descendants(os.getpid()), [])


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
        # The message names the program that was sampled, which here is the
        # test command itself rather than an xctest runner.
        self.assertIn(f"Sampling {PROGRAM} pid ", finished.stdout)
        self.assertEqual(
            self.log.read_text(encoding="utf-8").splitlines(),
            ["Test Case '-[DotTests.ProbeTests testTheMainThreadBlocks]' started."],
        )
        # sample(1) exists only on macOS; elsewhere the runner says so and still kills.
        self.assertTrue(
            self.sample.exists() or "no stack for " in finished.stdout,
            finished.stdout,
        )

    def test_a_hang_is_still_reported_when_ps_is_missing(self) -> None:
        script = (
            "import time\n"
            "print(\"Test Case '-[DotTests.ProbeTests testWithoutPS]' started.\")\n"
            "time.sleep(120)\n"
        )
        empty = self.root / "empty-bin"
        empty.mkdir()
        environment = dict(os.environ, PATH=str(empty))
        finished = run_runner(
            self.log, self.sample, 1.0, script, environment=environment, timeout=60
        )
        self.assertNotEqual(finished.returncode, 0)
        self.assertIn(
            "::error::swift test printed nothing for 1.0 s (silence limit 1.0 s): "
            "DotTests.ProbeTests testWithoutPS had been running for",
            finished.stdout,
        )

    def test_a_child_that_closes_its_output_is_still_reported_and_killed(self) -> None:
        script = (
            "import os, time\n"
            "print(\"Test Case '-[DotTests.ProbeTests testClosesItsOutput]' started.\","
            "      flush=True)\n"
            "os.close(0)\n"
            "os.close(1)\n"
            "os.close(2)\n"
            "time.sleep(20)\n"
        )
        finished = run_runner(self.log, self.sample, 1.5, script, timeout=15)
        self.assertNotEqual(finished.returncode, 0)
        self.assertIn(
            "::error::swift test printed nothing for 1.5 s (silence limit 1.5 s): "
            "DotTests.ProbeTests testClosesItsOutput had been running for",
            finished.stdout,
        )
        self.assertEqual(
            self.log.read_text(encoding="utf-8").splitlines(),
            ["Test Case '-[DotTests.ProbeTests testClosesItsOutput]' started."],
        )

    def test_a_progress_fragment_before_a_case_line_still_names_the_case(self) -> None:
        script = (
            "import time\n"
            "case = \"Test Case '-[DotTests.ProbeTests testAfterProgress]' started.\"\n"
            "print(\"progress 10%\\r\" + case, flush=True)\n"
            "time.sleep(120)\n"
        )
        finished = run_runner(self.log, self.sample, 1.0, script)
        self.assertNotEqual(finished.returncode, 0)
        self.assertIn(
            "DotTests.ProbeTests testAfterProgress had been running for",
            finished.stdout,
        )

    def test_the_test_command_status_is_reported_the_way_a_shell_does(self) -> None:
        finished = run_runner(self.log, self.sample, 30.0, "import sys; sys.exit(3)")
        self.assertEqual(finished.returncode, 3)

    def test_a_signalled_test_process_reports_128_plus_the_signal(self) -> None:
        script = "import os, signal\nos.kill(os.getpid(), signal.SIGKILL)\n"
        finished = run_runner(self.log, self.sample, 30.0, script)
        self.assertEqual(finished.returncode, 128 + signal.SIGKILL)

    def test_sigterm_is_forwarded_to_the_test_process(self) -> None:
        pid_file = self.root / "test.pid"
        script = (
            "import os, sys, time\n"
            "with open(sys.argv[1], 'w') as handle:\n"
            "    handle.write(str(os.getpid()))\n"
            "time.sleep(120)\n"
        )
        runner = subprocess.Popen(
            runner_command(self.log, self.sample, 30.0, script, [str(pid_file)]),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        def stop_runner() -> None:
            if runner.poll() is None:
                runner.kill()
            runner.wait()
            kill_pid_file(pid_file)

        self.addCleanup(stop_runner)
        self.assertTrue(wait_for_file(pid_file), "the test process never started")
        child = int(pid_file.read_text())
        runner.send_signal(signal.SIGTERM)
        self.assertEqual(runner.wait(timeout=10), 128 + signal.SIGTERM)
        self.assertTrue(wait_for_exit(child), f"the test process {child} outlived the runner")

    def test_a_descendant_that_floods_the_output_does_not_hold_the_runner(self) -> None:
        # macOS revokes the pty when the session leader exits, which ends the
        # drain on its own; on Linux the descendant keeps the pty open, so the
        # drain cap is what stops the runner.
        flood = self.root / "flood.py"
        flood.write_text(
            "import sys, time\n"
            "while True:\n"
            "    sys.stdout.write('flood ' * 20 + '\\n')\n"
            "    sys.stdout.flush()\n"
            "    time.sleep(0.01)\n",
            encoding="utf-8",
        )
        pid_file = self.root / "flood.pid"
        script = (
            "import subprocess, sys, time\n"
            "print(\"Test Case '-[DotTests.ProbeTests testExits]' passed (0.001 seconds).\","
            "      flush=True)\n"
            "flood = subprocess.Popen([sys.executable, sys.argv[1]])\n"
            "with open(sys.argv[2], 'w') as handle:\n"
            "    handle.write(str(flood.pid))\n"
            "time.sleep(0.2)\n"
        )
        self.addCleanup(kill_pid_file, pid_file)
        started = time.monotonic()
        finished = run_runner(
            self.log,
            self.sample,
            30.0,
            script,
            arguments=[str(flood), str(pid_file)],
            timeout=20,
        )
        elapsed = time.monotonic() - started
        self.assertEqual(finished.returncode, 0, finished.stderr)
        self.assertLess(elapsed, watchdog.DRAIN_SECONDS + 4)
        self.assertIn(
            "Test Case '-[DotTests.ProbeTests testExits]' passed (0.001 seconds).",
            self.log.read_text(encoding="utf-8"),
        )

    def test_a_test_process_that_outlives_the_kill_has_its_tree_killed(self) -> None:
        sleep = shutil.which("sleep")
        self.assertIsNotNone(sleep)
        bundle = self.root / "bin"
        bundle.mkdir()
        xctest = bundle / "xctest"
        os.symlink(sleep, xctest)
        pid_file = self.root / "test.pid"
        script = (
            "import os, subprocess, sys, time\n"
            "with open(sys.argv[2], 'w') as handle:\n"
            "    handle.write(str(os.getpid()))\n"
            "print(\"Test Case '-[DotTests.ProbeTests testOutlivesTheKill]' started.\","
            "      flush=True)\n"
            "subprocess.Popen([sys.argv[1], '60'])\n"
            "time.sleep(120)\n"
        )
        finished = run_runner(
            self.log,
            self.sample,
            1.0,
            script,
            arguments=[str(xctest), str(pid_file)],
            timeout=60,
        )
        self.assertEqual(finished.returncode, watchdog.KILLED_FOR_SILENCE_STATUS)
        self.assertIn("Sampling xctest pid ", finished.stdout)
        self.assertIn("killed the process tree", finished.stdout)
        child = int(pid_file.read_text())
        self.assertTrue(wait_for_exit(child), f"the test process {child} outlived the runner")


if __name__ == "__main__":
    unittest.main()
