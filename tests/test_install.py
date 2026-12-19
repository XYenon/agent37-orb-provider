import json
import os
import shutil
import subprocess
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
        units.mkdir(parents=True)
        (units / SERVICE).write_text("# Pre-cleanup provider service\n")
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
[ -z "$out" ] || printf '%s' '{{"entrypoint":["sleep","infinity"]}}' >"$out"
printf 200""",
        }.items():
            script = tools / name
            script.write_text(f"#!/bin/sh\n{body}\n")
            script.chmod(0o755)
        self.env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home),
                        XDG_DATA_HOME=str(home / "data"), SYSTEMCTL_LOG=str(self.systemctl_log),
                        PATH=f"{tools}:{os.environ['PATH']}")
        self.env.pop("AMP_M2M_CLIENT_SECRET", None)

    def upgrade(self, *options):
        return subprocess.run(["bash", ROOT / "install.sh", "install", "--non-interactive", *options],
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

    def test_personal_upgrade_checks_login_at_the_configured_origin(self):
        self.config.write_text(json.dumps({"agent37_api_key": "test-key",
                                          "cleanup": {"amp_base": "https://amp.example.test/"}}))
        self.amp.write_text('''#!/bin/sh
[ "$AMP_URL" = https://amp.example.test ] || exit 1
if [ "$1 $2" = 'account list' ]; then printf '%s\\n' '{"accounts":[{}]}'; fi
''')
        result = self.upgrade("--cleanup-mode", "personal")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.config.read_text())["cleanup"]["mode"], "personal")

    def test_workspace_upgrade_keeps_credentials_in_the_provider_env(self):
        result = self.upgrade("--cleanup-mode", "workspace", "--m2m-client-id", "test-client")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("workspace cleanup requires", result.stderr)

        self.env["AMP_M2M_CLIENT_SECRET"] = "test secret"
        result = self.upgrade("--cleanup-mode", "workspace", "--m2m-client-id", "test-client")
        self.assertEqual(result.returncode, 0, result.stderr)
        saved = self.env_file.read_text()
        self.assertIn("AMP_ORB_PROVIDER_TOKEN=old-token\n", saved)
        self.assertIn('AMP_M2M_CLIENT_SECRET="test secret"\n', saved)
        self.assertEqual(json.loads(self.config.read_text())["cleanup"], {
            "mode": "workspace", "m2m_client_id": "test-client",
        })

        del self.env["AMP_M2M_CLIENT_SECRET"]
        result = self.upgrade("--region", "eu")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.env_file.read_text(), saved)

    def test_legacy_upgrade_command_can_disable_cleanup(self):
        result = subprocess.run(
            ["bash", ROOT / "install.sh", "upgrade", "--non-interactive", "--no-cleanup"],
            env=self.env, capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIs(json.loads(self.config.read_text())["cleanup"]["enabled"], False)
        calls = self.systemctl_log.read_text().splitlines()
        self.assertIn("--user disable --now agent37-orb-provider-cleanup.timer", calls)
        self.assertIn("--user stop agent37-orb-provider-cleanup.service", calls)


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
                return self.reply(404, {"error": {"code": "not_found"}})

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
        self.official_base = f"{reg_host}/{self.OFFICIAL_REPO}"
        self.arch_base = f"{reg_host}/{self.ARCH_REPO}"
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
            AGENT37_OFFICIAL_IMAGE_REF=self.official_image,
            AGENT37_ARCH_IMAGE_REF=self.arch_image,
            PATH=f"{tools}:{os.environ['PATH']}",
        )
        self.env.pop("AMP_M2M_CLIENT_SECRET", None)

    def run_install(self, *args):
        return subprocess.run(
            ["bash", ROOT / "install.sh", *args],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=10,
        )

    def test_update_images_updates_only_builtin_templates_with_remote_digests(self):
        config = {
            "agent37_api_key": "test-key",
            "template": "amp-orb",
            "orb_type_map": {
                "s": {"template": "amp-orb", "type": "default"},
                "arch-s": {"template": "amp-orb-arch", "type": "default"},
                "custom-s": {"template": "custom-orb", "type": "default"},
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

        patches = [(path, body) for method, path, body in self.requests if method == "PATCH"]
        self.assertEqual(
            patches,
            [
                (
                    "/v1/templates/amp-orb",
                    {
                        "image_ref": f"{self.official_base}@{self.OFFICIAL_DIGEST}",
                        "entrypoint": ["sleep", "infinity"],
                    },
                ),
                (
                    "/v1/templates/amp-orb-arch",
                    {"image_ref": f"{self.arch_base}@{self.ARCH_DIGEST}"},
                ),
            ],
        )
        self.assertFalse(any("/v1/templates/custom-orb" in path for _, path, _ in self.requests))
        self.assertFalse(any("/v1/instances" in path for _, path, _ in self.requests))
        self.assertEqual(
            sum(1 for method, path, _ in self.requests if method == "GET" and path == "/v1/templates/amp-orb"),
            1,
        )
        self.assertTrue(any(path.startswith("/token?") for _, path, _ in self.registry_requests))
        self.assertEqual(self.config.read_bytes(), config_before)
        self.assertEqual(self.env_file.read_bytes(), env_before)

    def test_update_images_skips_unchanged_digest_and_fixes_secondary_official_entrypoint(self):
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
        self.assertIn('Agent37 template "amp-orb-arch" is already up to date', result.stdout)

        patches = [(path, body) for method, path, body in self.requests if method == "PATCH"]
        self.assertEqual(
            patches,
            [
                ("/v1/templates/amp-orb", {"entrypoint": ["sleep", "infinity"]}),
            ],
        )
        self.assertEqual(self.templates["amp-orb"]["entrypoint"], ["sleep", "infinity"])

    def test_update_images_skips_missing_secondary_and_denied_registry_auth(self):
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
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("could not obtain anonymous registry token", result.stderr)
        self.assertIn('Agent37 template "amp-orb" is not registered', result.stdout)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))

    def test_update_images_skips_newly_created_primary_template(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "amp-orb",
        }))

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)

        posts = [(path, body) for method, path, body in self.requests if method == "POST"]
        patches = [(path, body) for method, path, body in self.requests if method == "PATCH"]
        self.assertEqual(len(posts), 1)
        self.assertEqual(posts[0][0], "/v1/templates")
        self.assertEqual(patches, [])
        self.assertEqual(self.registry_requests, [])

    def test_no_update_images_and_uninstall_option_validation(self):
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
        }

        result = self.run_install("upgrade", "--non-interactive", "--no-update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))
        self.assertEqual(self.registry_requests, [])

        result_on = self.run_install("upgrade", "--non-interactive", "--no-update-images", "--update-images")
        self.assertEqual(result_on.returncode, 0, result_on.stderr)
        self.assertEqual(
            [(path, body) for method, path, body in self.requests if method == "PATCH"],
            [
                (
                    "/v1/templates/amp-orb",
                    {
                        "image_ref": f"{self.official_base}@{self.OFFICIAL_DIGEST}",
                        "entrypoint": ["sleep", "infinity"],
                    },
                ),
            ],
        )

        bad = self.run_install("uninstall", "--yes", "--update-images")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("uninstall does not accept install options", bad.stderr)

        bad_no = self.run_install("uninstall", "--yes", "--no-update-images")
        self.assertNotEqual(bad_no.returncode, 0)
        self.assertIn("uninstall does not accept install options", bad_no.stderr)

        uninstall_ok = self.run_install("uninstall", "--yes")
        self.assertEqual(uninstall_ok.returncode, 0, uninstall_ok.stderr)

    def test_update_images_uses_get_and_skips_custom_primary(self):
        self.config.write_text(json.dumps({
            "agent37_api_key": "test-key",
            "template": "custom-orb",
            "orb_type_map": {
                "arch-s": {"template": "amp-orb-arch"},
            },
        }))
        self.templates = {
            "custom-orb": {
                "name": "custom-orb",
                "image_ref": "ghcr.io/example/custom-orb:latest",
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": self.arch_image,
            },
        }

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(method == "HEAD" for method, _, _ in self.registry_requests))
        self.assertTrue(any(method == "GET" and "/manifests/latest" in path for method, path, _ in self.registry_requests))

        patches = [(path, body) for method, path, body in self.requests if method == "PATCH"]
        self.assertEqual(
            patches,
            [
                (
                    "/v1/templates/amp-orb-arch",
                    {"image_ref": f"{self.arch_base}@{self.ARCH_DIGEST}"},
                ),
            ],
        )

    def test_update_images_skips_patch_when_official_template_is_up_to_date(self):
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
                "image_ref": f"{self.official_base}@{self.OFFICIAL_DIGEST}",
                "entrypoint": ["sleep", "infinity"],
            },
            "amp-orb-arch": {
                "name": "amp-orb-arch",
                "image_ref": f"{self.arch_base}@{self.ARCH_DIGEST}",
            },
        }

        result = self.run_install("install", "--non-interactive", "--update-images")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Agent37 template "amp-orb" is already up to date', result.stdout)
        self.assertIn('Agent37 template "amp-orb-arch" is already up to date', result.stdout)
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.requests))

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
