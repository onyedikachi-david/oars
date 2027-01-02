"""Run the native app's POSIX install helper against throwaway installs."""
import fcntl
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import time
import unittest

HELPER = Path(__file__).resolve().parents[1] / "app/native/src/core/update_install/install.sh"
# Above the largest pid Linux allows, so never a running process.
DEAD_PID = "4194999"


def wait_for(path):
    deadline = time.monotonic() + 10
    while not path.exists():
        if time.monotonic() > deadline:
            raise AssertionError(f"Timed out waiting for {path.name}")
        time.sleep(0.01)


class InstallHelperTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / "app"
        self.updates = self.root / "updates"
        self.updates.mkdir()
        (self.app / "bin").mkdir(parents=True)
        (self.app / "bin/oars-native").write_text("old")
        (self.app / "bin/user-script").write_text("mine")
        self.package = self.updates / "package.tar.gz"

    def pack(self, files):
        source = self.root / "source/oars-native-linux"
        for name, text in files.items():
            path = source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            path.chmod(0o755)
        with tarfile.open(self.package, "w:gz") as archive:
            archive.add(source, "oars-native-linux")

    def start(self, **extra):
        env = {**os.environ, "OARS_UPDATE_PID": DEAD_PID, "OARS_UPDATE_KIND": "linux_dir",
               "OARS_UPDATE_FILE": str(self.package), "OARS_UPDATE_TARGET": str(self.app),
               "OARS_UPDATE_EXE": str(self.app / "bin/oars-native"), "OARS_UPDATE_DIR": str(self.updates),
               "OARS_UPDATE_VERSION": "9.9.9", "OARS_UPDATE_RELAUNCH": "0", "OARS_UPDATE_LOCKED": "1", **extra}
        # As Oars does: hand the locked install folder over as stdin.
        lock = self.lock() if env["OARS_UPDATE_LOCKED"] == "1" else None
        helper = subprocess.Popen(["/bin/sh", "-c", HELPER.read_text()], env=env,
                                  stdin=subprocess.DEVNULL if lock is None else lock, stderr=subprocess.DEVNULL)
        if lock is not None:
            os.close(lock)
        self.addCleanup(lambda: helper.poll() is None and (helper.kill(), helper.wait()))
        return helper

    def lock(self):
        """Lock the install folder, or raise BlockingIOError if it is locked."""
        folder = os.open(self.app, os.O_RDONLY)
        try:
            fcntl.flock(folder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(folder)
            raise
        return folder

    def test_update_keeps_files_the_package_does_not_ship(self):
        self.pack({"bin/oars-native": "new", "README.txt": "readme"})
        self.assertEqual(self.start().wait(30), 0)
        self.assertEqual((self.app / "bin/oars-native").read_text(), "new")
        self.assertEqual((self.app / "bin/user-script").read_text(), "mine")
        self.assertEqual(sorted(p.name for p in self.app.iterdir()), ["README.txt", "bin"])
        self.assertEqual(list(self.updates.iterdir()), [])

    def test_failed_update_restores_every_file(self):
        self.pack({"bin/oars-native": "new", "added": "a", "blocked/file": "b"})
        (self.app / "blocked").write_text("a file where the package needs a folder")
        self.assertEqual(self.start().wait(30), 1)
        self.assertEqual((self.app / "bin/oars-native").read_text(), "old")
        self.assertEqual(sorted(p.name for p in self.app.iterdir()), ["bin", "blocked"])
        self.assertEqual((self.updates / "install-failed").read_text(), "9.9.9")

    def test_reopened_app_does_not_keep_the_install_lock(self):
        opened = self.root / "opened"
        self.pack({"bin/oars-native": f'#!/bin/sh\n: >"{opened}"\nexec sleep 2\n'})
        self.assertEqual(self.start(OARS_UPDATE_RELAUNCH="1").wait(30), 0)
        wait_for(opened)
        os.close(self.lock())

    def test_helper_without_the_lock_only_reopens_the_app(self):
        opened = self.root / "opened"
        self.pack({"bin/oars-native": "new"})
        old = f'#!/bin/sh\n: >"{opened}"\n'
        (self.app / "bin/oars-native").write_text(old)
        (self.app / "bin/oars-native").chmod(0o755)
        waiting = self.start(OARS_UPDATE_LOCKED="0", OARS_UPDATE_RELAUNCH="1")
        time.sleep(0.5)
        self.assertIsNone(waiting.poll())
        self.assertFalse(opened.exists())
        # The helper with the lock removes the package when it is done.
        self.package.unlink()
        self.assertEqual(waiting.wait(30), 0)
        wait_for(opened)
        self.assertEqual((self.app / "bin/oars-native").read_text(), old)


if __name__ == "__main__":
    unittest.main()
