"""Exercise the lean bundle guard against real bundle-like directories."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('check_lean_bundle.py')
spec = importlib.util.spec_from_file_location('lean_guard', SCRIPT)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


def make_app(root):
    contents = root / 'Retrace.app/Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'MacOS/Retrace').write_bytes(b'\0' * 4096)
    search = contents / 'Resources/Retrace_Search.bundle/Contents/Resources'
    search.mkdir(parents=True)
    (search / 'identity.json').write_text('{}')
    return root / 'Retrace.app'


class LeanBundleGuardTests(unittest.TestCase):
    def test_lean_app_with_only_the_pinned_identity_passes(self):
        with tempfile.TemporaryDirectory() as directory:
            app = make_app(Path(directory))
            issues, size = guard.problems(app)
            self.assertEqual(issues, [])
            self.assertEqual(size, 4096 + 2)
            result = subprocess.run([sys.executable, str(SCRIPT), str(app)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_smart_search_runtime_torch_and_embedding_helper_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            app = make_app(Path(directory))
            runtime = app / 'Contents/Resources/Retrace_Search.bundle/Contents/Resources/Reranker/Runtime'
            (runtime / '_internal/torch/lib').mkdir(parents=True)
            (runtime / '_internal/torch/lib/libtorch_cpu.dylib').write_bytes(b'torch')
            helpers = app / 'Contents/Library/Helpers'
            helpers.mkdir(parents=True)
            (helpers / 'RetraceEmbeddingHelper').write_bytes(b'helper')
            found = {path.name for path in guard.smart_search_payload(app)}
            self.assertEqual(found, {'Runtime', 'libtorch_cpu.dylib', 'RetraceEmbeddingHelper'})
            result = subprocess.run([sys.executable, str(SCRIPT), str(app)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertIn('RetraceEmbeddingHelper', result.stderr)

    def test_app_over_the_budget_is_rejected_and_links_count_once(self):
        with tempfile.TemporaryDirectory() as directory:
            app = make_app(Path(directory))
            frameworks = app / 'Contents/Frameworks/Sparkle.framework/Versions/B'
            frameworks.mkdir(parents=True)
            # Sparse: 46 MiB apparent size without using the disk space.
            with open(frameworks / 'Sparkle', 'wb') as binary:
                binary.truncate(46 * guard.MIB)
            os.symlink('Versions/B/Sparkle', app / 'Contents/Frameworks/Sparkle.framework/Sparkle')
            issues, size = guard.problems(app)
            self.assertLess(size, 47 * guard.MIB, 'a symlink must not count the file it points at again')
            self.assertEqual(len(issues), 1)
            self.assertIn('over the 45.0 MiB lean budget', issues[0])
            self.assertEqual(guard.problems(app, limit_mib=50)[0], [])

    def test_missing_bundle_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(FileNotFoundError):
                guard.problems(Path(directory) / 'missing.app')


if __name__ == '__main__':
    unittest.main()
