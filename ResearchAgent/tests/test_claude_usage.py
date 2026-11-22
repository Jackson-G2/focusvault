import json
from contextlib import nullcontext
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import claude_usage as usage


PANEL = [
    "Settings  Status   Config   Usage   Stats",
    "Session", "Estimated cost: $0.0000", "Usage: 0 input, 0 output",
    "Current session", "9% 9% used", "Resets 12:10am (Australia/Brisbane)",
    "Current week (all models)", "80% 80% used", "Resets Nov 23 at 6am (Australia/Brisbane)",
    "Current week (Sonnet only)", "44% 44% used", "Resets Nov 24 at 6am (Australia/Brisbane)",
    "Esc to cancel",
]

FAKE_CLI = r'''#!/usr/bin/python3
import json
import os
from pathlib import Path
import sys
import time
import tty

home = Path(os.environ['HOME'])
scenario = (home / 'scenario').read_text()
audit = Path.cwd() / 'audit'
def mark(text):
    with audit.open('a') as handle:
        handle.write(text + '\n')

def send(text):
    os.write(1, text.encode())

assert 'ANTHROPIC_API_KEY' not in os.environ and 'CLAUDE_CODE_OAUTH_TOKEN' not in os.environ
assert 'CLAUDE_CONFIG_DIR' not in os.environ and 'ANTHROPIC_BASE_URL' not in os.environ
assert os.environ['DISABLE_AUTOUPDATER'] == '1'
if 'auth' in sys.argv:
    mark('status')
    assert sys.argv[1:] == ['--safe-mode', 'auth', 'status', '--json']
    assert Path(os.environ['TMPDIR']) == Path.cwd()
    try:
        (home / 'unexpected-write').write_text('blocked by sandbox')
    except PermissionError:
        pass
    else:
        sys.exit('sandbox let status modify the native home')
    if scenario == 'signed-out':
        print(json.dumps({'loggedIn': False}))
        sys.exit(1)
    print(json.dumps({'loggedIn': True, 'authMethod': 'claude.ai', 'apiProvider': 'firstParty',
                      'email': 'omit-me@example.test'}))
    sys.exit(0)

assert os.isatty(0) and os.isatty(1) and os.environ['IS_DEMO'] == '1'
assert sys.argv[1:] == ['--safe-mode', '--setting-sources', '', '--strict-mcp-config', '--tools', '',
                      '--no-chrome', '--prompt-suggestions', 'false', '--permission-mode', 'manual',
                      '--ax-screen-reader']
mark('pty')
tty.setraw(0)
if scenario == 'onboarding':
    send('Theme picker\r\n$')
    data = os.read(0, 128)
    mark(f'unexpected: {data!r}')
    sys.exit(0)

send('warning: Safe mode: all customizations are off\r\n$')
command = bytearray()
while len(command) < len(b'/usage'):
    command.extend(os.read(0, 1))
mark(repr(bytes(command)))
assert command == b'/usage'
if scenario == 'not-local':
    send('\r\n/usage-credits     Configure usage credits\r\n$ /usage')
else:
    send('\r\n/usage             Show session cost, plan usage, and activity stats\r\n$\xa0 /usage')
submit = os.read(0, 128)
mark(repr(submit))
assert submit == b'\r'
if scenario == 'overflow':
    send('X' * (160 * 1024))
else:
    lines = (home / 'panel').read_text().splitlines()
    send('\r\n' + '\r\n'.join(lines[:-1] + ['Refreshing…', lines[-1]]))
    # Rewrite the current screen from the 5-hour percentage, without repeating its heading.
    time.sleep(.05)
    previous_tail = len(lines) - 5 + 1
    send(('\x1b[2K\x1b[1A' * (previous_tail - 1)) + '\x1b[2K\x1b[G'
         + '\r\n'.join(['12% 12% used'] + lines[6:]))
if os.read(0, 128):
    mark('unexpected extra input')
'''


