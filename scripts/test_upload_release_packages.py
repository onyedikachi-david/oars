"""Run the release upload steps against a stand-in for the GitHub CLI."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("upload-release-packages.sh")
GH = '''#!/usr/bin/env bash
set -eu
case "$2" in
  view) cat "$FAKE_RELEASE/../draft" ;;
  download)
    while [ "$1" != --dir ]; do shift; done
    cp "$FAKE_RELEASE"/* "$2"/ ;;
  upload)
    shift 3
    for file in "$@"; do
      case "$file" in --clobber) break ;; esac
      cp "$file" "$FAKE_RELEASE"/
    done ;;
esac
'''


class UploadReleasePackagesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.release, self.assets, self.draft = root / "release", root / "assets", root / "draft"
        self.release.mkdir()
        (root / "bin").mkdir()
        (root / "bin/gh").write_text(GH)
        (root / "bin/gh").chmod(0o755)
        self.env = {**os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                    "FAKE_RELEASE": str(self.release), "GITHUB_REPOSITORY": "example/app"}
        self.draft.write_text("true\n")
        self.build("first build")
        self.assertEqual(self.run_steps(), 0)

    def build(self, text):
        self.assets.mkdir(exist_ok=True)
        for name in ("app.msi", "app.zip"):
            (self.assets / name).write_text(f"{name} {text}")

    def run_steps(self):
        for mode in ("reuse", "upload"):
            code = subprocess.run(["bash", str(SCRIPT), mode, "v1.0.0", str(self.assets)], env=self.env,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
            if code:
                return code
        return 0

    def published(self):
        return {path.name: path.read_text() for path in self.release.iterdir()}

    def test_draft_gets_packages_and_checksums(self):
        files = self.published()
        self.assertEqual(sorted(files), ["SHA256SUMS", "app.msi", "app.zip"])
        digest = hashlib.sha256(files["app.msi"].encode()).hexdigest()
        self.assertIn(f"{digest}  app.msi", files["SHA256SUMS"])

    def test_draft_takes_a_rebuilt_package(self):
        self.build("second build")
        self.assertEqual(self.run_steps(), 0)
        self.assertEqual(self.published()["app.msi"], "app.msi second build")

    def test_rerun_leaves_a_published_release_alone(self):
        self.draft.write_text("false\n")
        before = self.published()
        self.build("second build")
        self.assertEqual(self.run_steps(), 0)
        self.assertEqual(self.published(), before)
        self.assertEqual((self.assets / "app.msi").read_text(), "app.msi first build")

    def test_rerun_rejects_a_missing_published_package(self):
        self.draft.write_text("false\n")
        (self.release / "app.msi").unlink()
        before = self.published()
        self.build("second build")
        self.assertNotEqual(self.run_steps(), 0)
        self.assertEqual(self.published(), before)

    def test_unknown_release_state_uploads_nothing(self):
        self.draft.write_text("")
        before = self.published()
        self.build("second build")
        self.assertNotEqual(self.run_steps(), 0)
        self.assertEqual(self.published(), before)


if __name__ == "__main__":
    unittest.main()
