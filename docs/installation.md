# Installation Guide

This guide covers installing, verifying, and managing the Agent37 Orb Provider for Amp.

---

## 1. Prerequisites & Preparation

Before proceeding, ensure your environment meets the following requirements:

### System & Dependencies
- **Operating System**: Linux with systemd user session support.
- **Tools**: `bash` (>= 4.0), `curl`, `jq`, and `flock` (part of `util-linux`).
- **Amp CLI**: Available at `~/.local/bin/amp`. (The installer automatically downloads and installs it from `https://ampcode.com/install.sh` if not present).

### Network Connectivity
The host running the provider must have outbound HTTPS access to:
- `api.agent37.com` (Control plane REST API)
- `sandbox.agent37.app` (Exec and instance proxy API)
- `ampcode.com` & `static.ampcode.com` (Amp provider coordination and CLI updates)

### Credentials Required
1. **Amp Provider Token** (`aop_live_...`):
   Obtained from **Amp Web &rarr; Settings &rarr; Orbs &rarr; Add Provider** (or see [Amp Self-Hosted Orbs](https://ampcode.com/docs/orbs/self-hosted)).
2. **Agent37 Workspace API Key** (`sk_live_...`):
   Obtained from the [Agent37 Dashboard API Keys](https://www.agent37.com/dashboard/cloud/api-keys).

> [!IMPORTANT]
> **Cardinal Rule**: Run **only one** provider daemon per Amp provider token. Running duplicate daemons on multiple machines will cause job collisions.

---

## 2. Automated Installation (Recommended)

The `install.sh` script installs the provider scripts, registers the necessary Agent37 template, writes secure configuration files (`mode 0600`), and provisions systemd user services.

### Interactive Installation

Run the one-line installer from any terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

*(If you already cloned the repository, execute `./install.sh install` directly).*

The interactive wizard will prompt for:
- **Amp Provider Token**: Non-echoing prompt for `aop_live_...`.
- **Agent37 API Key**: Non-echoing prompt for `sk_live_...`.
- **Orb Image**: Choose `official` (`amp-orb`) or `arch` (`amp-orb-arch`).
- **Agent37 Region**: `us` (default), `eu`, or `ap-south`.
- **Instance Type**: `default` (container sandbox), `performance`, or `vm` (full virtual machine).
- **Default Resources**: Shape definition in `CPU:MEMORY:DISK` format (default: `2:4:2`).
- **Disk Autogrow**: Whether to activate the background 1-minute disk resize timer.
- **Archived Sandbox Cleanup** is on by default. Answer `n` to disable the hourly timer and skip cleanup authentication setup.
- **Amp Provider Mode** appears when cleanup is enabled. Choose `personal` to reuse the saved Amp CLI login or run `amp login` if needed. Choose `workspace` to enter the M2M client ID and secret for an app with `amp.api:threads.meta:read`. The installer hides the secret as you type and saves it in `env` alongside the provider token.

The script automatically queries Agent37's API to ensure the template exists. If the template is missing or the official image lacks the mandatory entrypoint override, the script fixes it automatically.

### Non-Interactive / Unattended Installation

Ideal for automated scripts, cloud-init, or Ansible playbooks. Use `--non-interactive` with explicit flags:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | \
  bash -s -- install \
    --non-interactive \
    --token "aop_live_YOUR_TOKEN" \
    --api-key "sk_live_YOUR_KEY" \
    --image official \
    --region us \
    --type default \
    --resources 2:4:5 \
    --disk-grow
```

For a new unattended installation, use `--no-cleanup` to disable the hourly timer. To configure cleanup, choose `--cleanup-mode personal` or `--cleanup-mode workspace`.

- For `personal`, sign in with `amp login` as the provider user before installing. The installer checks the saved login without prompting.
- For `workspace`, pass `--m2m-client-id ID` and provide `AMP_M2M_CLIENT_SECRET` in the installer's environment. The installer saves the secret in `env` and the client ID in `config.json`.

If you omit the cleanup options, the installer leaves cleanup enabled and uses the defaults described in [Archived Sandbox Cleanup](configuration.md#5-archived-sandbox-cleanup-cleanup).

#### Complete CLI Option Reference

| Option | Default | Description |
| :--- | :--- | :--- |
| `--token TOKEN` | *(Prompt)* | Amp self-hosted orb provider token (`aop_live_...`) |
| `--api-key KEY` | *(Prompt)* | Agent37 workspace API key (`sk_live_...`) |
| `--image IMAGE` | `official` | Orb base image: `official` or `arch` |
| `--region REGION` | `us` | Default Agent37 region (`us`, `eu`, `ap-south`) |
| `--type TYPE` | `default` | Default instance type: `default`, `performance`, or `vm` |
| `--resources SHAPE` | `2:4:2` | Default CPU:Memory:Disk string (e.g. `4:8:5`) |
| `--disk-grow` | Enabled | Enable automated disk autogrow timer |
| `--no-disk-grow` | — | Disable automated disk autogrow |
| `--cleanup` | Enabled | Enable the hourly archive cleanup timer |
| `--no-cleanup` | — | Disable the archive cleanup timer and stop any running scan |
| `--cleanup-mode MODE` | Unset | Set cleanup authentication to `personal` or `workspace` |
| `--m2m-client-id ID` | Unset | Set the workspace M2M client ID |
| `--update-images` | Enabled | Resolve the latest remote digest and update registered built-in templates (`amp-orb`, `amp-orb-arch`) on Agent37 (existing instances and custom templates are not updated) |
| `--no-update-images` | — | Skip updating Agent37 template images |
| `--no-install-amp` | — | Skip auto-installing the Amp CLI if missing |
| `--non-interactive` | — | Fail immediately if required parameters are missing |

### Upgrading an Existing Installation

Run the same install command to upgrade the provider scripts and systemd units:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

From a git checkout, run `./install.sh install`. The old `upgrade` command is an alias for `install`.

When a terminal is available, the installer asks for missing values from the install prompts. It keeps existing settings and saves the answers, including any defaults you accept. If archive cleanup is enabled for a workspace and an M2M credential is missing, the installer asks for that credential.

Use `--non-interactive` to skip all prompts. The installer applies the configuration options you pass and keeps the other settings. For example, `./install.sh install --non-interactive --region eu` changes the region during the upgrade. With no configuration options or M2M secret, the installer leaves `config.json` and `env` untouched.

By default, the installer also refreshes any registered built-in templates (`amp-orb` and `amp-orb-arch`) on Agent37 without prompting. Pass `--no-update-images` to skip refreshing template images:

```bash
./install.sh install --non-interactive --no-update-images
```

Only `amp-orb` and `amp-orb-arch` are checked; unregistered built-in templates and custom templates are skipped. Because Agent37 reuses the existing snapshot and revision when `PATCH /v1/templates/{name}` receives the exact same `image_ref` string, the installer queries each image's OCI Registry v2 manifest digest for `AGENT37_OFFICIAL_IMAGE_REF` / `AGENT37_ARCH_IMAGE_REF` (default `:latest`, anonymous Bearer auth supported) and sends `PATCH` with `<repo>@sha256:<digest>` only when the digest changed. For `amp-orb`, it also ensures `"entrypoint": ["sleep", "infinity"]` is set, since Agent37's template API has no separate `cmd` field and `entrypoint` replaces both `ENTRYPOINT` and `CMD`. Existing instances are not updated, registries that deny anonymous access (`401`/`403`) are skipped with a warning, and `config.json` / `env` are left unchanged unless you pass other configuration options.

To enable workspace cleanup on an existing installation, pass `--cleanup --cleanup-mode workspace --m2m-client-id ID` and set `AMP_M2M_CLIENT_SECRET` in the installer's environment. You can omit credentials already saved on the host. To enable personal cleanup, pass `--cleanup --cleanup-mode personal` after signing in as the provider user.

---

## 3. Post-Install Verification & Status Check

After installation finishes, verify that the services and timers are active and healthy.

### Check Service Status
```bash
# Check provider service and disk-grow timer
systemctl --user status agent37-orb-provider.service agent37-orb-provider-disk-grow.timer
```

### Inspect Live Logs
```bash
# Stream provider dispatch logs
journalctl --user -u agent37-orb-provider.service -f

# Check recent disk autogrow timer execution
journalctl --user -u agent37-orb-provider-disk-grow.service -n 30 --no-pager
```

### Applying Configuration Updates
When you modify configuration:
- After editing `config.json` or `env`:
  ```bash
  systemctl --user restart agent37-orb-provider.service
  ```
- *Note*: The `disk-grow.timer` reads `config.json` freshly on each execution; it does not require a manual restart after config edits.

---

## 4. Manual Installation (Air-Gapped / Custom Environments)

If you prefer to configure everything manually without executing `install.sh`, follow these steps from the root of this repository.

### File Layout Conventions

The provider strictly adheres to XDG Base Directory standards:

| Purpose | Path | Systemd Specifier |
| :--- | :--- | :--- |
| **Main Configuration** | `$XDG_CONFIG_HOME/agent37-orb-provider/config.json` | `%E/agent37-orb-provider/config.json` |
| **Provider Token** | `$XDG_CONFIG_HOME/agent37-orb-provider/env` | `%E/agent37-orb-provider/env` |
| **Executable Scripts** | `$XDG_DATA_HOME/agent37-orb-provider/{common,dispatch,disk-grow,cleanup}.sh` | `%D/agent37-orb-provider/*.sh` |
| **Runtime Lockfiles** | `$XDG_RUNTIME_DIR/agent37-orb-provider` | `%t/agent37-orb-provider` |
| **User Units** | `$XDG_CONFIG_HOME/systemd/user/` | `%h/.config/systemd/user/` |

### Step-by-Step Manual Setup

```bash
: "${XDG_CONFIG_HOME:=$HOME/.config}"
: "${XDG_DATA_HOME:=$HOME/.local/share}"

# 1. Create config directory and deploy configuration templates
install -d -m 700 "$XDG_CONFIG_HOME/agent37-orb-provider"
install -m 600 config.example.json "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
install -m 600 env.example "$XDG_CONFIG_HOME/agent37-orb-provider/env"

# 2. Edit configuration files with your credentials
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/env"

# 3. Deploy provider scripts
install -d -m 755 "$XDG_DATA_HOME/agent37-orb-provider"
install -m 755 common.sh "$XDG_DATA_HOME/agent37-orb-provider/common.sh"
install -m 755 dispatch.sh "$XDG_DATA_HOME/agent37-orb-provider/dispatch.sh"
install -m 755 disk-grow.sh "$XDG_DATA_HOME/agent37-orb-provider/disk-grow.sh"
install -m 755 cleanup.sh "$XDG_DATA_HOME/agent37-orb-provider/cleanup.sh"

# 4. Deploy systemd user service and timer definitions
install -d -m 755 "$XDG_CONFIG_HOME/systemd/user"
install -m 644 agent37-orb-provider.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.timer "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-cleanup.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-cleanup.timer "$XDG_CONFIG_HOME/systemd/user/"

# 5. Enable and start units
systemctl --user daemon-reload
systemctl --user enable --now agent37-orb-provider.service
systemctl --user enable --now agent37-orb-provider-disk-grow.timer

# 6. Enable systemd user lingering (critical for background persistence)
loginctl enable-linger "$USER"
```

If you use archive cleanup, configure authentication before starting its timer. For a personal provider, set `cleanup.mode` to `personal` and run `amp login` as the provider user. Set `AMP_URL` for that command if you use a custom `cleanup.amp_base`. For a workspace provider, set `cleanup.mode` to `workspace` and add `cleanup.m2m_client_id` to `config.json`. Use a workspace M2M client with the `amp.api:threads.meta:read` scope and save its secret as `AMP_M2M_CLIENT_SECRET` in `env`.

When `cleanup.enabled` is true, start the hourly timer.

```bash
systemctl --user enable --now agent37-orb-provider-cleanup.timer
```

> [!NOTE]
> **Why `loginctl enable-linger` is essential**: By default, systemd terminates user processes when you log out of an SSH session. Lingering ensures your systemd user manager stays alive across reboots and disconnected sessions.

---

## 5. Agent37 Template Management

Agent37 enforces that instances cannot be spawned from bare container image URLs; they must reference a pre-registered **Workspace Template**. The provider resolves the template from `config.json` or `orb_type_map`.

### Image Requirements
Any image used for an Amp orb must satisfy:
- Architecture: `linux/amd64`.
- Pre-installed `amp` CLI binary (located at `/home/user/.amp/bin/amp` or symlinked to `/usr/local/bin/amp`).
- Default user `user` with home directory `/home/user` (and passwordless `sudo` privileges).
- A non-exiting foreground process.

### Option A: Official Amp Orb Image (`amp-orb`)

> [!WARNING]
> **The Official Image CMD Pitfall**:
> The official Amp orb image (`us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest`) has a default container `CMD` of `python3`. In a detached container without stdin, Python exits with status 0 immediately. Agent37 treats this as a stopped container and fails.
> Therefore, its template **MUST** override the entrypoint with `["sleep", "infinity"]`.

Register the official image manually:

```bash
api_key="sk_live_YOUR_KEY"

curl -X POST https://api.agent37.com/v1/templates \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "amp-orb",
    "image_ref": "us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest",
    "entrypoint": ["sleep", "infinity"]
  }'
```

#### Fixing an Existing Malformed Template
If a template was accidentally created without the entrypoint override:

```bash
# 1. Patch template definition
curl -X PATCH https://api.agent37.com/v1/templates/amp-orb \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"entrypoint": ["sleep", "infinity"]}'

# 2. Update existing instance to pickup the patched template revision
curl -X POST https://api.agent37.com/v1/instances/<INSTANCE_ID>/update \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"template": "amp-orb"}'
```

### Option B: Arch Linux Orb Image (`amp-orb-arch`)

[arch-orb](https://github.com/XYenon/arch-orb) is a community Arch Linux image for Amp orbs. Its Dockerfile already specifies `CMD ["sleep", "infinity"]`, so it needs no entrypoint override:

```bash
curl -X POST https://api.agent37.com/v1/templates \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "amp-orb-arch",
    "image_ref": "ghcr.io/xyenon/arch-orb:latest"
  }'
```

*(If using a private registry, add `"registry_auth": {"username": "...", "password": "..."}` to the POST body).*

---

## 6. Uninstallation & Cleanup

To stop the provider and remove all installed files:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- uninstall
```

*(From a checkout: `./install.sh uninstall`).*

The script prompts for confirmation before removing:
- Stops and disables the provider, disk grow, and archive cleanup units.
- Removes script files and systemd unit files.
- Removes configuration files (`config.json`, `env`) and ephemeral state.
- Disables `loginctl linger` (only if this installer originally enabled it).

### Useful Uninstallation Flags
- `-y`, `--yes`: Non-interactive, bypass confirmation prompt.
- `--keep-config`: Preserve `config.json` and `env` for future re-installations.
- `--keep-linger`: Leave user lingering enabled.

> [!NOTE]
> Uninstalling does **not** delete instances running on Agent37 or your provider registration in Amp. Terminate cloud instances via the Agent37 dashboard if they are no longer required.
