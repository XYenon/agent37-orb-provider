import fcntl
import hashlib
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote


ROOT = Path(__file__).resolve().parents[1]
ORB = "amp-01234567-89ab-4000-8000-0123456789ab"
INSTANCE = "abcd123456"
SNAPSHOT = "snap-project-abc123"
SNAPSHOT_TEMPLATE = "amp-snap-" + hashlib.sha256(SNAPSHOT.encode()).hexdigest()[:24]


class Agent37Case(unittest.TestCase):
    """Runs the provider scripts against a fake Agent37 API."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.config = self.base / "agent37-orb-provider" / "config.json"
        self.config.parent.mkdir()
        self.runtime = self.base / "runtime"
        self.env = dict(os.environ, HOME=folder.name, XDG_CONFIG_HOME=folder.name,
                        XDG_STATE_HOME=folder.name, XDG_RUNTIME_DIR=str(self.runtime))
        self.env.pop("RUNTIME_DIRECTORY", None)
        self.env.pop("STATE_DIRECTORY", None)
        self.pid = 12345
        self.instance = {"id": INSTANCE, "status": "stopped", "mount_path": "/home/user/workspace", "metadata": {
            "amp_orb_id": ORB,
        }}
        self.list_status = None
        self.before_exec = lambda: None
        self.raw_instance_list = None
        self.created = []
        self.create_keys = []
        # (status, instance[, error body]) answers for coming creates: 0 drops the connection.
        self.create_replies = []
        self.execs = []
        # Returns (exit_code, stdout, stderr) for an exec the test runs itself.
        self.exec_reply = None
        self.resizes = []
        self.metrics = {}
        self.pending_sizes = []
        self.transitions = []
        self.templates = {"amp-orb": {"name": "amp-orb"}}
        self.template_list_calls = 0
        self.template_get_replies = {}
        self.template_deletes = []
        self.snapshots = []
        self.snapshot_replies = []
        self.stop_reply = None
        test = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def reply(self, status, data):
                if status == 0:
                    self.close_connection = True
                    return
                self.send_response(status)
                self.end_headers()
                try:
                    self.wfile.write(data if isinstance(data, bytes) else json.dumps(data).encode())
                except (BrokenPipeError, ConnectionResetError):
                    # The lock-budget test deliberately lets the client time out.
                    pass

            def do_GET(self):
                if self.headers.get("Authorization") != "Bearer agent37-test-key":
                    return self.reply(401, {})
                if self.path == "/v1/instances":
                    if test.raw_instance_list is not None:
                        return self.reply(200, test.raw_instance_list)
                    instances = [test.instance] if test.instance else []
                    if instances and test.list_status:
                        instances = [dict(test.instance, status=test.list_status)]
                    return self.reply(200, {"data": instances})
                if self.path == f"/v1/instances/{INSTANCE}/metrics?hours=1":
                    return self.reply(200, test.metrics)
                if self.path == "/v1/instances/" + INSTANCE:
                    if test.resizes and test.pending_sizes:
                        test.instance["resources"]["disk"] = test.pending_sizes.pop(0)
                    return self.reply(200, test.instance) if test.instance else self.reply(404, {})
                if self.path == "/v1/templates":
                    test.template_list_calls += 1
                    return self.reply(200, {"data": list(test.templates.values())})
                if self.path.startswith("/v1/templates/"):
                    name = unquote(self.path.removeprefix("/v1/templates/"))
                    if replies := test.template_get_replies.get(name):
                        return self.reply(*replies.pop(0))
                    if name in test.templates:
                        return self.reply(200, test.templates[name])
                    return self.reply(404, {"error": {"code": "not_found"}})
                self.reply(404, {})

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                if self.path == "/v1/instances":
                    test.created.append(json.loads(body))
                    test.create_keys.append(self.headers.get("Idempotency-Key"))
                    if test.create_replies:
                        reply = test.create_replies.pop(0)
                        status, leftover = reply[0], reply[1]
                        error = reply[2] if len(reply) > 2 else {"error": {"code": "no_capacity"}}
                        if leftover is not None:
                            test.instance = leftover
                        return self.reply(status, error)
                    test.instance = dict(test.created[-1], id=INSTANCE, status="running")
                    return self.reply(201, test.instance)
                if self.path.endswith(("/start", "/restart", "/stop")):
                    action = self.path.rsplit("/", 1)[-1]
                    test.transitions.append(action)
                    if action == "stop" and test.stop_reply:
                        return self.reply(*test.stop_reply)
                    test.instance["status"] = "stopped" if action == "stop" else "running"
                    return self.reply(200, {})
                if self.path.endswith("/snapshot"):
                    request = json.loads(body)
                    test.snapshots.append((self.path, request))
                    if test.snapshot_replies:
                        return self.reply(*test.snapshot_replies.pop(0))
                    template = {
                        "name": request["name"],
                        "scope": "workspace",
                        "status": "saving",
                        "description": request.get("description"),
                        "entrypoint": None,
                    }
                    test.templates[request["name"]] = template
                    return self.reply(201, template)
                if self.path.endswith("/exec"):
                    request = json.loads(body)
                    command = request["command"]
                    test.execs.append(command)
                    test.before_exec()
                    run = test.exec_reply(command) if test.exec_reply else None
                    if request["background"]:
                        return self.reply(200, {"pid": test.pid})
                    if run is not None:
                        return self.reply(200, {"exit_code": run[0], "stdout": run[1], "stderr": run[2]})
                    return self.reply(200, {"exit_code": 0, "stdout": "/dev/vda 2097152 2000000 97152 96% /workspace\n"})
                if self.path.endswith("/resize"):
                    test.resizes.append(json.loads(body))
                    return self.reply(202 if test.pending_sizes else 200, {})
                self.reply(404, {})

            def do_DELETE(self):
                if self.path.startswith("/v1/templates/"):
                    name = unquote(self.path.removeprefix("/v1/templates/"))
                    test.template_deletes.append(name)
                    if name in test.templates:
                        del test.templates[name]
                        return self.reply(200, {"name": name, "deleted": True})
                    return self.reply(404, {"error": {"code": "not_found"}})
                self.reply(404, {})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        url = f"http://127.0.0.1:{self.server.server_port}"
        self.config.write_text(json.dumps({
            "api_base": url, "exec_base": url, "agent37_api_key": "agent37-test-key",
        }))

    def set_config(self, **options):
        config = json.loads(self.config.read_text())
        self.config.write_text(json.dumps(dict(config, **options)))

    def run_script(self, script, success=True, **env):
        result = subprocess.run(
            ["bash", ROOT / script], env=dict(self.env, **env), capture_output=True,
            text=True, timeout=15,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def spawn(self, orb=ORB, success=True, snapshot=None):
        env = dict(ORB_OPERATION="spawn", ORB_ID=orb, ORB_TOKEN="test-orb-token",
                   RUNTIME_DIRECTORY=str(self.runtime / "agent37-orb-provider"))
        if snapshot is not None:
            env["ORB_SNAPSHOT_ID"] = snapshot
        return self.run_script("dispatch.sh", success=success, **env)

    def pause(self, orb=ORB, success=True, snapshot=None):
        env = dict(ORB_OPERATION="pause", ORB_ID=orb,
                   RUNTIME_DIRECTORY=str(self.runtime / "agent37-orb-provider"))
        if snapshot is not None:
            env["ORB_SNAPSHOT_ID"] = snapshot
        return self.run_script("dispatch.sh", success=success, **env)


class DispatchTest(Agent37Case):
    def test_create_reuses_key_and_body_after_lost_response(self):
        self.instance = None
        self.create_replies = [(0, None)]
        self.set_config(cache_dirs=[])
        self.spawn()
        self.assertEqual(self.create_keys, [ORB, ORB])
        self.assertEqual(self.created[0], self.created[1])
        self.assertEqual(self.created[0]["env"]["ORB_CACHE_DIRS"], "")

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

    def test_spawn_relocates_default_cache_dirs_through_the_mounted_disk(self):
        self.spawn()
        bootstrap = self.execs[0]
        self.assertIn("mkdir -p '/home/user/workspace/.orb-cache'", bootstrap)
        self.assertIn("sh /usr/local/lib/agent37-orb-cache/bootstrap-cache.sh", bootstrap)
        self.assertNotIn(".orb-cache/boot.sh", bootstrap)
        defaults = json.loads((ROOT / "config.example.json").read_text())["cache_dirs"]
        self.assertIn("set -- " + " ".join(f"'{path}'" for path in defaults), bootstrap)
        self.assertNotIn("link_cache_dir()", bootstrap)
        self.assertIn(": > '/home/user/.cache/amp/logs/bootstrap.log'", bootstrap)
        self.assertIn("exec amp orb bootstrap </dev/null >> '/home/user/.cache/amp/logs/bootstrap.log' 2>&1",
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
            self.set_config(template=template, orb_type_map=mapping)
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
        self.set_config(mount_path=str(self.base / "different-mount"), bootstrap_log=str(log),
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
        self.set_config(cache_dirs=["user's cache"])
        self.spawn()
        execute(self.execs[0])
        self.assertTrue((home / "user's cache").is_symlink())
        self.assertEqual((mount / ".orb-cache/cache_dirs").read_text(), "user's cache\n")

    def test_spawn_cache_dirs_can_be_disabled_and_invalid_values_are_rejected(self):
        self.set_config(cache_dirs=[])
        self.spawn()
        self.assertNotIn("bootstrap-cache.sh", self.execs[0])
        self.assertIn("list='/home/user/workspace/.orb-cache'/cache_dirs", self.execs[0])

        self.execs.clear()
        for value in ("not-a-list", [""], ["ok", "line\nbreak"]):
            with self.subTest(value=value):
                self.set_config(cache_dirs=value)
                self.assertIn("cache_dirs in",
                              self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                              ORB_ID=ORB, ORB_TOKEN="test-orb-token"))
        for value in (["../escape"], ["/"], ["/tmp/"], ["a/../b"], ["//tmp"]):
            with self.subTest(value=value):
                self.set_config(cache_dirs=value)
                self.assertIn("cache_dirs entries must be paths without . or .. components",
                              self.run_script("dispatch.sh", success=False, ORB_OPERATION="spawn",
                                              ORB_ID=ORB, ORB_TOKEN="test-orb-token"))
        self.execs.clear()
        self.set_config(cache_dirs=["/tmp", ".cache"])
        self.spawn()
        self.assertIn("set -- '/tmp' '.cache'", self.execs[0])
        self.assertEqual(self.created, [])

    def test_spawn_rejects_empty_and_multiple_instance_list_documents(self):
        for body in (b"", b'{"data":[]} {"data":[]}'):
            with self.subTest(body=body):
                self.raw_instance_list = body
                self.assertIn("invalid instance list", self.run_script(
                    "dispatch.sh", success=False, ORB_OPERATION="spawn", ORB_ID=ORB,
                    ORB_TOKEN="test-orb-token"))
                self.assertEqual(self.created, [])

    def test_spawn_creates_with_an_idempotency_key_and_blocks_wake_by_url(self):
        self.instance = None
        self.spawn()
        self.assertEqual(self.create_keys, [ORB])
        self.assertIs(self.created[0]["auto_wake"], False)
        self.assertIs(self.created[0]["auto_sleep"], False)
        self.assertEqual(self.created[0]["resources"], {"cpu": 2, "memory": 4, "disk": 5})
        self.assertNotIn("auto_delete_seconds", self.created[0])
        self.assertEqual(self.created[0]["metadata"], {"amp_orb_id": ORB})
        defaults = json.loads((ROOT / "config.example.json").read_text())["cache_dirs"]
        self.assertEqual(self.created[0]["env"], {"ORB_MOUNT_PATH": "/home/user/workspace",
                                              "ORB_CACHE_DIRS": "\n".join(defaults)})

    def test_spawn_sets_auto_delete_seconds_only_when_configured(self):
        self.set_config(auto_delete_seconds=86400)
        self.instance = None
        self.spawn()
        self.assertEqual(self.created[-1]["auto_delete_seconds"], 86400)
        self.set_config(auto_delete_seconds=60)
        self.instance = None
        output = self.spawn(success=False)
        self.assertEqual(len(self.created), 1)
        self.assertIn("auto_delete_seconds must be at least 3600 (got 60)", output)

    def test_spawn_resends_a_create_that_failed_or_got_no_answer(self):
        self.instance = None
        self.create_replies = [(503, None), (0, None)]
        output = self.spawn()
        self.assertEqual(self.create_keys, [ORB] * 3)
        self.assertIn("retrying create in 1s after 503", output)
        self.assertIn("retrying create in 2s after 000", output)
        self.created.clear()
        self.instance = None
        self.create_replies = [(503, None)] * 3
        output = self.spawn(success=False)
        self.assertEqual(self.create_keys, [ORB] * 6)
        self.assertEqual(len(self.created), 3)
        self.assertIn("POST /v1/instances failed with 503", output)

    def test_spawn_uses_the_instance_a_failed_create_left_behind(self):
        self.instance = None
        self.create_replies = [(502, {
            "id": INSTANCE, "status": "failed", "metadata": {"amp_orb_id": ORB},
            "status_reason": {"code": "provisioning_failed", "message": "container exited"},
        })]
        output = self.spawn(success=False)
        self.assertEqual(self.create_keys, [ORB])
        self.assertEqual(len(self.created), 1)
        self.assertIn(f"instance {INSTANCE} now exists; using it", output)
        self.assertIn(f"instance {INSTANCE} is failed: provisioning_failed: container exited", output)

    def test_spawn_without_a_valid_key_sends_one_create_only(self):
        self.instance = None
        self.create_replies = [(503, None)]
        output = self.spawn(ORB + "/tools", success=False)
        self.assertEqual(self.create_keys, [None])
        self.assertEqual(len(self.created), 1)
        self.assertIn("POST /v1/instances failed with 503", output)

    def test_missing_bootstrap_reports_what_the_bootstrap_logged(self):
        self.set_config(bootstrap_check_timeout_seconds=1,
                        bootstrap_log=str(self.base / ".cache/amp/logs/bootstrap.log"))
        logs = self.base / ".cache/amp/logs"
        logs.mkdir(parents=True)
        (logs / "cli.log").write_text(
            '{"@timestamp":"2026-12-23T13:14:28.367Z","level":"INFO",'
            '"message":"Connected to thread actor; announcing sandbox","logger":"headless-bootstrap"}\n'
            '{"@timestamp":"2026-12-23T13:14:28.368Z","level":"ERROR","message":"tunnel closed",'
            '"logger":"headless-bootstrap","code":"ECONNRESET"}\n'
            '{"@timestamp":"2026-12-23T13:14:28.369Z","level":"INFO","message":"other logger",'
            '"logger":"other"}\n')

        def run_check(command):
            if not command.startswith("state="):
                return None
            command = command.replace("/proc/", f"{self.base}/empty/")
            result = subprocess.run(["sh", "-c", command], capture_output=True, text=True, timeout=10)
            return result.returncode, result.stdout, result.stderr

        self.exec_reply = run_check
        output = self.spawn(success=False)
        self.assertIn("bootstrap process is not running", output)
        self.assertIn("last bootstrap log lines:\n"
                      "INFO: Connected to thread actor; announcing sandbox\n"
                      "ERROR: tunnel closed", output)
        self.assertNotIn("@timestamp", output)
        self.assertNotIn("other logger", output)

    def test_relative_bootstrap_log_uses_sibling_cli_log(self):
        self.set_config(bootstrap_log="bootstrap.log")
        self.spawn()
        check = next(command for command in self.execs if command.startswith("state="))
        self.assertIn("./cli.log", check)

    def test_spawn_creates_the_bootstrap_log_directory_before_starting(self):
        del self.instance["mount_path"]
        self.set_config(bootstrap_log=str(self.base / ".cache/amp/logs/bootstrap.log"))
        fake_bin = self.base / "bin"
        fake_bin.mkdir()
        (fake_bin / "amp").write_text('#!/bin/sh\necho "fake amp $*"\n')
        (fake_bin / "amp").chmod(0o755)

        def run_start(command):
            if not command.startswith("set -eu"):
                return None
            path = f"{fake_bin}{os.pathsep}{os.environ['PATH']}"
            result = subprocess.run(["sh", "-c", command], env=dict(os.environ, PATH=path),
                                    capture_output=True, text=True, timeout=10)
            return result.returncode, result.stdout, result.stderr

        self.exec_reply = run_start
        self.spawn()
        self.assertEqual((self.base / ".cache/amp/logs/bootstrap.log").read_text(),
                         "fake amp orb bootstrap\n")

    def test_spawn_boots_from_a_snapshot_template(self):
        self.instance = None
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE, "status": "saving"}
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.created[0]["template"], SNAPSHOT_TEMPLATE)
        self.assertNotIn("type", self.created[0])
        self.assertNotIn("region", self.created[0])
        self.assertEqual(self.created[0]["resources"], {"cpu": 2, "memory": 4})
        self.assertIn(f"booting from snapshot template {SNAPSHOT_TEMPLATE}", output)

    def test_spawn_skips_failed_snapshot(self):
        self.instance = None
        self.templates[SNAPSHOT_TEMPLATE] = {"status": "failed"}
        self.spawn(snapshot=SNAPSHOT)
        self.assertEqual([body["template"] for body in self.created], ["amp-orb"])

    def test_spawn_discards_sleep_checkpoint_but_starts_stopped_instance(self):
        for listed, actual, expected in [("sleeping", "sleeping", "restart"),
                                         ("waking", "running", "restart"),
                                         ("waking", "stopped", "start")]:
            with self.subTest(listed=listed, actual=actual):
                self.list_status = listed
                self.instance["status"] = actual
                self.transitions.clear()
                self.spawn()
                self.assertEqual(self.transitions, [expected])

    def test_spawn_falls_back_when_snapshot_template_is_missing(self):
        self.instance = None
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.created[0]["template"], "amp-orb")
        self.assertIn(f"snapshot template {SNAPSHOT_TEMPLATE} is not available", output)

    def test_spawn_falls_back_when_snapshot_lookup_is_forbidden(self):
        self.instance = None
        self.template_get_replies[SNAPSHOT_TEMPLATE] = [(403, {"error": {"code": "forbidden"}})]
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.created[0]["template"], "amp-orb")
        self.assertIn(f"could not look up snapshot template {SNAPSHOT_TEMPLATE}", output)

    def test_spawn_falls_back_when_snapshot_lookup_keeps_failing(self):
        self.instance = None
        self.template_get_replies[SNAPSHOT_TEMPLATE] = [(503, {})] * 3
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.created[0]["template"], "amp-orb")
        self.assertIn(f"could not look up snapshot template {SNAPSHOT_TEMPLATE}", output)

    def test_spawn_falls_back_when_snapshot_create_is_rejected(self):
        self.instance = None
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE}
        self.create_replies = [(409, None, {"error": {"code": "invalid_request"}})]
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual([body["template"] for body in self.created],
                         [SNAPSHOT_TEMPLATE, "amp-orb"])
        self.assertEqual(self.create_keys, [ORB, ORB])
        self.assertIn(f"snapshot template {SNAPSHOT_TEMPLATE} failed (409 invalid_request)", output)

    def test_spawn_falls_back_after_repeated_snapshot_try_again(self):
        self.instance = None
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE}
        self.create_replies = [(409, None, {"error": {"code": "try_again"}})] * 3
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual([body["template"] for body in self.created],
                         [SNAPSHOT_TEMPLATE, SNAPSHOT_TEMPLATE, SNAPSHOT_TEMPLATE, "amp-orb"])
        self.assertIn(f"snapshot template {SNAPSHOT_TEMPLATE} failed (409 try_again)", output)

    def test_spawn_ignores_snapshot_id_when_snapshots_are_disabled(self):
        self.instance = None
        self.set_config(snapshots={"enabled": False})
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE}
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(len(self.created), 1)
        self.assertEqual(self.created[0]["template"], "amp-orb")
        self.assertIn("project snapshots are disabled", output)

    def test_spawn_existing_instance_ignores_snapshot_and_snapshot_template_warning(self):
        self.instance.update(status="stopped", template=SNAPSHOT_TEMPLATE)
        output = self.spawn(snapshot=SNAPSHOT)
        self.assertEqual(self.created, [])
        self.assertEqual(self.instance["status"], "running")
        self.assertNotIn("differs from selected template", output)

    def test_spawn_warns_when_existing_instance_uses_another_template(self):
        self.instance.update(status="stopped", template="other-template")
        output = self.spawn()
        self.assertIn("instance template other-template differs from selected template amp-orb", output)

    def test_pause_saves_snapshot_after_stopping(self):
        self.instance.update(status="running", template="amp-orb")
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE, "revision": 1}
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(self.instance["status"], "stopped")
        self.assertEqual(self.template_deletes, [])
        self.assertEqual(self.snapshots, [(f"/v1/instances/{INSTANCE}/snapshot", {
            "name": SNAPSHOT_TEMPLATE,
            "description": f"Amp snapshot {SNAPSHOT}",
            "mode": "filesystem",
        })])
        self.assertIn(f"snapshot {SNAPSHOT} accepted as template {SNAPSHOT_TEMPLATE}", output)

    def test_pause_retries_transient_snapshot_failure(self):
        self.instance.update(status="running", template="amp-orb")
        self.snapshot_replies = [(409, {"error": {"code": "try_again"}})]
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(len(self.snapshots), 2)
        self.assertIn("retrying snapshot save in 1s after 409 try_again", output)
        self.assertIn(f"snapshot {SNAPSHOT} accepted as template {SNAPSHOT_TEMPLATE}", output)

    def test_pause_snapshot_failure_does_not_fail_pause(self):
        self.instance.update(status="running", template="amp-orb")
        self.snapshot_replies = [(402, {"error": {"code": "insufficient_balance"}})]
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(self.instance["status"], "stopped")
        self.assertIn(f"could not save snapshot {SNAPSHOT} (402 insufficient_balance)", output)

    def test_pause_snapshot_failure_preserves_previous_template(self):
        self.instance.update(status="running", template="amp-orb")
        self.templates[SNAPSHOT_TEMPLATE] = {"name": SNAPSHOT_TEMPLATE, "revision": 1}
        self.snapshot_replies = [(402, {"error": {"code": "insufficient_balance"}})]
        self.pause(snapshot=SNAPSHOT)
        self.assertIn(SNAPSHOT_TEMPLATE, self.templates)
        self.assertEqual(self.template_deletes, [])

    def test_pause_skips_snapshot_when_stop_wait_fails(self):
        self.instance.update(status="running", template="amp-orb", past_due=True)
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(self.instance["status"], "stopped")
        self.assertEqual(self.snapshots, [])
        self.assertIn("did not reach stopped; skipping snapshot", output)

    def test_lost_snapshot_response_does_not_publish_another_revision(self):
        self.snapshot_replies = [(0, None)]
        self.assertIn("could not save snapshot", self.pause(snapshot=SNAPSHOT))
        self.assertEqual(len(self.snapshots), 1)

    def test_pause_limits_snapshot_lock_wait_to_dispatch_budget(self):
        self.set_config(budget_seconds=2, lock_wait_seconds=6)
        self.instance["status"] = "running"
        state = self.runtime / "agent37-orb-provider"
        state.mkdir(parents=True)
        with (state / f"{SNAPSHOT_TEMPLATE}.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            start = time.monotonic()
            output = self.pause(snapshot=SNAPSHOT)
            self.assertLess(time.monotonic() - start, 4)
        self.assertIn("could not lock snapshot template", output)
        self.assertEqual(self.instance["status"], "stopped")
        self.assertEqual(self.snapshots, [])

    def test_extended_budget_only_applies_to_snapshot_pause(self):
        self.set_config(budget_seconds=450)
        self.assertNotIn("exceeds", self.pause(snapshot=SNAPSHOT))
        self.assertIn("300s limit", self.pause())
        self.assertIn("300s limit", self.spawn(snapshot=SNAPSHOT))
        self.set_config(budget_seconds=601)
        self.assertIn("600s limit", self.pause(snapshot=SNAPSHOT))

    def test_pause_skips_snapshot_when_disabled(self):
        self.instance.update(status="running", template="amp-orb")
        self.set_config(snapshots={"enabled": False})
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(self.instance["status"], "stopped")
        self.assertEqual(self.snapshots, [])
        self.assertIn("project snapshots are disabled", output)

    def test_pause_skips_snapshot_for_a_parked_instance(self):
        self.instance.update(status="sleeping", template="amp-orb")
        self.stop_reply = (400, {"error": {"code": "invalid_request"}})
        output = self.pause(snapshot=SNAPSHOT)
        self.assertEqual(self.snapshots, [])
        self.assertIn("parked in cold storage", output)
        self.assertIn(f"skipping snapshot {SNAPSHOT}", output)

    def test_invalid_snapshots_enabled_is_rejected(self):
        self.set_config(snapshots={"enabled": "yes"})
        output = self.spawn(success=False)
        self.assertIn("snapshots.enabled must be true or false", output)


class SnapshotGcTest(Agent37Case):
    def test_gc_deletes_only_expired_amp_snapshot_templates(self):
        now = int(time.time())
        templates = [
            {"name": "amp-snap-old", "scope": "workspace", "description": "Amp snapshot old",
             "created": now - 100 * 3600, "updated": now - 73 * 3600},
            {"name": "amp-snap-created-old", "scope": "workspace",
             "description": "Amp snapshot old2", "created": now - 73 * 3600, "updated": None},
            {"name": "amp-snap-recent", "scope": "workspace", "description": "Amp snapshot new",
             "created": now - 100 * 3600, "updated": now - 3600},
            {"name": "amp-snap-race", "scope": "workspace", "description": "Amp snapshot race",
             "created": now - 100 * 3600, "updated": now - 100 * 3600},
            {"name": "amp-snap-wrong-description", "scope": "workspace", "description": "other",
             "created": now - 100 * 3600, "updated": now - 100 * 3600},
            {"name": "other-expired", "scope": "workspace", "description": "Amp snapshot other",
             "created": now - 100 * 3600, "updated": now - 100 * 3600},
            {"name": "amp-snap-system", "scope": "system", "description": "Amp snapshot sys",
             "created": now - 100 * 3600, "updated": now - 100 * 3600},
            {"name": "amp-snap-no-time", "scope": "workspace", "description": "Amp snapshot notime",
             "created": None, "updated": None},
        ]
        self.templates = {entry["name"]: entry for entry in templates}
        refreshed = dict(self.templates["amp-snap-race"], updated=now - 3600)
        self.template_get_replies["amp-snap-race"] = [(200, refreshed)]
        output = self.run_script("snapshot-gc.sh")
        self.assertEqual(sorted(self.template_deletes),
                         ["amp-snap-created-old", "amp-snap-old"])
        self.assertIn("deleted 2 of 3 expired snapshot template(s)", output)

    def test_gc_disabled_skips_api_and_validates_max_age(self):
        self.set_config(snapshots={"gc": {"enabled": False}}, debug=True)
        output = self.run_script("snapshot-gc.sh")
        self.assertIn("snapshot cleanup is disabled", output)
        self.assertEqual(self.template_list_calls, 0)
        self.set_config(snapshots={"gc": {"enabled": True, "max_age_hours": 0}})
        output = self.run_script("snapshot-gc.sh", success=False)
        self.assertIn("snapshots.gc.max_age_hours must be at least 1", output)
        self.assertEqual(self.template_list_calls, 0)


class DiskGrowTest(Agent37Case):
    def test_fresh_metrics_avoid_exec_and_async_resize_waits_for_disk(self):
        self.instance.update(status="running", resources={"cpu": 2, "memory": 4, "disk": 5})
        gib = 1024 ** 3
        self.metrics = {"series": {"disk_bytes": [[int(time.time()), 4 * gib]]},
                        "limits": {"disk_bytes": 5 * gib}}
        self.run_script("disk-grow.sh")
        self.assertEqual(self.resizes, [])
        self.metrics["series"]["disk_bytes"].append([int(time.time()), 4 * gib + 1])
        self.pending_sizes = [5, 10]
        self.run_script("disk-grow.sh")
        self.assertEqual(self.resizes, [{"disk": 10}])
        self.assertEqual(self.instance["resources"]["disk"], 10)
        self.assertEqual(self.execs, [])

    def test_stale_metrics_fall_back_to_live_disk_check(self):
        self.instance.update(status="running", resources={"cpu": 2, "memory": 4, "disk": 5})
        self.metrics = {"series": {"disk_bytes": [[int(time.time()) - 180, 0]]},
                        "limits": {"disk_bytes": 5 * 1024 ** 3}}
        self.run_script("disk-grow.sh")
        self.assertEqual(len(self.execs), 1)
        self.assertEqual(self.resizes, [{"disk": 10}])

    def test_disk_grow_checks_running_state_before_exec(self):
        self.instance.update(template="amp-orb", resources={"cpu": 2, "memory": 4, "disk": 2})
        self.list_status = "running"
        self.instance["status"] = "sleeping"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.execs, [])
        self.instance["status"] = "running"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.resizes, [{"disk": 7}])

    def test_disk_grow_stops_at_the_disk_cap_of_each_vm_shape(self):
        # Agent37 gives the 2 vCPU / 4 GB VM shape 60 GB and every larger one 100 GB.
        for instance_type, resources, resizes in (
            ("vm", {"cpu": 2, "memory": 4, "disk": 60}, []),
            ("performance", {"cpu": 2, "memory": 4, "disk": 55}, [{"disk": 60}]),
            ("vm", {"cpu": 4, "memory": 8, "disk": 95}, [{"disk": 100}]),
        ):
            with self.subTest(instance_type=instance_type, resources=resources):
                self.resizes.clear()
                self.instance.update(status="running", template="amp-orb", type=instance_type,
                                     resources=resources)
                self.list_status = "running"
                self.run_script("disk-grow.sh")
                self.assertEqual(self.resizes, resizes)

    def test_disk_grow_monitors_instances_created_from_snapshot_templates(self):
        self.instance.update(status="running", template=SNAPSHOT_TEMPLATE,
                             resources={"cpu": 2, "memory": 4, "disk": 2})
        self.list_status = "running"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.resizes, [{"disk": 7}])

    def test_disk_grow_ignores_instances_without_orb_metadata(self):
        self.instance.update(status="running", template="amp-orb", metadata={},
                             resources={"cpu": 2, "memory": 4, "disk": 2})
        self.list_status = "running"
        self.run_script("disk-grow.sh")
        self.assertEqual(self.execs, [])
        self.assertEqual(self.resizes, [])

    def test_slow_disk_exec_releases_orb_lock_without_resizing(self):
        self.set_config(lock_wait_seconds=1, api_timeout_seconds=3)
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


if __name__ == "__main__":
    unittest.main()
