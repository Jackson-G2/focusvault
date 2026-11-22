"""Read Claude Code's subscription limit screen, never send a model prompt."""

import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

SYSTEM_PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
MAX_OUTPUT = 128 * 1024
BOOT_TIMEOUT, MENU_TIMEOUT, USAGE_TIMEOUT, AUTH_TIMEOUT = 8, 3, 18, 6
USAGE_ARGS = (
    "--safe-mode", "--setting-sources", "", "--strict-mcp-config", "--tools", "",
    "--no-chrome", "--prompt-suggestions", "false", "--permission-mode", "manual",
    "--ax-screen-reader",
)
# Do not press Enter until the exact local command is present in the menu and
# the actual prompt is exactly /usage. Unknown slash commands can be prompts.
USAGE_MENU = re.compile(r"/usage\s+Show session cost, plan usage, and activity stats\.?\Z")
USAGE_INPUT = re.compile(r"\$\s+/usage\Z")
FORMAT = re.compile(
    r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|"
    r"\x1b[@-_78]|[\r\n\b]|[^\x1b\r\n\b]+"
)
PERCENT = re.compile(r"(?:(?:[\u2580-\u259f\u25a0-\u25ff ]+|\d{1,3}%)[ \t]+)?(\d{1,3}(?:\.\d{1,2})?)% used\Z")
RESET = re.compile(
    r"Resets ((?:(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2}(?:, \d{4})? at )?"
    r"\d{1,2}(?::\d{2})?\s?(?:am|pm)?(?: \([A-Za-z0-9_+\-/]{1,50}\))?)\Z",
    re.IGNORECASE,
)


class ProbeFailure(Exception):
    def __init__(self, status):
        self.status = status