class ClaudeUsageTest(unittest.TestCase):
    def test_parse_windows(self):
        result = usage.parse_usage(PANEL)
        self.assertEqual(result, {"status": "ok",
                                  "session": {"usedPercent": 9, "resetLabel": "12:10am (Australia/Brisbane)"},
                                  "week": {"usedPercent": 80, "resetLabel": "Nov 23 at 6am (Australia/Brisbane)"}})

    def test_values_and_missing_reset(self):
        panel = PANEL.copy()
        panel[5:7] = ["100% 100% used"]
        result = usage.parse_usage(panel)
        assert result is not None
        self.assertEqual(result["session"], {"usedPercent": 100, "resetLabel": None})
        panel[5] = "0% 0% used"
        result = usage.parse_usage(panel)
        assert result is not None
        self.assertEqual(result["session"]["usedPercent"], 0)
        panel[5] = "101% used"
        self.assertIsNone(usage.parse_usage(panel))
        panel[5:6] = ["0% used", "Resets unrelated diagnostic omit-me@example.test"]
        result = usage.parse_usage(panel)
        assert result is not None
        self.assertIsNone(result["session"]["resetLabel"])

    def test_reject_loading_partial_different_or_ambiguous_panels(self):
        cases = [PANEL[:-1], PANEL[:-1] + ["Refreshing…", PANEL[-1]], PANEL[1:],
                 [x for x in PANEL if not x.startswith("Current week (all models)")],
                 PANEL + ["Current session", "9% used", "Esc to cancel"]]
        for panel in cases:
            with self.subTest(panel=panel):
                self.assertIsNone(usage.parse_usage(panel))

    def test_auth_contract(self):
        cases = [(b'{"loggedIn": false}', 1, "sign_in_required"),
                 (b'{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}', 0, "sign_in_required"),
                 (b'{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"bedrock"}', 0, "sign_in_required"),
                 (b'{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}', 1, "unavailable"),
                 (b'{"loggedIn":false}', 3, "unavailable"), (b'raw diagnostic', 1, "unavailable")]
        for raw, code, expected in cases:
            with self.subTest(code=code, expected=expected):
                with self.assertRaises(usage.ProbeFailure) as caught:
                    usage.auth_state(raw, code)
                self.assertEqual(caught.exception.status, expected)

    def fake(self, scenario, status="ok"):
        with tempfile.TemporaryDirectory(prefix="vaulty-claude-test-") as root:
            cli = Path(root) / "claude"
            cli.write_text(FAKE_CLI)
            cli.chmod(0o700)
            work = Path(root, "scratch")
            work.mkdir()
            (Path(root) / "panel").write_text("\n".join(PANEL))
            (Path(root) / "scenario").write_text(scenario)
            with patch.object(usage, "cli_path", return_value=str(cli)), \
                    patch.object(usage.tempfile, "TemporaryDirectory", return_value=nullcontext(str(work))), \
                    patch.object(usage, "BOOT_TIMEOUT", .7), \
                    patch.object(usage, "MENU_TIMEOUT", .7), patch.object(usage, "USAGE_TIMEOUT", .7), \
                    patch.dict(usage.os.environ, {"ANTHROPIC_API_KEY": "synthetic-not-forwarded",
                                                 "ANTHROPIC_BASE_URL": "https://example.test",
                                                 "CLAUDE_CONFIG_DIR": "/synthetic-config",
                                                 "CLAUDE_CODE_OAUTH_TOKEN": "synthetic-not-forwarded"}):
                if status == "ok":
                    result = usage.probe(Path(root))
                    self.assertNotIn("omit-me", json.dumps(result))
                else:
                    with self.assertRaises(usage.ProbeFailure) as caught:
                        usage.probe(Path(root))
                    self.assertEqual(caught.exception.status, status)
                    result = None
            self.assertFalse((Path(root) / "unexpected-write").exists())
            return result, (work / "audit").read_text().splitlines()

    def test_pty_requires_local_menu_and_waits_for_redraw(self):
        result, audit = self.fake("ok")
        self.assertEqual(audit, ["status", "pty", "b'/usage'", "b'\\r'"])
        assert result is not None
        self.assertEqual(result["session"]["usedPercent"], 12)
        self.assertEqual(result["week"]["usedPercent"], 80)

    def test_pty_does_not_accept_onboarding(self):
        _, audit = self.fake("onboarding", "unavailable")
        self.assertEqual(audit, ["status", "pty"])

    def test_pty_does_not_submit_if_slash_command_not_verified(self):
        _, audit = self.fake("not-local", "unavailable")
        self.assertEqual(audit, ["status", "pty", "b'/usage'"])

    def test_pty_bounded_output(self):
        _, audit = self.fake("overflow", "unavailable")
        self.assertEqual(audit, ["status", "pty", "b'/usage'", "b'\\r'"])

    def test_no_pty_when_sign_in_required(self):
        _, audit = self.fake("signed-out", "sign_in_required")
        self.assertEqual(audit, ["status"])


if __name__ == "__main__":
    unittest.main()
