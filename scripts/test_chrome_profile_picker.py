#!/usr/bin/env python3
"""Non-interactive picker boundary tests; never launch or alter a browser."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'Sources/FocusVaultApp/ChromeProfilePicker.swift'


class ChromeProfilePickerTests(unittest.TestCase):
    def test_default_chrome_singleton_identity(self):
        driver = '''import Foundation
@main struct PickerTests {
    @MainActor static func main() {
        let cases: [(String, Int32?)] = [
            ("Jacksons-MacBook-Pro.local-82402", 82402),
            ("host-1", 1), ("host-2147483647", 2147483647),
            ("host-0", nil), ("host--1", 1),
            ("host-2147483648", nil), ("82402", nil),
            ("host-", nil), ("host-12abc", nil),
            ("host- 12", nil), ("host-１２", nil),
            ("host-12/other", nil)
        ]
        for (target, expected) in cases {
            precondition(ChromeProfilePicker.singletonPID(target) == expected, target)
        }
        let controller = ChromeProfilePicker()
        precondition(!controller.isOpening && controller.errorMessage == nil)
        print("PASS: 12 singleton identity cases and initial controller state")
    }
}
'''
        scratch = os.environ.get('TMPDIR')
        with tempfile.TemporaryDirectory(prefix='vaulty-chrome-tests-', dir=scratch) as directory:
            path = Path(directory)
            (path / 'PickerTests.swift').write_text(driver)
            subprocess.run(['swiftc', '-parse-as-library', str(SOURCE),
                            str(path / 'PickerTests.swift'), '-o', str(path / 'tests')], check=True)
            result = subprocess.run([str(path / 'tests')], text=True, capture_output=True, check=True)
            self.assertIn('PASS: 12', result.stdout)

    def test_only_native_management_button_and_default_data_directory(self):
        source = SOURCE.read_text()
        self.assertIn('kAXRoleAttribute) as? String == kAXButtonRole', source)
        self.assertIn('== "Manage Chrome profiles"', source)
        self.assertIn('if value(element, kAXRoleAttribute) as? String == "AXWebArea" { return nil }', source)
        self.assertIn('Library/Application Support/Google/Chrome', source)
        self.assertIn('app.bundleIdentifier == "com.google.Chrome"', source)
        self.assertIn('app.bundleURL?.resolvingSymlinksInPath()', source)
        self.assertIn('event.postToPid(chrome.processIdentifier)', source)
        self.assertIn('guard AXIsProcessTrusted()', source)
        self.assertNotIn('terminate(', source)
        self.assertNotIn('--profile-directory=', source)
        self.assertNotIn('.hermes/', source)

    def test_accessible_tools_button(self):
        view = (ROOT / 'Sources/FocusVaultApp/FilesFoldersWidget.swift').read_text()
        self.assertIn('Button(action: chromePicker.open)', view)
        self.assertIn('.disabled(chromePicker.isOpening)', view)
        self.assertIn('.accessibilityIdentifier("open-chrome-account-picker")', view)
        self.assertIn('.accessibilityLabel("Open Chrome account picker")', view)
        self.assertIn('.alert("Couldn’t open Chrome accounts"', view)


if __name__ == '__main__':
    unittest.main()
