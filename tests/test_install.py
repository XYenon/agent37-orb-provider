import io
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse


ROOT = Path(__file__).resolve().parents[1]
SERVICE = "agent37-orb-provider.service"


class InstallUpgradeTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        units = home / "systemd/user"
        self.units = units
        self.data = home / "data"
        units.mkdir(parents=True)
        (units / SERVICE).write_text("# Provider service from an earlier release\n")
        config_dir = home / "agent37-orb-provider"
        config_dir.mkdir()
        self.config = config_dir / "config.json"
        self.config.write_text(json.dumps({"agent37_api_key": "test-key"}))
        self.env_file = config_dir / "env"
        self.env_file.write_text("AMP_ORB_PROVIDER_TOKEN=old-token\n")
        self.systemctl_log = home / "systemctl.log"
        self.amp = home / ".local/bin/amp"
        tools = self.amp.parent
        tools.mkdir(parents=True)
        for name, body in {
            "amp": "exit 0",
            "loginctl": "echo yes",
            "systemctl": 'printf "%s\\n" "$*" >>"$SYSTEMCTL_LOG"',
            "curl": f"""hdr='' out=''
while [ $# -gt 0 ]; do
  case "$1" in
  -D) hdr=$2; shift 2 ;;
  -o) out=$2; shift 2 ;;
  *) shift ;;
  esac
done
[ -z "$hdr" ] || printf 'docker-content-digest: sha256:{"0" * 64}\\r\\n' >"$hdr"
[ -z "$out" ] || printf '%s' '{{"name":"amp-orb","revision":1,"image_digest":"sha256:{"0" * 64}","entrypoint":null}}' >"$out"
printf 200""",
        }.items():
            script = tools / name
            script.write_text(f"#!/bin/sh\n{body}\n")
            script.chmod(0o755)
        (home / "tmp").mkdir()
        self.env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home),
                        TMPDIR=str(home / "tmp"), XDG_RUNTIME_DIR=str(home / "run"),
                        XDG_DATA_HOME=str(home / "data"), SYSTEMCTL_LOG=str(self.systemctl_log),
                        PATH=f"{tools}:{os.environ['PATH']}")

    def upgrade(self, *options):
        return subprocess.run(
            ["bash", ROOT / "install.sh", "install", "--non-interactive", "--no-update-images", *options],
            env=self.env, capture_output=True, text=True, timeout=10)

    def test_first_upgrade_restarts_the_provider_with_rotated_token(self):
        result = self.upgrade("--token", "new-token")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.env_file.read_text().endswith("AMP_ORB_PROVIDER_TOKEN=new-token\n"))
        self.assertIn(f"--user try-restart {SERVICE}", self.systemctl_log.read_text().splitlines())

    def test_unattended_upgrade_requires_a_token_when_last_assignment_is_empty(self):
        with self.env_file.open("a") as env_file:
            env_file.write('AMP_ORB_PROVIDER_TOKEN=""\n')
        before = self.env_file.read_bytes()
        result = self.upgrade()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing required configuration: Amp provider token", result.stderr)
        self.assertEqual(self.env_file.read_bytes(), before)
        result = self.upgrade("--token", "replacement-token")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.env_file.read_text().endswith("AMP_ORB_PROVIDER_TOKEN=replacement-token\n"))

    def test_upgrade_ignores_credential_like_lines_inside_other_values(self):
        for contents in (
            'OTHER="before\nAMP_ORB_PROVIDER_TOKEN=not-a-token\nafter"\n',
            "OTHER='before\nAMP_ORB_PROVIDER_TOKEN=not-a-token\nafter'\n",
            "OTHER=before\\\nAMP_ORB_PROVIDER_TOKEN=not-a-token\n",
        ):
            with self.subTest(contents=contents):
                self.env_file.write_text(contents)
                result = self.upgrade()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("missing required configuration: Amp provider token", result.stderr)
        self.env_file.write_text(contents + 'AMP_ORB_PROVIDER_TOKEN="valid-token"\n')
        result = self.upgrade()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_upgrade_rejects_the_removed_cleanup_options(self):
        for option in ("--cleanup", "--no-cleanup", "--cleanup-mode", "--m2m-client-id"):
            with self.subTest(option=option):
                result = self.upgrade(option)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"unknown option: {option}", result.stderr)

    def test_upgrade_keeps_saved_configuration_and_env(self):
        result = self.upgrade()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("archive cleanup", result.stdout)
        self.assertFalse(list(self.units.glob("agent37-orb-provider-cleanup*")))
        self.assertEqual(json.loads(self.config.read_text()), {"agent37_api_key": "test-key"})
        self.assertEqual(self.env_file.read_text(), "AMP_ORB_PROVIDER_TOKEN=old-token\n")

        result = self.upgrade("--region", "eu")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.config.read_text()),
                         {"agent37_api_key": "test-key", "region": "eu"})
        self.assertEqual(self.env_file.read_text(), "AMP_ORB_PROVIDER_TOKEN=old-token\n")

    def uninstall(self):
        return subprocess.run(["bash", ROOT / "install.sh", "uninstall", "--yes"],
                              env=self.env, capture_output=True, text=True, timeout=10)

    def test_install_and_uninstall_remove_the_cleanup_timer_of_earlier_releases(self):
        wants = self.units / "timers.target.wants"
        legacy = [self.units / "agent37-orb-provider-cleanup.timer",
                  self.units / "agent37-orb-provider-cleanup.service",
                  wants / "agent37-orb-provider-cleanup.timer",
                  self.data / "agent37-orb-provider/cleanup.sh"]
        for command, run in (("install", self.upgrade), ("uninstall", self.uninstall)):
            with self.subTest(command=command):
                for path in legacy:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("# earlier release\n")
                result = run()
                self.assertEqual(result.returncode, 0, result.stderr)
                for path in legacy:
                    self.assertFalse(path.exists(), path)
                self.assertIn("removed the archive cleanup timer from an earlier release",
                              result.stdout + result.stderr)
                calls = self.systemctl_log.read_text().splitlines()
                self.assertIn("--user disable --now agent37-orb-provider-cleanup.timer", calls)
                self.assertIn("--user stop agent37-orb-provider-cleanup.service", calls)

    def test_install_and_uninstall_manage_the_snapshot_gc_timer(self):
        result = self.upgrade()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.units / "agent37-orb-provider-snapshot-gc.service").exists())
        self.assertTrue((self.units / "agent37-orb-provider-snapshot-gc.timer").exists())
        self.assertTrue((self.data / "agent37-orb-provider/snapshot-gc.sh").exists())
        self.assertIn("--user enable agent37-orb-provider-snapshot-gc.timer",
                      self.systemctl_log.read_text().splitlines())
        self.assertIn("--user restart agent37-orb-provider-snapshot-gc.timer",
                      self.systemctl_log.read_text().splitlines())

        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.units / "agent37-orb-provider-snapshot-gc.service").exists())
        self.assertFalse((self.units / "agent37-orb-provider-snapshot-gc.timer").exists())
        self.assertFalse((self.data / "agent37-orb-provider/snapshot-gc.sh").exists())
        self.assertIn("--user disable --now agent37-orb-provider.service "
                      "agent37-orb-provider-disk-grow.timer agent37-orb-provider-snapshot-gc.timer",
                      self.systemctl_log.read_text().splitlines())

    def test_upgrade_disables_snapshot_gc_timer_when_config_disables_it(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "snapshots": {"gc": {"enabled": False}},
        }))
        result = self.upgrade()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--user disable --now agent37-orb-provider-snapshot-gc.timer",
                      self.systemctl_log.read_text().splitlines())

    def test_fresh_install_enables_snapshot_gc_timer(self):
        (self.units / SERVICE).unlink()
        result = self.upgrade()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--user enable --now agent37-orb-provider-snapshot-gc.timer",
                      self.systemctl_log.read_text().splitlines())

    def test_snapshots_option_updates_enabled_and_preserves_gc(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "snapshots": {"gc": {"enabled": False, "max_age_hours": 24}},
        }))
        result = self.upgrade("--no-snapshots")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.config.read_text()), {
            "agent37_api_key": "test-key",
            "snapshots": {"enabled": False, "gc": {"enabled": False, "max_age_hours": 24}},
        })
        result = self.upgrade("--snapshots")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.config.read_text()), {
            "agent37_api_key": "test-key",
            "snapshots": {"enabled": True, "gc": {"enabled": False, "max_age_hours": 24}},
        })

    def test_legacy_cleanup_wants_symlink_alone_is_detected(self):
        (self.units / SERVICE).unlink()
        shutil.rmtree(self.config.parent)
        wants = self.units / "timers.target.wants" / "agent37-orb-provider-cleanup.timer"
        wants.parent.mkdir(parents=True, exist_ok=True)
        wants.symlink_to("../" + wants.name)
        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(wants.is_symlink())
        self.assertIn("removed the archive cleanup timer from an earlier release",
                      result.stdout + result.stderr)


