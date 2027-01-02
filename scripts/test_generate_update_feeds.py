import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("feeds", Path(__file__).with_name("generate-update-feeds.py"))
feeds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(feeds)

class FeedPublicationTests(unittest.TestCase):
    def test_release_notes_select_only_matching_version(self):
        changelog = "## [0.8.0](https://example.test)\n### Fixed\n* Keep **working** [#12](https://example.test/12)\n## [0.7.0]\nOld notes\n"
        notes = feeds.release_notes(changelog, "0.8.0")
        self.assertIn("Keep working #12", notes)
        self.assertNotIn("Old notes", notes)
        self.assertEqual(feeds.release_notes(changelog, "0.9.0"), "")
        bounded = feeds.release_notes("## 0.8.0\n" + "é" * 4000, "0.8.0")
        self.assertLessEqual(len(bounded.encode()), 3500)

    def test_requires_stable_version_and_signing_key(self):
        with self.assertRaisesRegex(ValueError, "stable"):
            feeds.generate(Path("missing"), Path("missing"), Path("missing"), "0.7.0-beta", "key")
        with self.assertRaisesRegex(ValueError, "SPARKLE_PRIVATE_KEY"):
            feeds.generate(Path("missing"), Path("missing"), Path("missing"), "0.7.0", "")

    def test_checks_every_package_before_generating_any_feed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            names = ["oars-v0.7.0-" + suffix for suffix in ("macos.zip", "macos-x86_64.zip", "linux-x86_64.tar.gz")]
            digest = hashlib.sha256(b"original").hexdigest()
            for name in names:
                (root / name).write_bytes(b"original")
            (root / names[-1]).write_bytes(b"changed")
            (root / "SHA256SUMS").write_text("".join(f"{digest}  {name}\n" for name in names))
            output = root / "feeds"
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                feeds.generate(root, root, output, "0.7.0", "not-a-real-key")
            self.assertFalse(output.exists())

    def test_native_feed_lists_every_package_with_its_digest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            names = [f"oars-native-v0.7.0-{suffix}" for suffix in feeds.NATIVE_PACKAGES]
            for name in names:
                (root / name).write_bytes(name.encode())
            sums = {name: hashlib.sha256(name.encode()).hexdigest() for name in names}
            payload = json.loads(feeds.native_payload(root, sums, "0.7.0", "notes"))
            self.assertEqual([item["name"] for item in payload["assets"]], names)
            self.assertEqual(payload["assets"][0], {"name": names[0], "size": len(names[0]), "sha256": sums[names[0]]})
            self.assertEqual((payload["schema_version"], payload["version"]), (1, "0.7.0"))

    def test_rejects_ambiguous_checksum_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "SHA256SUMS").write_text("a  app.zip\nb  app.zip\n")
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                feeds.generate(root, root, root / "feeds", "0.7.0", "not-a-real-key")

if __name__ == "__main__":
    unittest.main()
