#!/usr/bin/env python3
"""Run the test command on a pseudo-terminal and fail fast when it goes quiet.

`swift test` writes through stdio, so on a pipe, which is what the CI log is,
its output and the xctest output it forwards arrive in 16 KiB blocks. A run
that hangs therefore leaves the log's last started case several dozen tests
behind the one that hung. A pseudo-terminal makes stdout line buffered, so
every case line reaches the log as it prints.

The runner also watches that stream. When nothing has printed for the silence
limit it names the last started case, samples the xctest process so the log
carries the stack of its main thread, saves the full report beside the test
log, and kills the run so the step fails long before the job timeout.

Exit status is the test command's own, or 128 plus the signal that ended it,
the same as a shell reports through PIPESTATUS, except that a run killed for
silence always exits non-zero.
"""

from __future__ import annotations

import argparse
import fcntl
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import time
from datetime import datetime, timezone
from pathlib import Path

# 480 s, from three measurements taken on 2026-12-17:
# - the green CI Test & Build job 49988595184 never left more than 157 s
#   between two lines of its block-buffered log;
# - its slowest single case, DotTests.SettingsToggleClickTests
#   testEverySwitchOnEveryPageAcrossVariants, took 84 s;
# - a local full run through this runner, 7867 lines over 661 s, never left
#   more than 37 s between two lines.
# Line buffered output turns the CI gaps into single case times, so the limit
# clears the slowest case with room for a slower runner, and a hang is caught
# more than 30 minutes before the job's 45 minute timeout.
SILENCE_LIMIT_SECONDS = 480.0
SAMPLE_SECONDS = 5
KILL_GRACE_SECONDS = 10.0
KILLED_FOR_SILENCE_STATUS = 124
FULL_REPORT_LINES = 250
# After the test process exits, whatever it left in the pty is still read. A
# real tail (Swift Testing's summary lines) arrives within milliseconds; a
# descendant that inherited the pty and keeps printing is cut off after this.
DRAIN_SECONDS = 5.0

ESCAPE_RE = re.compile(
    rb"""
    \x1b
    (?:
        \[[0-?]*[ -/]*[@-~]              # control sequence ending in a letter
      | \][^\x07\x1b]*(?:\x07|\x1b\\)    # operating system command
      | [@-Z\\-_]                        # two byte escape
    )
    """,
    re.VERBOSE,
)
STARTED_RE = re.compile(rb"Test Case '-\[(?P<identifier>[^\]]+)\]' started\b")
THREAD_LINE_RE = re.compile(r"^\s+\d+\s+Thread_")
CALL_GRAPH_END_RE = re.compile(
    r"^(?:Total number in stack|Sort by top of stack|Binary Images:)"
)


def clean(line: bytes) -> bytes:
    """Drop terminal escapes, carriage returns and backspaces from a line."""
    return ESCAPE_RE.sub(b"", line).replace(b"\r", b"").replace(b"\b", b"")


class LineSplitter:
    """Cut the pty byte stream into lines the way a file reader would see them."""

    def __init__(self) -> None:
        self.parts: list[bytes] = []

    def feed(self, chunk: bytes) -> list[bytes]:
        lines: list[bytes] = []
        start = 0
        while True:
            index = chunk.find(b"\n", start)
            if index < 0:
                break
            self.parts.append(chunk[start:index])
            lines.append(clean(b"".join(self.parts)))
            self.parts = []
            start = index + 1
        if start < len(chunk):
            # A partial line is held as a list of pieces, so a long line that
            # arrives in many reads costs one copy per read, not one per byte.
            self.parts.append(chunk[start:])
        return lines

    def flush(self) -> list[bytes]:
        if not self.parts:
            return []
        rest = clean(b"".join(self.parts))
        self.parts = []
        return [rest]


def say(text: str) -> None:
    """Write one line of this runner's own output, for the CI step log."""
    try:
        sys.stdout.buffer.write(text.encode("utf-8", "replace") + b"\n")
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        pass


def spawn(command: list[str]) -> tuple[int, int]:
    """Start the command with a pseudo-terminal as its stdin, stdout, stderr."""
    environment = dict(os.environ)
    # A plain terminal keeps SwiftPM's progress animation, and its escape
    # sequences, out of the log.
    environment["TERM"] = "dumb"
    pid, master = pty.fork()
    if pid == 0:
        try:
            os.execvpe(command[0], command, environment)
        finally:
            os._exit(127)
    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    return pid, master


def process_table() -> dict[int, tuple[int, str]]:
    """pid to (parent pid, command) for every live process, or {} without ps."""
    try:
        listing = subprocess.run(
            ["ps", "-ax", "-o", "pid=,ppid=,command="],
            capture_output=True,
            text=True,
        )
    except OSError:
        return {}
    if listing.returncode != 0:
        return {}
    table: dict[int, tuple[int, str]] = {}
    for row in listing.stdout.splitlines():
        parts = row.split(None, 2)
        if len(parts) != 3:
            continue
        try:
            child, parent = int(parts[0]), int(parts[1])
        except ValueError:
            continue
        table[child] = (parent, parts[2])
    return table