class UpdateImagesTest(unittest.TestCase):
    OFFICIAL_REPO = "amp-prod-0/amp-orb/amp-orb"
    ARCH_REPO = "xyenon/arch-orb"
    OFFICIAL_DIGEST = "sha256:" + "1" * 64
    ARCH_DIGEST = "sha256:" + "2" * 64
    OLD_ARCH_DIGEST = "sha256:" + "a" * 64

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        home = Path(temp.name)
        units = home / "systemd/user"
        units.mkdir(parents=True)
        (units / SERVICE).write_text("# Provider service\n")
        config_dir = home / "agent37-orb-provider"
        config_dir.mkdir()
        self.config = config_dir / "config.json"
        self.env_file = config_dir / "env"
        self.env_file.write_text("AMP_ORB_PROVIDER_TOKEN=test-token\n")
        self.systemctl_log = home / "systemctl.log"
        tools = home / ".local/bin"
        tools.mkdir(parents=True)
        for name, body in {
            "amp": "exit 0",
            "loginctl": "echo yes",
            "systemctl": 'printf "%s\\n" "$*" >>"$SYSTEMCTL_LOG"',
        }.items():
            script = tools / name
            script.write_text(f"#!/bin/sh\n{body}\n")
            script.chmod(0o755)

        self.templates = {}
        self.requests = []
        self.builds = []
        self.build_uploads = {}
        self.build_create_status = None
        self.build_final_status = "succeeded"
        self.build_logs = ""
        self.registry_requests = []
        self.registry_manifests = {
            (self.OFFICIAL_REPO, "latest"): {"digest": self.OFFICIAL_DIGEST},
            (self.ARCH_REPO, "latest"): {
                "digest": self.ARCH_DIGEST,
                "auth": "bearer",
                "token": "arch-anon-token",
            },
        }
        test = self

        class ApiHandler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def reply(self, status, data):
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(data).encode())

            def record(self, body=None):
                test.requests.append((self.command, self.path, body))

            def do_GET(self):
                self.record()
                if self.headers.get("Authorization") != "Bearer test-key":
                    return self.reply(401, {"error": "unauthorized"})
                if self.path.startswith("/v1/template-builds/"):
                    build_id = self.path.removeprefix("/v1/template-builds/")
                    if build_id.endswith("/logs?offset=0"):
                        return self.reply(200, {
                            "status": test.build_final_status,
                            "offset": len(test.build_logs),
                            "data": test.build_logs,
                        })
                    build = next((b for b in test.builds if b["id"] == build_id), None)
                    if not build:
                        return self.reply(404, {"error": {"code": "not_found"}})
                    if test.build_final_status == "failed":
                        return self.reply(200, {
                            "id": build_id, "name": build["name"], "status": "failed",
                            "error": {"code": "build_failed", "message": "test build failure"},
                        })
                    if test.build_final_status == "building":
                        return self.reply(200, {
                            "id": build_id, "name": build["name"], "status": "building",
                        })
                    return self.reply(200, {
                        "id": build_id, "name": build["name"], "status": "succeeded",
                        "template": {
                            "name": build["name"], "revision": len(test.builds),
                            "image_digest": "sha256:" + "3" * 64,
                        },
                    })
                if self.path.startswith("/v1/templates/"):
                    name = self.path.removeprefix("/v1/templates/")
                    if name in test.templates:
                        return self.reply(200, test.templates[name])
                    return self.reply(404, {"error": {"code": "not_found"}})
                return self.reply(404, {"error": {"code": "not_found"}})

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                body = json.loads(raw.decode()) if raw else None
                self.record(body)
                if self.path == "/v1/templates":
                    test.templates[body["name"]] = body
                    return self.reply(201, body)
                if self.path == "/v1/template-builds":
                    if test.build_create_status:
                        return self.reply(test.build_create_status, {
                            "error": {"code": "insufficient_balance", "message": "test wallet"},
                        })
                    build_id = f"tb_{len(test.builds) + 1:020d}"
                    build = {"id": build_id, "name": body["name"], "body": body}
                    test.builds.append(build)
                    return self.reply(201, {
                        "id": build_id, "name": body["name"], "status": "created",
                        "upload_url": f"http://127.0.0.1:{self.server.server_port}/uploads/{build_id}",
                        "expires_at": 0, "max_bytes": 1_000_000_000,
                    })
                if self.path.startswith("/v1/template-builds/") and self.path.endswith("/start"):
                    build_id = self.path.removeprefix("/v1/template-builds/").removesuffix("/start")
                    build = next((b for b in test.builds if b["id"] == build_id), None)
                    if not build:
                        return self.reply(404, {"error": {"code": "not_found"}})
                    if test.build_final_status == "succeeded":
                        entrypoint = test.templates.get(build["name"], {}).get("entrypoint")
                        test.templates[build["name"]] = {
                            "name": build["name"], "revision": len(test.builds),
                            "image_digest": "sha256:" + "3" * 64, "entrypoint": entrypoint,
                        }
                    return self.reply(200, {"id": build_id, "status": "building"})
                return self.reply(404, {"error": {"code": "not_found"}})

            def do_PUT(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                if self.path.startswith("/uploads/"):
                    build_id = self.path.removeprefix("/uploads/")
                    test.build_uploads[build_id] = raw
                    self.send_response(200)
                    self.end_headers()
                    return
                self.reply(404, {"error": {"code": "not_found"}})

            def do_PATCH(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                body = json.loads(raw.decode()) if raw else None
                self.record(body)
                if self.path.startswith("/v1/templates/"):
                    name = self.path.removeprefix("/v1/templates/")
                    if name in test.templates:
                        test.templates[name].update(body)
                        return self.reply(200, test.templates[name])
                    return self.reply(404, {"error": {"code": "not_found"}})
                return self.reply(404, {"error": {"code": "not_found"}})

        class RegistryHandler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def send_manifest(self):
                parsed = urlparse(self.path)
                test.registry_requests.append((self.command, self.path, self.headers.get("Authorization")))
                parts = parsed.path.split("/manifests/")
                if not parsed.path.startswith("/v2/") or len(parts) != 2:
                    self.send_response(404)
                    self.end_headers()
                    return
                repo = parts[0].removeprefix("/v2/")
                tag = parts[1]
                entry = test.registry_manifests.get((repo, tag))
                if not entry:
                    self.send_response(404)
                    self.end_headers()
                    return
                if entry.get("auth") == "bearer":
                    expected = f"Bearer {entry['token']}"
                    if self.headers.get("Authorization") != expected:
                        reg_host = f"127.0.0.1:{test.reg_server.server_address[1]}"
                        self.send_response(401)
                        self.send_header(
                            "www-authenticate",
                            f'Bearer realm="https://{reg_host}/token",'
                            f'service="{reg_host}",scope="repository:{repo}:pull"',
                        )
                        self.end_headers()
                        return
                payload = json.dumps({"schemaVersion": 2}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/vnd.oci.image.index.v1+json")
                self.send_header("docker-content-digest", entry["digest"])
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self):
                parsed = urlparse(self.path)
                if parsed.path == "/token":
                    params = parse_qs(parsed.query)
                    scope = params.get("scope", [""])[0]
                    test.registry_requests.append((self.command, self.path, None))
                    repo = scope.removeprefix("repository:").removesuffix(":pull")
                    entry = test.registry_manifests.get((repo, "latest"))
                    if entry and entry.get("token_status"):
                        self.send_response(entry["token_status"])
                        self.end_headers()
                        return
                    token = entry["token"] if entry and entry.get("token") else "anon"
                    payload = json.dumps({"token": token}).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                self.send_manifest()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), ApiHandler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

        self.reg_server = ThreadingHTTPServer(("127.0.0.1", 0), RegistryHandler)
        self.reg_thread = threading.Thread(target=self.reg_server.serve_forever, daemon=True)
        self.reg_thread.start()
        self.addCleanup(self.reg_server.server_close)
        self.addCleanup(self.reg_server.shutdown)

        reg_host = f"127.0.0.1:{self.reg_server.server_address[1]}"
        self.official_base = "us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb"
        self.arch_base = "ghcr.io/xyenon/arch-orb"
        self.official_image = f"{self.official_base}:latest"
        self.arch_image = f"{self.arch_base}:latest"

        real_curl = shutil.which("curl")
        curl_wrapper = tools / "curl"
        curl_wrapper.write_text(f"""#!/bin/sh
real_curl={json.dumps(real_curl)}
reg_host={json.dumps(reg_host)}
i=0
for arg in "$@"; do
  if [ "$i" -eq 0 ]; then
    set --
  fi
  i=$((i + 1))
  case "$arg" in
    "https://us-central1-docker.pkg.dev/"*)
      arg="http://${{reg_host}}/${{arg#https://us-central1-docker.pkg.dev/}}"
      ;;
    "https://ghcr.io/"*)
      arg="http://${{reg_host}}/${{arg#https://ghcr.io/}}"
      ;;
    "https://${{reg_host}}/"*)
      arg="http://${{reg_host}}/${{arg#https://${{reg_host}}/}}"
      ;;
  esac
  set -- "$@" "$arg"
done
exec "$real_curl" "$@"
""")
        curl_wrapper.chmod(0o755)

        self.env = dict(
            os.environ,
            HOME=str(home),
            XDG_CONFIG_HOME=str(home),
            XDG_DATA_HOME=str(home / "data"),
            SYSTEMCTL_LOG=str(self.systemctl_log),
            AGENT37_API_BASE=f"http://127.0.0.1:{self.server.server_address[1]}",
            PATH=f"{tools}:{os.environ['PATH']}",
        )

    def run_install(self, *args):
        return subprocess.run(
            ["bash", ROOT / "install.sh", *args],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    def build_context(self, build):
        data = self.build_uploads[build["id"]]
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            return {member.name.lstrip("./"): archive.extractfile(member).read().decode()
                    for member in archive.getmembers() if member.isfile()}

    def test_update_images_builds_only_builtin_templates_with_remote_digests(self):
        config = {
            "agent37_api_key": "test-key",
            "template": "amp-orb",
            "orb_type_map": {
                "s": {"template": "amp-orb", "type": "default"},
                "arch-s": {"template": "amp-orb-arch", "type": "default"},
                "missing-field": {"type": "default"},
            },
        }
        self.config.write_text(json.dumps(config))
        config_before = self.config.read_bytes()
        env_before = self.env_file.read_bytes()
        self.templates = {
            "amp-orb": {
                "name": "amp-orb",
                "image_ref": self.official_image,
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": f"{self.arch_base}@{self.OLD_ARCH_DIGEST}",
            },
            "custom-orb": {
                "name": "custom-orb",
                "image_ref": "ghcr.io/example/custom-orb:latest",
            },
        }

        result = self.run_install("install", "--non-interactive")
        self.assertEqual(result.returncode, 0, result.stderr)

        self.assertEqual([build["name"] for build in self.builds], ["amp-orb", "amp-orb-arch"])
        official_context = self.build_context(self.builds[0])
        arch_context = self.build_context(self.builds[1])
        self.assertIn(f"FROM {self.official_base}@{self.OFFICIAL_DIGEST}",
                      official_context["Dockerfile"])
        self.assertIn(f"FROM {self.arch_base}@{self.ARCH_DIGEST}", arch_context["Dockerfile"])
        for context in (official_context, arch_context):
            self.assertIn(
                'ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/agent37-orb-entrypoint"]',
                context["Dockerfile"])
            self.assertIn("COPY orb-entrypoint.sh /usr/local/bin/agent37-orb-entrypoint",
                          context["Dockerfile"])
            self.assertIn("tini-amd64", context["Dockerfile"])
            self.assertIn("usermod -p '*' user", context["Dockerfile"])
            self.assertIn("bootstrap-cache.sh", context)
            self.assertIn("orb-entrypoint.sh", context)
            self.assertIn("hooks/post-restart.sh", context)
            self.assertNotIn("cache_dirs", context)
            self.assertIn("allow-symlinked-store = true", context["Dockerfile"])
        self.assertNotIn("image_ref", self.templates["amp-orb"])
        self.assertIsNone(self.templates["amp-orb"]["entrypoint"])
        self.assertNotIn("image_ref", self.templates["amp-orb-arch"])
        self.assertIsNone(self.templates["amp-orb-arch"]["entrypoint"])
        self.assertEqual(self.templates["custom-orb"]["image_ref"],
                         "ghcr.io/example/custom-orb:latest")
        self.assertFalse(any("/v1/templates/custom-orb" in path for _, path, _ in self.requests))
        self.assertFalse(any("/v1/instances" in path for _, path, _ in self.requests))
        self.assertTrue(any(path.startswith("/token?") for _, path, _ in self.registry_requests))
        self.assertFalse(any(method == "HEAD" for method, _, _ in self.registry_requests))
        self.assertTrue(any(method == "GET" and "/manifests/latest" in path
                            for method, path, _ in self.registry_requests))
        self.assertEqual(self.config.read_bytes(), config_before)
        self.assertEqual(self.env_file.read_bytes(), env_before)
        state_file = Path(self.env["XDG_DATA_HOME"]) / "agent37-orb-provider/build-state.json"
        state = json.loads(state_file.read_text())
        self.assertEqual(state["amp-orb"]["base_digest"], self.OFFICIAL_DIGEST)
        self.assertEqual(state["amp-orb-arch"]["base_digest"], self.ARCH_DIGEST)

    def test_update_images_converts_image_ref_templates_and_clears_entrypoint_override(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb-arch",
        }))
        self.templates = {
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": f"{self.arch_base}@{self.ARCH_DIGEST}",
            },
            "amp-orb": {
                "name": "amp-orb",
                "image_ref": f"{self.official_base}:latest@{self.OFFICIAL_DIGEST}",
                "entrypoint": ["python3"],
            },
        }

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([build["name"] for build in self.builds], ["amp-orb", "amp-orb-arch"])
        self.assertEqual(
            [(path, body) for method, path, body in self.requests if method == "PATCH"],
            [("/v1/templates/amp-orb", {"entrypoint": None})],
        )
        self.assertIsNone(self.templates["amp-orb"]["entrypoint"])
        self.assertIsNone(self.templates["amp-orb-arch"]["entrypoint"])

    def test_install_rejects_image_ref_when_registry_denies_access(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb-arch",
            "orb_type_map": {
                "official-s": {"template": "amp-orb"},
            },
        }))
        self.templates = {
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
            },
        }
        self.registry_manifests[(self.ARCH_REPO, "latest")]["token_status"] = 401

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not obtain anonymous registry token", result.stderr)
        self.assertIn('Agent37 template "amp-orb-arch" is not a provider-built image',
                      result.stderr)
        self.assertEqual([build["name"] for build in self.builds], ["amp-orb"])
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))

    def test_install_builds_both_missing_templates_by_default(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))

        result = self.run_install("install", "--non-interactive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(method == "POST" and path == "/v1/templates"
                             for method, path, _ in self.requests))
        self.assertEqual([build["name"] for build in self.builds], ["amp-orb", "amp-orb-arch"])
        for name in ("amp-orb", "amp-orb-arch"):
            self.assertNotIn("image_ref", self.templates[name])
            self.assertIsNone(self.templates[name]["entrypoint"])
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))

    def test_upgrade_requires_both_templates_and_retries_only_the_missing_one(self):
        self.config.write_text(json.dumps({"agent37_api_key": "test-key", "template": "amp-orb"}))
        self.registry_manifests[(self.ARCH_REPO, "latest")]["token_status"] = 503

        result = self.run_install("upgrade", "--non-interactive")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot use Agent37 template amp-orb-arch", result.stderr)
        self.assertNotIn("amp-orb-arch", self.templates)

        del self.registry_manifests[(self.ARCH_REPO, "latest")]["token_status"]
        result = self.run_install("upgrade", "--non-interactive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([build["name"] for build in self.builds], ["amp-orb", "amp-orb-arch"])

    def test_update_images_fails_without_fallback_when_new_template_build_fails(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))
        self.build_create_status = 402

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Agent37 template "amp-orb" is not registered', result.stderr)
        self.assertEqual(self.builds, [])
        self.assertNotIn("amp-orb", self.templates)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))

    def test_no_update_images_and_uninstall_option_validation(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))
        self.templates = {
            "amp-orb": {
                "name": "amp-orb",
                "revision": 1,
                "image_digest": "sha256:" + "3" * 64,
                "entrypoint": None,
            },
        }

        result = self.run_install("upgrade", "--non-interactive", "--no-update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Agent37 template "amp-orb-arch" is not registered', result.stderr)
        self.assertEqual(self.builds, [])
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))
        self.assertEqual(self.registry_requests, [])

        result_on = self.run_install("upgrade", "--non-interactive", "--no-update-images", "--update-images")
        self.assertEqual(result_on.returncode, 0, result_on.stderr)
        self.assertEqual([build["name"] for build in self.builds], ["amp-orb", "amp-orb-arch"])
        self.assertNotIn("image_ref", self.templates["amp-orb"])
        self.assertIsNone(self.templates["amp-orb"]["entrypoint"])

        self.registry_requests.clear()
        result = self.run_install("upgrade", "--non-interactive", "--no-update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.registry_requests, [])

        bad = self.run_install("uninstall", "--yes", "--update-images")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("uninstall does not accept install options", bad.stderr)

        bad_no = self.run_install("uninstall", "--yes", "--no-update-images")
        self.assertNotEqual(bad_no.returncode, 0)
        self.assertIn("uninstall does not accept install options", bad_no.stderr)

        uninstall_ok = self.run_install("uninstall", "--yes")
        self.assertEqual(uninstall_ok.returncode, 0, uninstall_ok.stderr)
        state_file = Path(self.env["XDG_DATA_HOME"]) / "agent37-orb-provider/build-state.json"
        self.assertFalse(state_file.exists())

    def test_install_rejects_custom_templates_before_building(self):
        for options in ({"template": "custom-orb"},
                        {"orb_type_map": {"s": {"template": "custom-orb"}}}):
            with self.subTest(options=options):
                self.config.write_text(json.dumps({"agent37_api_key": "test-key", **options}))
                result = self.run_install("install", "--non-interactive")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("template must be amp-orb or amp-orb-arch", result.stderr)
                self.assertEqual(self.requests, [])
                self.assertEqual(self.registry_requests, [])

    def test_update_images_skips_rebuild_when_base_and_context_unchanged(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
            "orb_type_map": {
                "arch-s": {"template": "amp-orb-arch"},
            },
        }))
        self.templates = {
            "amp-orb": {
                "name": "amp-orb",
                "image_ref": self.official_image,
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
                "entrypoint": ["sleep", "infinity"],
            },
        }

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.builds), 2)
        self.assertIsNone(self.templates["amp-orb"]["entrypoint"])
        self.assertIsNone(self.templates["amp-orb-arch"]["entrypoint"])
        requests_after_first = len(self.requests)

        config = json.loads(self.config.read_text())
        self.config.write_text(json.dumps(dict(config, cache_dirs=[".other"])))
        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.builds), 2)
        self.assertIn('Agent37 template "amp-orb" is already up to date', result.stdout)
        self.assertIn('Agent37 template "amp-orb-arch" is already up to date', result.stdout)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests[requests_after_first:]))

        self.templates["amp-orb"]["image_digest"] = "sha256:" + "7" * 64
        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([b["name"] for b in self.builds[2:]], ["amp-orb"])

    def test_update_images_rebuilds_when_base_digest_changes(self):
        new_digest = "sha256:" + "4" * 64
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
            "orb_type_map": {
                "arch-s": {"template": "amp-orb-arch"},
            },
        }))
        self.templates = {
            "amp-orb": {
                "name": "amp-orb",
                "image_ref": self.official_image,
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
                "entrypoint": ["sleep", "infinity"],
            },
        }
        self.assertEqual(self.run_install("install", "--non-interactive", "--update-images").returncode, 0)
        self.assertEqual(len(self.builds), 2)
        self.registry_manifests[(self.OFFICIAL_REPO, "latest")]["digest"] = new_digest

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([build["name"] for build in self.builds],
                         ["amp-orb", "amp-orb-arch", "amp-orb"])
        context = self.build_context(self.builds[2])
        self.assertIn(f"FROM {self.official_base}@{new_digest}", context["Dockerfile"])
        self.assertIn('Agent37 template "amp-orb-arch" is already up to date', result.stdout)

    def configure_image_ref_templates(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))
        self.templates = {
            "amp-orb": {
                "name": "amp-orb",
                "image_ref": self.official_image,
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
            },
        }

    def test_update_images_fails_without_fallback_when_build_fails(self):
        self.configure_image_ref_templates()
        self.build_create_status = 402

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not create Agent37 image build", result.stderr)
        self.assertIn('Agent37 template "amp-orb" is not a provider-built image', result.stderr)
        self.assertEqual(self.builds, [])
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))
        self.assertEqual(self.templates["amp-orb"]["image_ref"], self.official_image)
        state_file = Path(self.env["XDG_DATA_HOME"]) / "agent37-orb-provider/build-state.json"
        self.assertFalse(state_file.exists())

    def test_update_images_keeps_existing_built_template_when_rebuild_fails(self):
        new_digest = "sha256:" + "4" * 64
        self.configure_image_ref_templates()
        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        built_digest = self.templates["amp-orb"]["image_digest"]
        requests_after_first = len(self.requests)
        self.registry_manifests[(self.OFFICIAL_REPO, "latest")]["digest"] = new_digest
        self.build_create_status = 402

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("image build failed for amp-orb", result.stderr)
        self.assertEqual(self.templates["amp-orb"]["image_digest"], built_digest)
        self.assertNotIn("image_ref", self.templates["amp-orb"])
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests[requests_after_first:]))

    def test_update_images_reports_build_logs_and_fails_without_fallback(self):
        self.configure_image_ref_templates()
        self.build_final_status = "failed"
        self.build_logs = "step 1: FROM base\nstep 2: RUN false\n"

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("test build failure", result.stderr)
        self.assertIn("build log: step 2: RUN false", result.stderr)
        self.assertIn('Agent37 template "amp-orb" is not a provider-built image', result.stderr)
        self.assertEqual(len(self.builds), 1)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))
        state_file = Path(self.env["XDG_DATA_HOME"]) / "agent37-orb-provider/build-state.json"
        self.assertFalse(state_file.exists())

    def test_update_images_times_out_and_reports_build_logs(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))
        self.build_final_status = "building"
        self.build_logs = "still compiling\n"
        self.env["AGENT37_ORB_BUILD_TIMEOUT_SECONDS"] = "0"

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not finish within 0s", result.stderr)
        self.assertIn("build log: still compiling", result.stderr)
        self.assertEqual(len(self.builds), 1)

    def test_update_images_fails_on_token_endpoint_server_error(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb-arch",
        }))
        self.templates = {
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
            },
        }
        self.registry_manifests[(self.ARCH_REPO, "latest")]["token_status"] = 503

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not fetch registry token", result.stderr)
        self.assertIn("HTTP 503", result.stderr)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))
