import fcntl
import json
import os
import subprocess
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs


ROOT = Path(__file__).resolve().parents[1]
ORB = "amp-01234567-89ab-4000-8000-0123456789ab"
THREAD = "T-" + ORB[4:]
INSTANCE = "abcd123456"


class CleanupTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.state = self.base / "agent37-orb-provider" / "cleanup"
        self.config = self.base / "agent37-orb-provider" / "config.json"
        self.config.parent.mkdir()
        self.runtime = self.base / "runtime"
        self.env = dict(os.environ, HOME=folder.name, XDG_CONFIG_HOME=folder.name,
                        XDG_STATE_HOME=folder.name, XDG_RUNTIME_DIR=str(self.runtime))
        self.env.pop("RUNTIME_DIRECTORY", None)
        self.env.pop("STATE_DIRECTORY", None)
        self.env["AMP_M2M_CLIENT_SECRET"] = "fake & secret"
        self.instance = {"id": INSTANCE, "status": "stopped", "mount_path": "/home/user/workspace", "metadata": {
            "amp_orb_id": ORB,
        }}
        self.list_status = None
        self.archived = True
        self.amp_status = 200
        self.archive_answers = []
        self.before_metadata = lambda: None
        self.before_exec = lambda: None
        self.raw_instance_list = None
        now = datetime.now(timezone.utc)
        self.updated = (now - timedelta(days=8)).isoformat(timespec="milliseconds")
        self.recent_update = (now - timedelta(days=6)).isoformat(timespec="milliseconds")
        self.update_answers = []
        self.delete_status = 200
        self.deletes = []
        self.starts = []
        self.created = []
        self.create_keys = []
        self.drop_create_response = False
        self.pid = 12345
        self.execs = []
        self.resizes = []
        self.oauth_requests = []
        test = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def reply(self, status, data):
                self.send_response(status)
                self.end_headers()
                try:
                    self.wfile.write(data if isinstance(data, bytes) else json.dumps(data).encode())
                except (BrokenPipeError, ConnectionResetError):
                    # The lock-budget test deliberately lets the client time out.
                    pass

            def do_GET(self):
                if self.path == "/api/v2/threads/" + THREAD + "/metadata":
                    if self.headers.get("Authorization") != "Bearer workspace-token":
                        return self.reply(401, {})
                    test.before_metadata()
                    archived = test.archive_answers.pop(0) if test.archive_answers else test.archived
                    updated = test.update_answers.pop(0) if test.update_answers else test.updated
                    return self.reply(test.amp_status, {
                        "id": THREAD, "archived": archived, "updatedAt": updated,
                    })
                if self.headers.get("Authorization") != "Bearer agent37-test-key":
                    return self.reply(401, {})
                if self.path == "/v1/instances":
                    if test.raw_instance_list is not None:
                        return self.reply(200, test.raw_instance_list)
                    instances = [test.instance] if test.instance else []
                    if instances and test.list_status:
                        instances = [dict(test.instance, status=test.list_status)]
                    return self.reply(200, {"data": instances})
                if self.path == "/v1/instances/" + INSTANCE:
                    return self.reply(200, test.instance) if test.instance else self.reply(404, {})
                self.reply(404, {})

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                if self.path == "/oauth2/token":
                    test.oauth_requests.append(parse_qs(body.decode()))
                    return self.reply(200, {"access_token": "workspace-token"})
                if self.path == "/v1/instances":
                    test.create_keys.append(self.headers.get("Idempotency-Key"))
                    test.created.append(json.loads(body))
                    if test.drop_create_response:
                        test.drop_create_response = False
                        self.close_connection = True
                        return
                    test.instance = dict(test.created[-1], id=INSTANCE, status="running")
                    return self.reply(200 if len(test.created) > 1 else 201, test.instance)
                if self.path.endswith("/start"):
                    test.starts.append(self.path)
                    test.instance["status"] = "running"
                    return self.reply(200, {})
                if self.path.endswith("/exec"):
                    test.execs.append(json.loads(body)["command"])
                    test.before_exec()
                    if json.loads(body).get("background"):
                        return self.reply(200, {"pid": test.pid})
                    return self.reply(200, {"exit_code": 0, "stdout": "/dev/vda 2097152 2000000 97152 96% /workspace\n"})
                if self.path.endswith("/resize"):
                    test.resizes.append(json.loads(body))
                    return self.reply(200, {})
                self.reply(404, {})

            def do_DELETE(self):
                test.deletes.append(self.path)
                if test.delete_status == 200:
                    test.instance = None
                self.reply(test.delete_status, {})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        self.write_config()

    def write_config(self, **options):
        cleanup = {
            "amp_base": self.url,
            "m2m_token_url": self.url + "/oauth2/token",
            "mode": "workspace",
            "m2m_client_id": "client-test",
        }
        cleanup.update(options)
        self.config.write_text(json.dumps({
            "api_base": self.url, "exec_base": self.url,
            "agent37_api_key": "agent37-test-key", "cleanup": cleanup,
        }))

    def run_script(self, script, success=True, **env):
        result = subprocess.run(
            ["bash", ROOT / script], env=dict(self.env, **env), capture_output=True,
            text=True, timeout=15,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def scan(self):
        return self.run_script("cleanup.sh")

    def spawn(self):
        return self.run_script("dispatch.sh", ORB_OPERATION="spawn", ORB_ID=ORB,
                               ORB_TOKEN="test-orb-token",
                               RUNTIME_DIRECTORY=str(self.runtime / "agent37-orb-provider"))

    def test_workspace_reclaims_expired_disk_on_first_scan_and_spawn_recreates(self):
        self.scan()
        self.assertEqual(self.oauth_requests[0], {
            "grant_type": ["client_credentials"], "client_id": ["client-test"],
            "client_secret": ["fake & secret"], "scope": ["amp.api:threads.meta:read"],
        })
        self.assertEqual(self.deletes, [f"/v1/instances/{INSTANCE}"])
        self.assertFalse(self.state.exists())
        self.spawn()
        self.assertEqual(self.starts, [])
        self.assertEqual(self.created[0]["metadata"], {"amp_orb_id": ORB})
        defaults = json.loads((ROOT / "config.example.json").read_text())["cache_dirs"]
        self.assertEqual(self.created[0]["env"], {"ORB_MOUNT_PATH": "/home/user/workspace",
                                              "ORB_CACHE_DIRS": "\n".join(defaults)})

    def test_create_reuses_key_and_body_after_lost_response(self):
        self.instance = None
        self.drop_create_response = True
        self.update_config(cache_dirs=[])
        self.spawn()
        self.assertEqual(self.create_keys, [ORB, ORB])
        self.assertEqual(self.created[0], self.created[1])
        self.assertEqual(self.created[0]["env"]["ORB_CACHE_DIRS"], "")

    def test_unarchived_or_locked_instance_is_retained(self):
        self.archived = False
        self.scan()
        self.assertEqual(self.deletes, [])
        self.archived = True
        lock_path = self.runtime / "agent37-orb-provider" / f"{ORB}.lock"
        lock_path.parent.mkdir(parents=True)
        with lock_path.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn("Orb lock busy", self.scan())
        self.assertEqual(self.deletes, [])

    def test_recent_and_invalid_update_times_are_retained(self):
        self.updated = self.recent_update
        self.scan()
        self.assertEqual(self.deletes, [])
        self.updated = "8 days ago"
        self.assertIn("invalid thread update timestamp", self.scan())
        self.assertEqual(self.deletes, [])

    def test_unconfirmed_delete_allows_spawn_and_next_scan_checks_instance(self):
        self.delete_status = 503
        self.assertIn("delete outcome unknown (503)", self.scan())
        self.assertFalse(self.state.exists())
        self.spawn()
        self.assertEqual(self.starts, [f"/v1/instances/{INSTANCE}/start"])
        self.scan()
        self.assertEqual(self.deletes, [f"/v1/instances/{INSTANCE}"])
        self.instance["status"] = "stopped"
        self.delete_status = 200
        self.scan()
        self.assertEqual(self.deletes, [f"/v1/instances/{INSTANCE}"] * 2)

    def test_non_amp_instances_and_unknown_archive_are_retained(self):
        self.amp_status = 404
        self.scan()
        self.assertEqual(self.deletes, [])
        self.amp_status = 200
        self.instance["metadata"] = None
        self.scan()
        self.assertEqual(self.deletes, [])

    def test_partial_m2m_config_does_not_fall_back_to_cli(self):
        self.write_config(m2m_client_id=None)
        self.assertIn("configure cleanup.m2m_client_id and AMP_M2M_CLIENT_SECRET",
                      self.run_script("cleanup.sh", success=False))
        self.assertEqual(self.oauth_requests, [])

    def test_archive_and_update_time_are_checked_again_after_candidate_selection(self):
        self.archive_answers = [True, False]
        self.scan()
        self.assertEqual(self.archive_answers, [])
        self.assertEqual(self.deletes, [])
        self.update_answers = [self.updated, self.recent_update]
        self.scan()
        self.assertEqual(self.update_answers, [])
        self.assertEqual(self.deletes, [])

    def test_instance_that_wakes_during_final_archive_lookup_is_retained(self):
        self.instance["status"] = "sleeping"
        lookups = iter(("sleeping", "running"))

        def wake_on_second_lookup():
            self.instance["status"] = next(lookups)

        self.before_metadata = wake_on_second_lookup
        self.assertIn("instance is running", self.scan())
        self.assertEqual(self.deletes, [])

    def test_observation_leaves_lock_free_and_final_lookup_obeys_lock_budget(self):
        config = json.loads(self.config.read_text())
        self.config.write_text(json.dumps(dict(config, lock_wait_seconds=1, api_timeout_seconds=3)))
        lock_path = self.runtime / "agent37-orb-provider" / f"{ORB}.lock"
        lock_path.parent.mkdir(parents=True)
        lock_states = []
        release_lookup = threading.Event()

        def check_lock():
            with lock_path.open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    lock_states.append("locked")
                else:
                    lock_states.append("free")
            if len(lock_states) == 2:
                release_lookup.wait(2)

        self.before_metadata = check_lock
        try:
            self.assertIn("archive status not confirmed", self.scan())
            self.assertEqual(lock_states, ["free", "locked"])
            self.assertEqual(self.deletes, [])
            with lock_path.open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            release_lookup.set()

    def test_disk_grow_checks_running_state_before_exec(self):
        self.instance.update(template="amp-orb", resources={"cpu": 2, "memory": 4, "disk": 2})
        self.list_status = "running"
        self.instance["status"] = "sleeping"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.execs, [])
        self.instance["status"] = "running"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.resizes, [{"disk": 7}])

    def test_disk_grow_uses_instance_mount_and_shape_limit(self):
        self.instance.update(status="running", template="amp-orb", mount_path="/data volume")
        for kind, memory, expected in [("vm", 4, 60), ("performance", 4, 60), ("vm", 8, 63)]:
            self.instance.update(type=kind, resources={"cpu": 2, "memory": memory, "disk": 58})
            self.run_script("disk-grow.sh")
            self.assertIn("df -P -k '/data volume'", self.execs[-1])
            self.assertEqual(self.resizes[-1], {"disk": expected})
        del self.instance["mount_path"]
        self.run_script("disk-grow.sh")
        self.assertEqual(len(self.execs), 3)

    def test_slow_disk_exec_releases_orb_lock_without_resizing(self):
        config = json.loads(self.config.read_text())
        self.config.write_text(json.dumps(dict(config, lock_wait_seconds=1, api_timeout_seconds=3)))
        self.instance.update(status="running", template="amp-orb",
                             resources={"cpu": 2, "memory": 4, "disk": 2})
        release_exec = threading.Event()
        self.before_exec = lambda: release_exec.wait(2)
        try:
            self.assertIn("cannot read /home/user/workspace usage", self.run_script("disk-grow.sh"))
            self.assertEqual(len(self.execs), 1)
            self.assertEqual(self.resizes, [])
            self.spawn()
            self.assertEqual(self.created, [])
        finally:
            release_exec.set()

    def test_spawn_rejects_empty_and_multiple_instance_list_documents(self):
        for body in (b"", b'{"data":[]} {"data":[]}'):
            with self.subTest(body=body):
                self.raw_instance_list = body
                self.assertIn("invalid instance list", self.run_script(
                    "dispatch.sh", success=False, ORB_OPERATION="spawn", ORB_ID=ORB,
                    ORB_TOKEN="test-orb-token"))
                self.assertEqual(self.created, [])

    def update_config(self, **options):
        config = json.loads(self.config.read_text())
        config.update(options)
        self.config.write_text(json.dumps(config))

    def test_spawn_relocates_default_cache_dirs_through_the_mounted_disk(self):
        self.spawn()
        bootstrap = self.execs[0]
        self.assertIn("mkdir -p '/home/user/workspace/.orb-cache'", bootstrap)
        self.assertIn("sh /usr/local/lib/agent37-orb-cache/bootstrap-cache.sh", bootstrap)
        self.assertNotIn(".orb-cache/boot.sh", bootstrap)
        defaults = json.loads((ROOT / "config.example.json").read_text())["cache_dirs"]
        self.assertIn("set -- " + " ".join(f"'{path}'" for path in defaults), bootstrap)
        self.assertNotIn("link_cache_dir()", bootstrap)
        self.assertIn(": > '/home/user/.amp-bootstrap.log'", bootstrap)
        self.assertIn("exec amp orb bootstrap </dev/null >> '/home/user/.amp-bootstrap.log' 2>&1",
                      bootstrap)

    def test_background_check_waits_for_amp_and_rejects_zombies(self):
        self.spawn()
        proc = self.base / "proc" / str(self.pid)
        proc.mkdir(parents=True)
        check = self.execs[1].replace("/proc/", f"{self.base}/proc/")
        for state, args, code in [("S", b"sh\0-c\0exec amp orb bootstrap\0", 2),
                                  ("R", b"/usr/local/bin/amp\0orb\0bootstrap\0", 0),
                                  ("Z", b"amp\0orb\0bootstrap\0", 1)]:
            (proc / "stat").write_text(f"{self.pid} (amp) {state} 1 0")
            (proc / "cmdline").write_bytes(args)
            self.assertEqual(subprocess.run(["sh", "-c", check], capture_output=True).returncode, code)

    def test_background_start_requires_pid(self):
        self.pid = None
        result = self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                 ORB_ID=ORB, ORB_TOKEN="test-orb-token")
        self.assertIn("no valid pid", result)
        self.assertEqual(len(self.execs), 1)

    def test_spawn_skips_relocation_without_an_instance_mount(self):
        del self.instance["mount_path"]
        self.spawn()
        self.assertNotIn(".orb-cache", self.execs[0])
        self.assertIn("exec amp orb bootstrap", self.execs[0])

    def test_spawn_rejects_custom_templates(self):
        for template, mapping in [("other", {}), ("amp-orb", {"s": {"template": "other"}})]:
            self.update_config(template=template, orb_type_map=mapping)
            result = self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                     ORB_ID=ORB, ORB_TOKEN="test-orb-token", ORB_TYPE="s")
            self.assertIn("template must be amp-orb or amp-orb-arch", result)
            self.assertEqual(self.execs, [])

    def test_spawn_command_relocates_caches_when_executed(self):
        home = self.base / "orb-home"
        home.mkdir()
        mount = self.base / "orb-mount"
        mount.mkdir()
        log = self.base / "bootstrap.log"
        bin_dir = self.base / "bin"
        bin_dir.mkdir()
        amp = bin_dir / "amp"
        amp.write_text("#!/bin/sh\necho \"bootstrap $*\" >>\"$BOOTSTRAP_LOG\"\n")
        amp.chmod(0o755)
        old = home / ".cache" / "go-build" / "old"
        old.parent.mkdir(parents=True)
        old.write_text("stale")
        self.instance["mount_path"] = str(mount)
        self.update_config(mount_path=str(self.base / "different-mount"), bootstrap_log=str(log),
                           cache_dirs=[".cache", "my cache"])
        env = dict(self.env, PATH=f"{bin_dir}:{self.env['PATH']}",
                   BOOTSTRAP_LOG=str(self.base / "amp.log"))
        baked = self.base / "bootstrap-cache.sh"

        def execute(command):
            command = command.replace("export HOME=/home/user", f"export HOME={home}")
            command = command.replace("/usr/local/lib/agent37-orb-cache/bootstrap-cache.sh", str(baked))
            result = subprocess.run(["sh", "-c", command], env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("bootstrap orb bootstrap", (self.base / "amp.log").read_text())

        self.spawn()
        self.assertNotIn("different-mount", self.execs[0])
        execute(self.execs[0])
        self.assertFalse((home / ".cache").is_symlink())
        self.assertIn("bootstrap-cache.sh", log.read_text())
        baked.symlink_to(ROOT / "bootstrap-cache.sh")
        execute(self.execs[0])
        self.assertEqual(os.readlink(home / ".cache"), str(mount / ".orb-cache" / ".cache"))
        self.assertTrue((mount / ".orb-cache" / "my cache").is_dir())
        self.assertFalse((mount / ".orb-cache" / "bootstrap-cache.sh").exists())
        self.assertEqual((mount / ".orb-cache" / "cache_dirs").read_text(),
                         ".cache\nmy cache\n")
        self.assertEqual(old.read_text(), "stale")
        self.assertIn("cache relocated:", log.read_text())
        self.execs.clear()
        self.update_config(cache_dirs=["user's cache"])
        self.spawn()
        execute(self.execs[0])
        self.assertTrue((home / "user's cache").is_symlink())
        self.assertEqual((mount / ".orb-cache/cache_dirs").read_text(), "user's cache\n")

    def test_spawn_cache_dirs_can_be_disabled_and_invalid_values_are_rejected(self):
        self.update_config(cache_dirs=[])
        self.spawn()
        self.assertNotIn("bootstrap-cache.sh", self.execs[0])
        self.assertIn("list='/home/user/workspace/.orb-cache'/cache_dirs", self.execs[0])

        self.execs.clear()
        for value in ("not-a-list", [""], ["ok", "line\nbreak"]):
            with self.subTest(value=value):
                self.update_config(cache_dirs=value)
                self.assertIn("cache_dirs in",
                              self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                              ORB_ID=ORB, ORB_TOKEN="test-orb-token"))
        for value in (["../escape"], ["/"], ["/tmp/"], ["a/../b"], ["//tmp"]):
            with self.subTest(value=value):
                self.update_config(cache_dirs=value)
                self.assertIn("cache_dirs entries must be paths without . or .. components",
                              self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                              ORB_ID=ORB, ORB_TOKEN="test-orb-token"))
        self.execs.clear()
        self.update_config(cache_dirs=["/tmp", ".cache"])
        self.spawn()
        self.assertIn("set -- '/tmp' '.cache'", self.execs[0])
        self.assertEqual(self.created, [])

    def test_personal_cli_without_pat_and_dry_run(self):
        self.write_config(mode="personal", dry_run=True)
        cli = self.base / ".local" / "bin" / "amp"
        cli.parent.mkdir(parents=True)
        cli.write_text(
            '#!/bin/bash\n[[ ! -v AMP_API_KEY ]] || exit 1\n'
            f'case "$3" in\n"id:{THREAD} archived:true author:me")\n'
            f"printf '%s\\n' '[{{\"id\":\"{THREAD}\",\"updatedAt\":\"{self.updated}\"}}]' ;;\n"
            f'"id:{THREAD} archived:false author:me") printf "[]\\n" ;;\n'
            '*) exit 1 ;;\nesac\n'
        )
        cli.chmod(0o700)
        self.env["AMP_API_KEY"] = "must-not-use"
        self.assertIn("dry run, would delete", self.scan())
        self.assertEqual(self.deletes, [])
        self.assertEqual(self.oauth_requests, [])
        self.write_config(mode=None)
        self.scan()
        self.assertEqual(self.deletes, [f"/v1/instances/{INSTANCE}"])
        self.assertEqual(self.oauth_requests, [])

    def test_personal_cleanup_requires_one_empty_active_result(self):
        self.write_config(mode="personal")
        cli = self.base / ".local/bin/amp"
        cli.parent.mkdir(parents=True)
        cli.write_text(
            '#!/bin/bash\n'
            f'case "$3" in\n"id:{THREAD} archived:true author:me")\n'
            f"printf '%s\\n' '[{{\"id\":\"{THREAD}\",\"updatedAt\":\"{self.updated}\"}}]' ;;\n"
            f'"id:{THREAD} archived:false author:me") '
            f"printf '%s\\n' '[{{\"id\":\"{THREAD}\"}}]' '[]' ;;\n"
            '*) exit 1 ;;\nesac\n'
        )
        cli.chmod(0o700)
        self.assertIn("archive status not confirmed", self.scan())
        self.assertEqual(self.deletes, [])


if __name__ == "__main__":
    unittest.main()