def descendants(
    pid: int, table: dict[int, tuple[int, str]] | None = None
) -> list[tuple[int, str]]:
    """Every live descendant of pid, parents before children."""
    if table is None:
        table = process_table()
    children: dict[int, list[tuple[int, str]]] = {}
    for child, (parent, command) in table.items():
        children.setdefault(parent, []).append((child, command))
    found: list[tuple[int, str]] = []
    queue = [pid]
    while queue:
        for child, command in children.get(queue.pop(0), []):
            found.append((child, command))
            queue.append(child)
    return found


def program_name(command: str) -> str:
    tokens = command.split()
    return os.path.basename(tokens[0]) if tokens else "process"


def find_target(pid: int, command: list[str]) -> tuple[int, str]:
    """The xctest runner under pid, or pid itself, and the name to report."""
    table = process_table()
    target = pid
    name = os.path.basename(command[0])
    if pid in table:
        name = program_name(table[pid][1])
    for child, child_command in descendants(pid, table):
        if program_name(child_command) == "xctest":
            target = child
            name = program_name(child_command)
    return target, name


def kill_tree(pid: int) -> None:
    """SIGKILL pid and its descendants, children first."""
    for child, _ in reversed(descendants(pid)):
        try:
            os.kill(child, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    try:
        os.kill(pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def kill_test_process(pid: int) -> None:
    """SIGKILL the test process and its descendants unless it is already gone.

    Only the signal handler calls this. waitpid tells whether the pid is still
    our unreaped child, so a child that was reaped before the signal arrived
    is never signalled again, when its pid may belong to another process.
    """
    try:
        reaped, _ = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError:
        return
    if reaped == pid:
        return
    kill_tree(pid)


def sample_report(pid: int) -> tuple[str, str]:
    """Return sample(1)'s report for pid, or a note saying why it is missing."""
    try:
        finished = subprocess.run(
            ["sample", str(pid), str(SAMPLE_SECONDS)],
            capture_output=True,
            text=True,
            timeout=SAMPLE_SECONDS + 60,
        )
    except FileNotFoundError:
        return "", "sample(1) is not installed on this machine"
    except subprocess.TimeoutExpired:
        return "", f"sample(1) did not finish within {SAMPLE_SECONDS + 60} s"
    if finished.returncode != 0 or not finished.stdout.strip():
        detail = finished.stderr.strip() or f"exit status {finished.returncode}"
        return "", f"sample(1) failed for pid {pid}: {detail}"
    return finished.stdout, ""


def excerpt(report: str) -> str:
    """The whole report when it is short, else the header and the main thread."""
    lines = report.splitlines()
    if len(lines) <= FULL_REPORT_LINES:
        return report.rstrip("\n")
    start = next(
        (index for index, line in enumerate(lines) if line.strip() == "Call graph:"),
        None,
    )
    if start is None:
        return "\n".join(lines[:FULL_REPORT_LINES])
    end = len(lines)
    for index in range(start + 2, len(lines)):
        line = lines[index]
        if THREAD_LINE_RE.match(line) or CALL_GRAPH_END_RE.match(line):
            end = index
            break
    kept = lines[:end]
    return (
        "\n".join(kept)
        + "\n(remaining threads are in the sample file; "
        + f"the full report is {len(lines)} lines)"
    )


def stamp(seconds: float) -> str:
    return f"{seconds:.0f} s" if seconds >= 10 else f"{seconds:.1f} s"


def exited(status: int) -> int:
    """The status a shell reports for a wait status: 128 plus the signal."""
    code = os.waitstatus_to_exitcode(status)
    return code if code >= 0 else 128 - code


def drain_finished(exited_at: float, now: float, output_closed: bool) -> bool:
    """Whether reading what is left of the output is over.

    The run is done when the pty has closed, or when the child has been gone
    for the drain cap, which bounds a descendant that inherited the pty and
    keeps printing after the test process exited.
    """
    return output_closed or now - exited_at >= DRAIN_SECONDS


def report_hang(
    pid: int,
    command: list[str],
    limit: float,
    silent_for: float,
    last_case: tuple[str, float] | None,
    started: float,
    sample_path: Path,
) -> int:
    """Name the hung case, sample the test process, and kill it."""
    target, name = find_target(pid, command)
    if last_case is None:
        last = "no test case had started"
    else:
        identifier, case_started = last_case
        last = (
            f"{identifier} had been running for "
            f"{stamp(time.monotonic() - case_started)} with no result"
        )
    say(
        f"::error::swift test printed nothing for {stamp(silent_for)} "
        f"(silence limit {stamp(limit)}): {last}. "
        f"Sampling {name} pid {target} for {SAMPLE_SECONDS} s, then killing it; "
        f"the full report is saved to {sample_path}."
    )
    report, note = sample_report(target)
    taken = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    header = [
        f"# sample of {name} pid {target}, taken {taken} "
        f"after {stamp(silent_for)} without output",
        f"# last test case started: {'none' if last_case is None else last_case[0]}",
        f"# command: {' '.join(command)}",
    ]
    if report:
        sample_path.parent.mkdir(parents=True, exist_ok=True)
        sample_path.write_text(
            "\n".join(header) + "\n" + report, encoding="utf-8", errors="replace"
        )
        say(f"--- sample of {name} pid {target} for {SAMPLE_SECONDS} s, {taken} ---")
        say(excerpt(report))
        say("--- end of sample ---")
    else:
        say(f"::error::no stack for {name} pid {target}: {note}")
    try:
        os.kill(target, signal.SIGKILL)
    except (ProcessLookupError, PermissionError) as error:
        say(f"could not kill {name} pid {target}: {error}")
    deadline = time.monotonic() + KILL_GRACE_SECONDS
    while time.monotonic() < deadline:
        reaped, status = os.waitpid(pid, os.WNOHANG)
        if reaped == pid:
            code = exited(status)
            break
        time.sleep(0.2)
    else:
        kill_tree(pid)
        say(
            f"swift test did not exit within {stamp(KILL_GRACE_SECONDS)} of "
            f"{name} pid {target} being killed; killed the process tree"
        )
        code = 0
    say(
        f"swift test exited with status {code} after "
        f"{stamp(time.monotonic() - started)} of run time"
    )
    return code if code != 0 else KILLED_FOR_SILENCE_STATUS


def run(
    command: list[str],
    log_path: Path,
    sample_path: Path,
    limit: float,
) -> int:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    pid, master = spawn(command)

    def forward(signum: int, _frame: object) -> None:
        kill_test_process(pid)
        os._exit(128 + signum)

    for handled in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(handled, forward)

    started = time.monotonic()
    last_output = started
    last_case: tuple[str, float] | None = None
    splitter = LineSplitter()
    status: int | None = None
    exited_at = started
    output_closed = False
    with open(log_path, "wb") as log:
        while True:
            if status is None:
                reaped, child_status = os.waitpid(pid, os.WNOHANG)
                if reaped == pid:
                    status = child_status
                    exited_at = time.monotonic()
            if status is not None:
                if drain_finished(exited_at, time.monotonic(), output_closed):
                    break
                wait = 0.2
            else:
                silent_for = time.monotonic() - last_output
                if silent_for >= limit:
                    return report_hang(
                        pid=pid,
                        command=command,
                        limit=limit,
                        silent_for=silent_for,
                        last_case=last_case,
                        started=started,
                        sample_path=sample_path,
                    )
                wait = min(1.0, limit - silent_for)
            if output_closed:
                # The test process closed its output and is still running: keep
                # polling it against the silence deadline instead of waiting on
                # it without a bound.
                time.sleep(min(wait, 0.2))
                continue
            ready, _, _ = select.select([master], [], [], wait)
            if not ready:
                if status is not None:
                    break
                continue
            try:
                chunk = os.read(master, 65536)
            except OSError:
                chunk = b""
            if not chunk:
                # The output is over, but the master stays open: closing it
                # hangs up the slave, and on Linux pty_close calls
                # tty_vhangup, which sends SIGHUP to the session leader. That
                # would kill the live, silent child this runner is about to
                # report and sample. The descriptor is released when the
                # runner exits.
                output_closed = True
                continue
            now = time.monotonic()
            last_output = now
            for line in splitter.feed(chunk):
                matches = list(STARTED_RE.finditer(line))
                if matches:
                    identifier = matches[-1].group("identifier").decode(
                        "utf-8", "replace"
                    )
                    last_case = (identifier, now)
                log.write(line + b"\n")
                log.flush()
                try:
                    sys.stdout.buffer.write(line + b"\n")
                    sys.stdout.buffer.flush()
                except BrokenPipeError:
                    pass
        for line in splitter.flush():
            log.write(line + b"\n")
            log.flush()
            say(line.decode("utf-8", "replace"))
    # Both ways out of the loop above reaped the child first.
    assert status is not None
    return exited(status)


def parse(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--sample", type=Path, default=None)
    parser.add_argument("--silence-limit", type=float, default=None)
    if "--" not in argv:
        parser.error("expected -- before the test command")
    split = argv.index("--")
    options = parser.parse_args(argv[:split])
    command = argv[split + 1 :]
    if not command:
        parser.error("expected a command after --")
    options.command = command
    if options.sample is None:
        options.sample = options.log.with_name(
            f"{options.log.stem}-main-thread-sample.log"
        )
    if options.silence_limit is None:
        override = os.environ.get("DOT_TEST_SILENCE_LIMIT")
        if override:
            try:
                options.silence_limit = float(override)
            except ValueError:
                parser.error(f"DOT_TEST_SILENCE_LIMIT is not a number: {override}")
        else:
            options.silence_limit = SILENCE_LIMIT_SECONDS
    if options.silence_limit <= 0:
        parser.error("the silence limit must be greater than zero")
    return options


def main(argv: list[str] | None = None) -> int:
    options = parse(sys.argv[1:] if argv is None else argv)
    return run(
        command=options.command,
        log_path=options.log,
        sample_path=options.sample,
        limit=options.silence_limit,
    )


if __name__ == "__main__":
    raise SystemExit(main())
