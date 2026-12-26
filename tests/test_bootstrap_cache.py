import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "bootstrap-cache.sh"


class BootstrapCacheTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.home = self.base / "home"
        self.home.mkdir()
        self.mount = self.base / "mount"
        self.mount.mkdir()
        self.env = dict(os.environ, HOME=str(self.home))

    def run_script(self, *dirs, mount=None):
        result = subprocess.run(
            ["sh", SCRIPT, str(self.mount if mount is None else mount), *dirs],
            env=self.env, capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_relocates_cache_dirs_and_preserves_old_content(self):
        old = self.home / ".cache" / "go-build" / "old"
        old.parent.mkdir(parents=True)
        old.write_text("stale")
        self.run_script(".cache", ".npm")
        self.assertTrue((self.home / ".cache").is_symlink())
        self.assertEqual(os.readlink(self.home / ".cache"),
                         str(self.mount / ".orb-cache" / ".cache"))
        self.assertTrue((self.mount / ".orb-cache" / ".npm").is_dir())
        self.assertEqual((self.mount / ".orb-cache/.cache/go-build/old").read_text(), "stale")
        (self.home / ".cache" / "fresh").write_text("data")
        self.assertEqual((self.mount / ".orb-cache" / ".cache" / "fresh").read_text(), "data")

    def test_rustup_preserves_settings_and_toolchains_across_image_updates(self):
        rustup = self.home / ".rustup"
        compiler = rustup / "toolchains/stable/bin/rustc"
        compiler.parent.mkdir(parents=True)
        compiler.write_text("stable")
        (rustup / "settings.toml").write_text('default_toolchain = "stable"')
        dest = self.mount / ".orb-cache/.rustup"
        self.run_script(".rustup")
        self.assertEqual(os.readlink(rustup), str(dest))
        self.assertEqual((dest / "settings.toml").read_text(), 'default_toolchain = "stable"')
        self.assertEqual(compiler.read_text(), "stable")

        rustup.unlink()
        rustup.mkdir()
        (rustup / "settings.toml").write_text("image defaults")
        (rustup / "update-hashes").mkdir()
        self.run_script(".rustup")
        self.assertEqual((rustup / "settings.toml").read_text(), 'default_toolchain = "stable"')
        self.assertEqual(compiler.read_text(), "stable")
        self.assertTrue((dest / "update-hashes").is_dir())

    def test_failed_copy_can_be_retried_without_reusing_partial_files(self):
        repo = self.home / ".m2/repository"
        repo.mkdir(parents=True)
        (repo / "local.jar").write_text("complete")
        dest = self.mount / ".orb-cache/.m2/repository"
        dest.mkdir(parents=True)
        (dest / "mounted.jar").write_text("kept")
        cp = self.base / "cp"
        cp.write_text('#!/bin/sh\nmkdir -p "$3"\necho partial > "$3/local.jar"\nexit 1\n')
        cp.chmod(0o755)
        self.env["PATH"] = f"{self.base}:{self.env['PATH']}"
        result = self.run_script(".m2/repository", ".npm")
        self.assertIn("cannot copy", result.stderr)
        self.assertFalse(repo.is_symlink())
        self.assertEqual((repo / "local.jar").read_text(), "complete")
        self.assertTrue((self.home / ".npm").is_symlink())
        cp.unlink()
        self.run_script(".m2/repository")
        self.assertTrue(repo.is_symlink())
        self.assertEqual((dest / "local.jar").read_text(), "complete")
        self.assertEqual((dest / "mounted.jar").read_text(), "kept")

    def test_failed_merge_and_link_do_not_publish_stale_files_on_retry(self):
        src = self.home / ".cache"
        dest = self.mount / ".orb-cache/.cache"
        src.mkdir()
        dest.mkdir(parents=True)
        (dest / "existing").write_text("mounted")
        (src / "settings").write_text("old")
        (src / "existing").mkdir()
        self.assertIn("cannot copy", self.run_script(".cache").stderr)
        self.assertFalse((dest / "settings").exists())
        (src / "existing").rmdir()
        (src / "settings").write_text("changed")
        ln = self.base / "ln"
        ln.write_text("#!/bin/sh\nexit 1\n")
        ln.chmod(0o755)
        self.env["PATH"] = f"{self.base}:{self.env['PATH']}"
        self.assertIn("cannot link", self.run_script(".cache").stderr)
        self.assertFalse(src.is_symlink())
        self.assertFalse((dest / "settings").exists())
        ln.unlink()
        (src / "settings").write_text("latest")
        self.run_script(".cache")
        self.assertTrue(src.is_symlink())
        self.assertEqual((dest / "settings").read_text(), "latest")
        self.assertEqual((dest / "existing").read_text(), "mounted")

    def test_relocation_is_idempotent_and_keeps_target_content(self):
        self.run_script(".cache")
        (self.home / ".cache" / "kept").write_text("data")
        result = self.run_script(".cache")
        self.assertTrue((self.home / ".cache").is_symlink())
        self.assertEqual((self.mount / ".orb-cache" / ".cache" / "kept").read_text(), "data")
        self.assertNotIn("cache relocated:", result.stdout)

    def test_manual_symlink_into_mount_is_left_alone(self):
        manual = self.mount / "manual-cache"
        manual.mkdir()
        (manual / "kept").write_text("data")
        (self.home / ".cache").symlink_to(manual)
        self.run_script(".cache")
        self.assertEqual(os.readlink(self.home / ".cache"), str(manual))
        self.assertEqual((self.home / ".cache" / "kept").read_text(), "data")
        self.assertFalse((self.mount / ".orb-cache" / ".cache").exists())

    def test_symlink_outside_mount_is_preserved(self):
        outside = self.base / "outside"
        outside.mkdir()
        (outside / "old").write_text("data")
        (self.home / ".cache").symlink_to(outside)
        self.run_script(".cache")
        self.assertEqual(os.readlink(self.home / ".cache"), str(outside))
        self.assertEqual((outside / "old").read_text(), "data")

    def test_nested_entries_do_not_create_self_links(self):
        self.run_script(".cache", ".cache/go-build", ".cache/foo/bar")
        nested = self.home / ".cache/foo/bar"
        self.assertFalse(nested.is_symlink())
        nested.mkdir(parents=True, exist_ok=True)
        self.assertTrue((self.home / ".cache").is_symlink())
        self.assertFalse((self.home / ".cache" / "go-build").is_symlink())
        self.run_script(".cache/go-build", ".cache")
        self.assertTrue((self.home / ".cache").is_symlink())
        self.assertFalse((self.home / ".cache" / "go-build").is_symlink())
        (self.home / ".cache" / "go-build").mkdir(exist_ok=True)
        (self.home / ".cache" / "go-build" / "file").write_text("data")
        self.assertEqual((self.mount / ".orb-cache" / ".cache" / "go-build" / "file").read_text(), "data")

    def test_paths_with_spaces_are_relocated(self):
        self.run_script("my cache")
        self.assertEqual(os.readlink(self.home / "my cache"),
                         str(self.mount / ".orb-cache" / "my cache"))

    def test_missing_mount_and_file_paths_are_skipped(self):
        result = self.run_script(".cache", mount=self.base / "missing")
        self.assertIn("mount path", result.stderr)
        self.assertFalse((self.home / ".cache").exists())

        file_path = self.home / "plain-file"
        file_path.write_text("data")
        result = self.run_script(".cache", "plain-file", "..", "//etc")
        self.assertIn("plain-file is not a directory", result.stderr)
        self.assertIn("invalid path ..", result.stderr)
        self.assertIn("invalid path //etc", result.stderr)
        self.assertTrue(file_path.is_file())
        self.assertFalse(file_path.is_symlink())
        self.assertTrue((self.home / ".cache").is_symlink())

    def test_absolute_paths_preserve_and_merge_existing_contents(self):
        sys_dir = self.base / "sysdir"
        sys_dir.mkdir()
        (sys_dir / "new").write_text("from source")
        dest = self.mount / ".orb-cache" / str(sys_dir).lstrip("/")
        dest.mkdir(parents=True)
        (dest / "old").write_text("kept")
        (dest / "new").write_text("from target")
        self.run_script(str(sys_dir))
        self.assertEqual(os.readlink(sys_dir), str(dest))
        self.assertEqual((dest / "old").read_text(), "kept")
        self.assertEqual((dest / "new").read_text(), "from target")
        self.assertEqual((sys_dir / "old").read_text(), "kept")
        self.assertEqual((sys_dir / "new").read_text(), "from target")

    def test_absolute_path_is_left_alone_when_already_linked(self):
        sys_dir = self.base / "sysdir"
        manual = self.mount / "manual-system"
        manual.mkdir()
        (manual / "kept").write_text("data")
        sys_dir.symlink_to(manual)
        self.run_script(str(sys_dir))
        self.assertEqual(os.readlink(sys_dir), str(manual))
        self.assertEqual((sys_dir / "kept").read_text(), "data")


if __name__ == "__main__":
    unittest.main()
