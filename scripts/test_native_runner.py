from pathlib import Path
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent


class NativeTestRunnerTests(unittest.TestCase):
    def test_fresh_home_overrides_inherited_routing_and_cleans_up_on_success_or_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            host_home = root / "host-home"
            host_home.mkdir()
            sentinel = host_home / "real-viewer-state"
            sentinel.write_text("retain me")
            fake_swift = root / "swift"
            fake_swift.write_text("""#!/bin/bash
set -euo pipefail
printf '%s\\n' "$HOME" "$CFFIXED_USER_HOME" "$GALLEY_PROFILE" "$PWD" "$@" > "$RUNNER_RECORD"
printf 'test state' > "$HOME/test-state"
exit "$RUNNER_EXIT"
""")
            fake_swift.chmod(0o755)
            homes = []
            for exit_code in (0, 17):
                with self.subTest(exit_code=exit_code):
                    record = root / f"run-{exit_code}"
                    result = subprocess.run(
                        [str(ROOT / "scripts/test-native.sh"), "--skip-build", "--filter",
                         "ViewerSessionStoreTests.testAppDelegateRestoresExistingFilesAndSavedSelection"],
                        cwd=root,
                        env=dict(os.environ, PATH=f"{root}:{os.environ['PATH']}",
                                 HOME=str(host_home), CFFIXED_USER_HOME=str(host_home),
                                 GALLEY_PROFILE="inherited-profile", RUNNER_RECORD=str(record),
                                 RUNNER_EXIT=str(exit_code)),
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, exit_code, result.stderr)
                    home, foundation_home, profile, cwd, *arguments = record.read_text().splitlines()
                    homes.append(home)
                    self.assertNotEqual(home, str(host_home))
                    self.assertEqual(foundation_home, home)
                    self.assertEqual(profile, "")
                    self.assertEqual(cwd, str(ROOT))
                    self.assertEqual(arguments, ["test", "--skip-build", "--filter",
                                                 "ViewerSessionStoreTests.testAppDelegateRestoresExistingFilesAndSavedSelection"])
                    self.assertFalse(Path(home).exists())
                    self.assertEqual(sentinel.read_text(), "retain me")
            self.assertNotEqual(homes[0], homes[1])


if __name__ == "__main__":
    unittest.main()
