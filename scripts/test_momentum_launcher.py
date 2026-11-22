"""Read-only launch/version and private readiness checks; no credential/network use."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

LAUNCHER = Path(__file__).resolve().parents[1] / 'MomentumAgent/launch_group.py'


class MomentumLauncherTests(unittest.TestCase):
    def launch(self, root, candidates, *arguments):
        ready = root / 'ready.json'
        result = subprocess.run(['/usr/bin/python3', str(LAUNCHER), str(ready), 'fixture-nonce',
                                 '--node-candidates', json.dumps(candidates), *arguments],
                                capture_output=True, text=True, timeout=10)
        proof = json.loads(ready.read_text())
        self.assertEqual(proof['nonce'], 'fixture-nonce')
        self.assertGreater(proof['pid'], 1)
        self.assertEqual(ready.stat().st_mode & 0o777, 0o600)
        return result

    def test_unsupported_node_does_not_shadow_supported_candidate(self):
        node = shutil.which('node') or '/opt/homebrew/bin/node'
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            old = root / 'old-node'
            old.write_text('#!/bin/sh\nprintf "v22.19.0\\n"\n')
            old.chmod(0o700)
            result = self.launch(root, [str(old), node], '--version')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn('v22.', result.stdout)

    def test_unsupported_candidates_report_runtime_missing(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            old = root / 'old-node'
            old.write_text('#!/bin/sh\nprintf "v25.0.0\\n"\n')
            old.chmod(0o700)
            result = self.launch(root, [str(old)], '--version')
            self.assertEqual(result.returncode, 2)
            self.assertEqual(json.loads(result.stdout), {'ok': False, 'error': 'Momentum runtime missing'})

    def test_missing_candidates_are_skipped(self):
        node = shutil.which('node') or '/opt/homebrew/bin/node'
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            result = self.launch(root, [str(root / 'missing-node'), node], '--version')
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
