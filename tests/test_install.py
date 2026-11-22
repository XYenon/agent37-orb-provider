import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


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
            "curl": """while [ "$1" != -o ]; do shift; done
printf '%s' '{"entrypoint":["sleep","infinity"]}' > "$2"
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
