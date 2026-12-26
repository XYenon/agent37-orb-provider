import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
REAL_SLEEP = shutil.which("sleep")


class OrbEntrypointTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.home = self.base / "home"
        self.home.mkdir()
        self.mount = self.base / "mount"
        self.mount.mkdir()
        self.cache_root = self.base / "cache-root"
        (self.cache_root / "hooks").mkdir(parents=True)
        shutil.copyfile(ROOT / "bootstrap-cache.sh", self.cache_root / "bootstrap-cache.sh")
        self.hook_marker = self.base / "hooks.log"
        self.hook_done = self.base / "hooks.done"
        self.sleep_marker = self.base / "sleep.log"
        (self.cache_root / "hooks/post-image-update.sh").write_text(
            f'#!/bin/sh\necho image-update >>"{self.hook_marker}"\n')
        (self.cache_root / "hooks/post-restart.sh").write_text(
            f'#!/bin/sh\necho restart >>"{self.hook_marker}"\ntouch "{self.hook_done}"\n')
        bin_dir = self.base / "bin"
        bin_dir.mkdir()
        sleep = bin_dir / "sleep"
        sleep.write_text(
            f'#!/bin/sh\necho "sleep $*" >>"{self.sleep_marker}"\n'
            f'while [ ! -f "{self.hook_done}" ]; do {REAL_SLEEP} 0.05; done\n')
        sleep.chmod(0o755)
        self.env = dict(
            os.environ,
            HOME=str(self.home),
            ORB_MOUNT_PATH=str(self.mount),
            ORB_CACHE_DIRS=".cache\n.npm",
            AGENT37_ORB_CACHE_ROOT=str(self.cache_root),
            AGENT37_RUNTIME_IMAGE_REF="image-1",
            PATH=f"{bin_dir}:{os.environ['PATH']}",
        )

    def run_entrypoint(self, **env):
        self.hook_done.unlink(missing_ok=True)
        result = subprocess.run(
            ["/bin/sh", ROOT / "orb-entrypoint.sh"],
            env=dict(self.env, **env), capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_entrypoint_relocates_caches_runs_hooks_and_execs_sleep(self):
        old = self.home / ".cache" / "old"
        old.parent.mkdir(parents=True)
        old.write_text("stale")
        self.run_entrypoint()
        self.assertEqual(os.readlink(self.home / ".cache"),
                         str(self.mount / ".orb-cache" / ".cache"))
        self.assertEqual(old.read_text(), "stale")
        self.assertEqual(os.readlink(self.home / ".agent37"),
                         str(self.mount / ".agent37"))
        self.assertTrue((self.mount / ".agent37/hooks/post-restart.sh").is_file())
        self.assertEqual((self.mount / ".agent37/hooks/.last-image-ref").read_text().strip(),
                         "image-1")
        self.assertEqual(self.hook_marker.read_text().splitlines(),
                         ["image-update", "restart"])
        self.assertEqual(self.sleep_marker.read_text().splitlines(), ["sleep infinity"])

    def test_image_update_hook_runs_only_when_image_ref_changes(self):
        self.run_entrypoint()
        self.run_entrypoint()
        self.assertEqual(self.hook_marker.read_text().splitlines(),
                         ["image-update", "restart", "restart"])
        self.run_entrypoint(AGENT37_RUNTIME_IMAGE_REF="image-2")
        self.assertEqual(self.hook_marker.read_text().splitlines(),
                         ["image-update", "restart", "restart", "image-update", "restart"])
        self.assertEqual((self.mount / ".agent37/hooks/.last-image-ref").read_text().strip(),
                         "image-2")

    def test_mount_cache_dirs_overrides_initial_environment(self):
        (self.mount / ".orb-cache").mkdir(parents=True)
        (self.mount / ".orb-cache/cache_dirs").write_text(".npm\n")
        (self.home / ".cache").mkdir()
        (self.home / ".npm").mkdir()
        self.run_entrypoint()
        self.assertFalse((self.home / ".cache").is_symlink())
        self.assertEqual(os.readlink(self.home / ".npm"),
                         str(self.mount / ".orb-cache" / ".npm"))

    def test_existing_hooks_directory_is_merged_into_mount(self):
        existing = self.home / ".agent37" / "hooks"
        existing.mkdir(parents=True)
        custom_hook = (
            f'#!/bin/sh\necho custom >>"{self.hook_marker}"\ntouch "{self.hook_done}"\n')
        (existing / "post-restart.sh").write_text(custom_hook)
        self.run_entrypoint()
        self.assertEqual(os.readlink(self.home / ".agent37"),
                         str(self.mount / ".agent37"))
        self.assertEqual((self.mount / ".agent37/hooks/post-restart.sh").read_text(),
                         custom_hook)
        self.assertEqual(self.hook_marker.read_text().splitlines(),
                         ["image-update", "custom"])

    def test_hook_copy_failure_preserves_complete_file_on_retry(self):
        hook = self.home / ".agent37/hooks/custom.sh"
        hook.parent.mkdir(parents=True)
        content = "#" * 32768
        hook.write_text(content)
        cp = self.base / "bin/cp"
        cp.write_text('#!/bin/sh\nulimit -f 1\nexec /bin/cp "$@"\n')
        cp.chmod(0o755)
        result = self.run_entrypoint()
        self.assertIn("cannot copy", result.stderr)
        self.assertEqual(hook.read_text(), content)
        self.assertFalse((self.mount / ".agent37/hooks/custom.sh").exists())
        cp.unlink()
        self.run_entrypoint()
        self.assertEqual((self.mount / ".agent37/hooks/custom.sh").read_text(), content)

    def test_hooks_run_in_background_after_sleep_starts(self):
        hooks = self.mount / ".agent37" / "hooks"
        hooks.mkdir(parents=True)
        (hooks / "post-restart.sh").write_text(
            f'#!/bin/sh\nwhile [ ! -f "{self.sleep_marker}" ]; do {REAL_SLEEP} 0.05; done\n'
            f'echo restart >>"{self.hook_marker}"\ntouch "{self.hook_done}"\n')
        self.run_entrypoint()
        self.assertEqual(self.hook_marker.read_text().splitlines(),
                         ["image-update", "restart"])
        self.assertEqual(self.sleep_marker.read_text().splitlines(), ["sleep infinity"])


if __name__ == "__main__":
    unittest.main()
