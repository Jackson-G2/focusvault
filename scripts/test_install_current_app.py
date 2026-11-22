#!/usr/bin/env python3
"""Installer ownership regression tests; no installed app/process is touched."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('vaulty_installer', Path(__file__).with_name('install-current-app.py'))
assert SPEC is not None and SPEC.loader is not None
installer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(installer)


class InstallerSupervisorTests(unittest.TestCase):
    def fixture(self, root):
        executable = root / 'Vaulty'
        executable.write_bytes(b'original executable inode')
        backup = root / 'backup'
        backup.mkdir()
        supervisors = [{'pid': pid, 'executable': str(executable)} for pid in [101, 102]]
        records = []
        for process in supervisors:
            path = root / f'{process["pid"]}.state.json'
            data = {'supervisorPID': process['pid'], 'supervisorExecutablePath': str(executable)}
            path.write_text(json.dumps(data))
            records.append((path, data))
        return executable, backup, supervisors, records

    def test_shared_executable_is_pinned_once_and_all_records_follow(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as directory:
            executable, backup, supervisors, records = self.fixture(Path(directory))
            inode = executable.stat().st_ino
            pinned = backup / 'supervisor-101.runtime'
            def actual(_pid):
                return executable if executable.exists() else pinned
            with patch.object(installer, 'executable', side_effect=actual):
                installer.pin_supervisors(supervisors, records, backup)
            self.assertFalse(executable.exists())
            self.assertEqual(pinned.stat().st_ino, inode)
            for path, _ in records:
                self.assertEqual(json.loads(path.read_text())['supervisorExecutablePath'], str(pinned))
                self.assertEqual(json.loads((backup/(path.name+'.before.json')).read_text())['supervisorExecutablePath'], str(executable))
            self.assertEqual(len(list(backup.glob('*.runtime'))), 1)

    def test_all_identities_checked_before_first_move(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as directory:
            executable, backup, supervisors, records = self.fixture(Path(directory))
            with patch.object(installer, 'executable', side_effect=lambda pid: executable if pid == 101 else None):
                with self.assertRaisesRegex(RuntimeError, 'identity changed'):
                    installer.pin_supervisors(supervisors, records, backup)
            self.assertTrue(executable.exists())
            self.assertEqual(list(backup.iterdir()), [])

    def test_post_move_identity_failure_restores_original_inode(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as directory:
            executable, backup, supervisors, records = self.fixture(Path(directory))
            inode = executable.stat().st_ino
            with patch.object(installer, 'executable', side_effect=lambda pid: executable if executable.exists() else None):
                with self.assertRaisesRegex(RuntimeError, 'restored'):
                    installer.pin_supervisors(supervisors, records, backup)
            self.assertEqual(executable.stat().st_ino, inode)
            for path, _ in records:
                self.assertEqual(json.loads(path.read_text())['supervisorExecutablePath'], str(executable))


if __name__ == '__main__':
    unittest.main()
