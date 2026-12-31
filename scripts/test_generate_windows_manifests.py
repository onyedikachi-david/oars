import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import zipfile


SCRIPT_PATH = Path(__file__).resolve().parent / "generate-windows-manifests.py"
SPEC = importlib.util.spec_from_file_location("generate_windows_manifests", SCRIPT_PATH)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(MOD)


class WindowsManifestTests(unittest.TestCase):
    def test_generates_winget_and_scoop_for_x64_and_arm64(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            assets = root / "assets"
            out = root / "out"
            bucket = root / "bucket" / "oars.json"
            assets.mkdir()

            files = {
                "oars-native-v0.8.0-windows-x86_64.zip": b"zip-x64",
                "oars-native-v0.8.0-windows-arm64.zip": b"zip-arm64",
                "oars-native-v0.8.0-windows-x86_64-setup.exe": b"exe-x64",
                "oars-native-v0.8.0-windows-arm64-setup.exe": b"exe-arm64",
            }
            sums = []
            for name, payload in files.items():
                (assets / name).write_bytes(payload)
                sums.append(f"{hashlib.sha256(payload).hexdigest()}  {name}")
            (assets / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")

            produced = MOD.generate(assets, out, "v0.8.0", bucket_out=bucket)
            self.assertTrue(produced["scoop"].exists())
            self.assertTrue(produced["bucket"].exists())
            self.assertTrue(produced["winget_zip"].exists())

            scoop = json.loads(bucket.read_text(encoding="utf-8"))
            self.assertEqual(scoop["version"], "0.8.0")
            self.assertEqual(scoop["architecture"]["64bit"]["hash"], hashlib.sha256(b"zip-x64").hexdigest())
            self.assertEqual(scoop["architecture"]["arm64"]["hash"], hashlib.sha256(b"zip-arm64").hexdigest())
            self.assertEqual(scoop["extract_dir"], "oars-native-windows")
            self.assertIn("oars-native-v$version-windows-x86_64.zip", scoop["autoupdate"]["architecture"]["64bit"]["url"])

            with zipfile.ZipFile(produced["winget_zip"], "r") as zf:
                names = set(zf.namelist())
                self.assertIn("manifests/o/Oars/Oars/0.8.0/Oars.Oars.yaml", names)
                self.assertIn("manifests/o/Oars/Oars/0.8.0/Oars.Oars.locale.en-US.yaml", names)
                self.assertIn("manifests/o/Oars/Oars/0.8.0/Oars.Oars.installer.yaml", names)
                installer = zf.read("manifests/o/Oars/Oars/0.8.0/Oars.Oars.installer.yaml").decode("utf-8")
                self.assertIn("InstallerType: nullsoft", installer)
                self.assertIn("Architecture: x64", installer)
                self.assertIn("Architecture: arm64", installer)
                self.assertIn(hashlib.sha256(b"exe-x64").hexdigest().upper(), installer)
                self.assertIn(hashlib.sha256(b"exe-arm64").hexdigest().upper(), installer)

    def test_rejects_checksum_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            assets = root / "assets"
            out = root / "out"
            assets.mkdir()
            (assets / "oars-native-v0.8.0-windows-x86_64.zip").write_bytes(b"actual")
            (assets / "oars-native-v0.8.0-windows-x86_64-setup.exe").write_bytes(b"exe")
            (assets / "SHA256SUMS").write_text(
                "0" * 64 + "  oars-native-v0.8.0-windows-x86_64.zip\n",
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                MOD.generate(assets, out, "0.8.0")


if __name__ == "__main__":
    unittest.main()
