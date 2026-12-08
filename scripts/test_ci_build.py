"""Exercise Android build retry boundaries through actual child processes."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from ci_build import run_android_build


RATE_LIMIT = """FAILURE: Build failed with an exception.
* What went wrong:
Could not resolve all artifacts for configuration 'classpath'.
Could not GET 'https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/kotlin-gradle-plugins-bom/2.2.20/kotlin-gradle-plugins-bom-2.2.20.pom'. Received status code 429 from server: Too Many Requests
BUILD FAILED
"""
CHILD = """
from pathlib import Path
import sys
counter = Path(sys.argv[1])
attempt = int(counter.read_text()) + 1 if counter.exists() else 1
counter.write_text(str(attempt))
if attempt <= int(sys.argv[2]):
    sys.stderr.write(sys.argv[3])
    sys.exit(7)
print('APK build complete')
"""


class AndroidBuildTests(unittest.TestCase):
    def build(self, directory, failures, message):
        counter = Path(directory) / 'attempts'
        args = [sys.executable, '-c', CHILD, str(counter), str(failures), message]
        delays = []
        output = io.StringIO()
        error = None
        with redirect_stdout(output):
            try:
                run_android_build(args, sleep=delays.append)
            except subprocess.CalledProcessError as failure:
                error = failure
        return int(counter.read_text()), delays, output.getvalue(), error

    def test_maven_throttling_backs_off_and_preserves_failed_attempts(self):
        with tempfile.TemporaryDirectory(prefix='teddy ci build ') as directory:
            attempts, delays, output, error = self.build(directory, 2, RATE_LIMIT)
        self.assertIsNone(error)
        self.assertEqual(attempts, 3)
        self.assertEqual(delays, [60, 120])
        self.assertEqual(output.count('Received status code 429'), 2)
        self.assertIn('APK build complete', output)

    def test_persistent_throttling_still_fails_after_three_attempts(self):
        with tempfile.TemporaryDirectory(prefix='teddy ci build ') as directory:
            attempts, delays, output, error = self.build(directory, 99, RATE_LIMIT)
        self.assertIsInstance(error, subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 7)
        self.assertEqual(attempts, 3)
        self.assertEqual(delays, [60, 120])
        self.assertEqual(output.count('Received status code 429'), 3)
        self.assertNotIn('APK build complete', output)

    def test_non_rate_limit_and_later_compilation_failures_stop_immediately(self):
        compile_failure = """FAILURE: Build failed with an exception.
* What went wrong:
Execution failed for task ':app:compileFlutterBuildRelease'.
lib/teddy_main.dart: Error: Undefined name 'broken'.
BUILD FAILED
"""
        cases = {
            'compile': compile_failure,
            'signing': "FAILURE: Build failed with an exception.\nKeystore was tampered with\n",
            'missing': RATE_LIMIT.replace('429', '404'),
            'outage': RATE_LIMIT.replace('429', '503'),
            'other_host': RATE_LIMIT.replace('repo.maven.apache.org', 'example.com'),
            'earlier_rate_limit': RATE_LIMIT + compile_failure,
        }
        for label, message in cases.items():
            with self.subTest(label=label), tempfile.TemporaryDirectory(prefix='teddy ci build ') as directory:
                attempts, delays, output, error = self.build(directory, 99, message)
            self.assertIsInstance(error, subprocess.CalledProcessError)
            self.assertEqual(error.returncode, 7)
            self.assertEqual(attempts, 1)
            self.assertEqual(delays, [])
            self.assertIn(message, output)


if __name__ == '__main__':
    unittest.main()
