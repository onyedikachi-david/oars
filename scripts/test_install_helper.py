"""Run the native app's POSIX install helper against throwaway installs."""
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
        self.lock = self.app / ".oars-update.lock"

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
               "OARS_UPDATE_VERSION": "9.9.9", "OARS_UPDATE_RELAUNCH": "0", **extra}
        helper = subprocess.Popen(["/bin/sh", "-c", HELPER.read_text()], env=env, stderr=subprocess.DEVNULL)
        self.addCleanup(lambda: helper.poll() is None and (helper.kill(), helper.wait()))
        return helper

    def shim(self, name, body):
        """Put a wrapper for one command first on PATH.

        Wrappers that wait also watch the test folder, so a failed test leaves none running.
        """
        directory = self.root / f"shim-{name}"
        directory.mkdir()
        real = subprocess.check_output(["/bin/sh", "-c", f"command -v {name}"], text=True).strip()
        (directory / name).write_text(f'#!/bin/sh\n{body}\nexec {real} "$@"\n')
        (directory / name).chmod(0o755)
        return f"{directory}:{os.environ['PATH']}"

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

    def test_late_stale_lock_check_cannot_remove_a_new_lock(self):
        self.pack({"bin/oars-native": "new"})
        self.lock.symlink_to(DEAD_PID)
        late_ready, late_go = self.root / "late-ready", self.root / "late-go"
        first_ready, first_go = self.root / "first-ready", self.root / "first-go"
        # The late helper has seen the dead owner and pauses before acting on it.
        late_path = self.shim("ln", f'''case "$3" in *.lock.{DEAD_PID})
    : >"{late_ready}"; while [ -d "{self.root}" ] && [ ! -e "{late_go}" ]; do sleep 0.01; done ;; esac''')
        # The first helper pauses while it holds the lock.
        first_path = self.shim("tar", f': >"{first_ready}"; while [ -d "{self.root}" ] && [ ! -e "{first_go}" ]; do sleep 0.01; done')
        late = self.start(PATH=late_path)
        wait_for(late_ready)
        first = self.start(PATH=first_path)
        wait_for(first_ready)
        late_go.touch()
        time.sleep(0.5)
        self.assertEqual(os.readlink(self.lock), str(first.pid))
        self.assertIsNone(late.poll())
        first_go.touch()
        self.assertEqual((first.wait(30), late.wait(30)), (0, 0))
        self.assertEqual((self.app / "bin/oars-native").read_text(), "new")
        self.assertEqual([p.name for p in self.app.iterdir()], ["bin"])


if __name__ == "__main__":
    unittest.main()
