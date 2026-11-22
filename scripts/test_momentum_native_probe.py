#!/usr/bin/env python3
"""Read-only native probe regression/live tests; builds only in a temporary dir.

Run: python3 scripts/test_momentum_native_probe.py
Does not activate apps, start browsers, request permission or rebuild the GUI.
Live availability varies with foreground identity and existing browser instances.
"""
import collections
import datetime as dt
import json
import math
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE = ROOT / "MomentumAgent/activity_probe.swift"
ALLOWLIST = ("com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.apple.Safari")


class NativeProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="momentum-native-probe-tests-")
        cls.binary = pathlib.Path(cls.temp.name) / "probe"
        subprocess.run(["swiftc", str(SOURCE), "-o", str(cls.binary)], check=True, capture_output=True, timeout=120)
        cls.snapshots = []

    @classmethod
    def tearDownClass(cls):
        counts = {name: dict(collections.Counter(s[name]["status"] for s in cls.snapshots))
                  for name in ("foreground", "input", "console", "browser", "call")}
        # Only statuses/counts, never app identity/domain or live session identifiers.
        summary = {"samples": len(cls.snapshots), "liveStatusCounts": counts}
        (pathlib.Path(cls.temp.name) / "status-counts.json").write_text(json.dumps(summary))
        print("\nLIVE " + json.dumps(summary, sort_keys=True))
        cls.temp.cleanup()

    def probe(self, *args):
        result = subprocess.run([str(self.binary), *args], capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(len(result.stdout.splitlines()), 1)
        snapshot = json.loads(result.stdout)
        self.snapshots.append(snapshot)
        return snapshot

    def assert_snapshot(self, snapshot):
        now = dt.datetime.now(dt.timezone.utc)
        for name in ("foreground", "input", "console", "browser", "call", "screenTime"):
            value = snapshot[name]
            for key in ("status", "source", "reason", "observedAt"):
                self.assertIsInstance(value[key], str)
                self.assertTrue(value[key])
            stamp = dt.datetime.fromisoformat(value["observedAt"].replace("Z", "+00:00"))
            self.assertLess(abs((now - stamp).total_seconds()), 20)
        idle = snapshot["input"]["idleSeconds"]
        if snapshot["input"]["status"] == "observed":
            self.assertIsInstance(idle, (int, float))
            self.assertTrue(math.isfinite(idle))
            self.assertGreaterEqual(idle, 0)
            self.assertLessEqual(idle, 31_536_000)
        else:
            self.assertIsNone(idle)
        console = snapshot["console"]
        for key in ("locked", "onConsole", "loginDone"):
            self.assertTrue(console[key] is None or type(console[key]) is bool)
        if console["lockStatus"] == "observed":
            self.assertIs(console["onConsole"], True)
            self.assertIs(type(console["locked"]), bool)
        else:
            self.assertIsNone(console["locked"])
        self.assertEqual(snapshot["call"]["status"], "unknown")
        self.assertNotIn("selfReport", snapshot)
        domain = snapshot["browser"]["domain"]
        if domain is not None:
            self.assertIsInstance(domain, str)
            self.assertLessEqual(len(domain), 253)
            self.assertFalse(any(c in domain for c in "/?#@"))
        serialized = json.dumps(snapshot).lower()
        self.assertNotRegex(serialized, r"https?://")
        def check_keys(value):
            if isinstance(value, dict):
                for key, item in value.items():
                    self.assertNotIn(key.lower(), {"url", "fullurl", "title", "windowtitle", "content", "keystrokes", "screenshot", "username", "userid", "uuid"})
                    check_keys(item)
            elif isinstance(value, list):
                for item in value:
                    check_keys(item)
        check_keys(snapshot)

    def test_normal_json_input_and_freshness(self):
        first = self.probe()
        second = self.probe()
        self.assert_snapshot(first)
        self.assert_snapshot(second)
        self.assertNotEqual(first["observedAt"], second["observedAt"])

    def test_browser_allowlist_and_live_availability(self):
        for bundle in ALLOWLIST:
            with self.subTest(bundle=bundle):
                snapshot = self.probe("--browser=" + bundle)
                self.assert_snapshot(snapshot)
                browser = snapshot["browser"]
                self.assertEqual(browser["bundleId"], bundle)
                self.assertIsInstance(browser["matchesForeground"], bool)
                if browser["status"] in ("not_running", "ambiguous_browser_instance"):
                    self.assertIsNone(browser["domain"])
                    self.assertNotIn("permissionCode", browser)
                if browser["status"] == "no_readable_browser_window":
                    self.assertEqual(browser["windowCount"], 0)
                if browser.get("errorCode") == -1719:
                    self.assertEqual(browser["status"], "script_failure")
                if browser["status"] == "observed_background_tab_not_attention":
                    self.assertIs(browser["matchesForeground"], False)
                if browser["status"] == "observed":
                    self.assertIs(browser["matchesForeground"], True)

    def test_rejects_untrusted_arguments_without_output(self):
        for args in (("--browser=com.evil.App",), ("--browser=com.google.Chrome;do shell script",),
                     ("--browser=",), ("--unknown",), ("--browser=com.apple.Safari", "--browser=com.google.Chrome")):
            with self.subTest(args=args):
                result = subprocess.run([str(self.binary), *args], capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")

    def test_missing_boolean_is_unknown_and_error_recovery_is_clean(self):
        source = SOURCE.read_text()
        helper = source.split("let browsers =", 1)[0]
        fixture = pathlib.Path(self.temp.name) / "boolean_fixture.swift"
        fixture.write_text(helper + '''
precondition(boolean(nil) == nil)
precondition(boolean("false") == nil)
precondition(boolean(NSNumber(value: 0)) == nil)
precondition(boolean(NSNumber(value: false)) == false)
precondition(boolean(NSNumber(value: true)) == true)
for error in [-1719, -1728, -1743, -1744, -1712, -600, -1708] {
    precondition(!recovery(error).isEmpty)
    precondition(!recovery(error).contains("http"))
}
print("boolean/error fixtures passed")
''')
        binary = pathlib.Path(self.temp.name) / "boolean_fixture"
        subprocess.run(["swiftc", str(fixture), "-o", str(binary)], check=True, capture_output=True, timeout=120)
        result = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=10)
        self.assertIn("fixtures passed", result.stdout)

    def test_source_has_no_permission_or_activation_side_effects(self):
        source = SOURCE.read_text()
        self.assertIn("typeWildCard, typeWildCard, false", source)
        self.assertIn(".neverInteract", source)
        self.assertIn("NSAppleEventDescriptor(processIdentifier:", source)
        self.assertIn("instances.count == 1", source)
        for forbidden in ("CGWindowListCopyWindowInfo", "CGDisplayCreateImage", "CGEventTapCreate", "AVCapture", "AXUIElement", "NSAppleScript(source:", "NSWorkspace.shared.open", ".activate(", "requestAccess(", "TCC"):
            self.assertNotIn(forbidden, source)
        self.assertRegex(source, r'console\["locked"\] = NSNull\(\)')
        self.assertIn("if onConsole == true, let locked", source)


if __name__ == "__main__":
    unittest.main(verbosity=2)