def cli_path(home):
    for parent in (home / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")):
        cli = parent / "claude"
        if cli.is_file() and os.access(cli, os.X_OK):
            return str(cli)
    raise ProbeFailure("cli_missing")


def cli_env(home, interactive=False):
    # Construct rather than filter the inherited env: no API keys, OAuth token
    # vars, provider overrides, proxy/debug settings, or custom config dirs.
    env = {
        "HOME": str(home), "USER": home.name,
        "PATH": f"{home / '.local/bin'}:{SYSTEM_PATH}", "LANG": "en_US.UTF-8",
        "NO_COLOR": "1", "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1",
        "DISABLE_ERROR_REPORTING": "1", "CLAUDE_CODE_SKIP_PROMPT_HISTORY": "1",
    }
    if interactive:
        # Documented demo mode hides identity in the UI and skips onboarding.
        env.update(TERM="xterm-256color", IS_DEMO="1")
    return env


def launch_read_only(cli, arguments, home, cwd, *, interactive=False, **streams):
    # Claude's interactive startup otherwise updates its global configuration
    # even without a model turn. Allow writes only in our private scratch dir;
    # Claude still owns its native auth and can read the subscription status.
    directory = str(Path(cwd).resolve())
    policy = f'(version 1) (allow default) (deny file-write* (require-not (subpath {json.dumps(directory, ensure_ascii=False)})))'
    env = cli_env(home, interactive=interactive)
    env["TMPDIR"] = directory
    return subprocess.Popen(["/usr/bin/sandbox-exec", "-p", policy, cli, *arguments],
                            cwd=directory, env=env, start_new_session=True, **streams)


def stop_group(child):
    # Only the private session we started. Signal before reaping its leader,
    # so the group ID cannot have been reused if a descendant kept the PTY open.
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    child.wait()


def read_until(fd, timeout, inspect):
    deadline = time.monotonic() + timeout
    output = bytearray()
    while len(output) < MAX_OUTPUT:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise ProbeFailure("unavailable")
        try:
            chunk = os.read(fd, min(8192, MAX_OUTPUT - len(output)))
        except OSError as error:
            if error.errno != errno.EIO:  # A PTY master reports EIO on slave exit.
                raise
            chunk = b""
        if not chunk:
            return inspect(output, True)
        output.extend(chunk)
        result = inspect(output, False)
        if result is not None:
            return result
    raise ProbeFailure("unavailable")


def auth_state(raw, returncode):
    try:
        status = json.loads(raw)
    except (ValueError, UnicodeError):
        raise ProbeFailure("unavailable") from None
    if isinstance(status, dict):
        if status.get("loggedIn") is False and returncode == 1:
            raise ProbeFailure("sign_in_required")
        if status.get("loggedIn") is True and returncode == 0:
            if status.get("authMethod") == "claude.ai" and status.get("apiProvider") == "firstParty":
                return
            raise ProbeFailure("sign_in_required")
    raise ProbeFailure("unavailable")


def check_auth(cli, home, cwd):
    with launch_read_only(
        cli, ("--safe-mode", "auth", "status", "--json"), home, cwd,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as child:
        try:
            if child.stdout is None:
                raise ProbeFailure("unavailable")
            raw = read_until(child.stdout.fileno(), AUTH_TIMEOUT, lambda raw, eof: raw if eof else None)
            auth_state(raw, child.wait(timeout=1))
        finally:
            if child.returncode is None:
                stop_group(child)


def screen_lines(raw):
    """Apply the small set of cursor edits used by Claude's screen-reader UI.

    Ink rewrites only changed rows. Stripping escapes would concatenate frames
    and could pair the short-window bar from an old frame with a new reset.
    """
    rows = {}
    x = y = 0
    saved = (0, 0)
    for match in FORMAT.finditer(raw.decode("utf-8", "replace")):
        part = match.group()
        if part.startswith("\x1b["):
            op, parameter = part[-1], part[2:-1]
            n = min(int(parameter or "0"), 240) if re.fullmatch(r"\d{0,5}", parameter) else 0
            if op == "A":
                y = max(0, y - (n or 1))
            elif op == "B":
                y += n or 1
            elif op == "C":
                x = min(240, x + (n or 1))
            elif op == "D":
                x = max(0, x - (n or 1))
            elif op == "G":
                x = max(0, n - 1)
            elif op == "K":
                line = rows.get(y, "")
                rows[y] = "" if n == 2 else line[:x] if n == 0 else " " * (x + 1) + line[x + 1:]
            elif op == "J" and n in (2, 3):
                rows.clear()
                x = y = 0
            elif op in ("H", "f") and re.fullmatch(r"\d{0,3}(?:;\d{0,3})?", parameter):
                row, column = (parameter + ";").split(";")[:2]
                y, x = max(0, int(row or "1") - 1), max(0, int(column or "1") - 1)
        elif part == "\x1b7":
            saved = (x, y)
        elif part == "\x1b8":
            x, y = saved
        elif part == "\r":
            x = 0
        elif part == "\n":
            y += 1
        elif part == "\b":
            x = max(0, x - 1)
        elif not part.startswith("\x1b"):
            text = "".join(ch for ch in part if ch.isprintable() or ch == "\xa0")[:max(0, 240 - x)]
            line = rows.get(y, "")
            rows[y] = line[:x].ljust(x) + text + line[x + len(text):]
            x += len(text)
    return [rows[row].strip() for row in sorted(rows) if rows[row].strip()]


def parse_usage(lines):
    """Accept only the two all-model plan windows, never session cost or model sublimits."""
    if not any(re.fullmatch(r"Settings\s+Status\s+Config\s+Usage\s+Stats", line) for line in lines):
        return None
    if not lines or lines[-1] != "Esc to cancel" or any(
        line.startswith(("Refreshing", "Loading usage")) for line in lines
    ):
        return None

    def window(heading):
        if lines.count(heading) != 1:
            return None
        index = lines.index(heading)
        if index + 1 >= len(lines):
            return None
        match = PERCENT.fullmatch(lines[index + 1])
        if not match or not 0 <= float(match[1]) <= 100:
            return None
        reset = RESET.fullmatch(lines[index + 2]) if index + 2 < len(lines) else None
        return {"usedPercent": float(match[1]), "resetLabel": reset[1] if reset else None}

    session, week = window("Current session"), window("Current week (all models)")
    if session is not None and week is not None:
        return {"status": "ok", "session": session, "week": week}
    return None


def inspect_screen(predicate):
    def inspect(raw, eof):
        if eof:
            raise ProbeFailure("unavailable")
        return predicate(screen_lines(raw))
    return inspect


def boot_ready(lines):
    if lines and lines[-1] == "$" and any("Safe mode: all customizations are off" in line for line in lines):
        return True
    return None


def menu_ready(lines):
    if lines and USAGE_INPUT.fullmatch(lines[-1]) and any(USAGE_MENU.fullmatch(line) for line in lines):
        return True
    return None


def read_usage(cli, home, cwd):
    master, slave = pty.openpty()
    child = None
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 120, 0, 0))
        child = launch_read_only(
            cli, USAGE_ARGS, home, cwd, interactive=True,
            stdin=slave, stdout=slave, stderr=slave,
        )
        os.close(slave)
        slave = None
        # The screen is incremental across all three phases, not one frame/read.
        transcript = bytearray()

        def phase(predicate):
            def inspect(raw, eof):
                if len(transcript) + len(raw) >= MAX_OUTPUT:
                    raise ProbeFailure("unavailable")
                result = inspect_screen(predicate)(transcript + raw, eof)
                if result is not None:
                    transcript.extend(raw)
                return result
            return inspect

        read_until(master, BOOT_TIMEOUT, phase(boot_ready))
        os.write(master, b"/usage")  # No newline, no prompt submission.
        read_until(master, MENU_TIMEOUT, phase(menu_ready))
        os.write(master, b"\r")  # Run the verified, built-in usage command once.
        return read_until(master, USAGE_TIMEOUT, phase(parse_usage))
    finally:
        if child is not None:
            stop_group(child)
        if slave is not None:
            os.close(slave)
        os.close(master)


def probe(home):
    cli = cli_path(home)
    with tempfile.TemporaryDirectory(prefix="vaulty-claude-usage-") as cwd:
        check_auth(cli, home, cwd)
        return read_usage(cli, home, cwd)


def cancel(_signum, _frame):
    raise ProbeFailure("unavailable")


def main():
    home = Path.home()
    if sys.argv[1:] == ["--sign-in"]:
        # Only launched in the user's Terminal after an explicit Sign In click.
        try:
            cli = cli_path(home)
            os.chdir(home)
            os.execve(cli, [cli, "--safe-mode", "auth", "login", "--claudeai"], cli_env(home))
        except (ProbeFailure, OSError):
            print("Could not open Claude Code sign-in. Run claude auth login --claudeai in Terminal.")
            return 1
    if len(sys.argv) != 1:
        return 2
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, cancel)
    try:
        result = probe(home)
    except ProbeFailure as failure:
        result = {"status": failure.status}
    except (OSError, subprocess.TimeoutExpired):
        result = {"status": "unavailable"}
    # Only the fixed schema is emitted. Never expose raw auth JSON or PTY text.
    print(json.dumps(result, allow_nan=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
