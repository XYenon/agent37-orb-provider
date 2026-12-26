# Installation Guide

This guide covers installing, verifying, and managing the Agent37 Orb Provider for Amp.

---

## 1. Prerequisites & Preparation

Before proceeding, ensure your environment meets the following requirements:

### System & Dependencies
- **Operating System**: Linux with systemd user session support.
- **Tools**: `bash` (>= 4.0), `curl`, `jq`, `tar`, `flock` (part of `util-linux`), and `sha256sum` (part of `coreutils`).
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

The `install.sh` script installs the provider scripts, builds and registers the necessary Agent37 template image, writes secure configuration files (`mode 0600`), and provisions systemd user services.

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
- **Default Resources**: Shape definition in `CPU:MEMORY:DISK` format (default: `2:4:5`).
- **Disk Autogrow**: Whether to activate the background 1-minute disk resize timer.

The installer uses Agent37 cloud builds to create or refresh both `amp-orb` and `amp-orb-arch`. Your image choice sets the default for new orbs. Both templates must be usable for installation or upgrade to finish.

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

#### Complete CLI Option Reference

| Option | Default | Description |
| :--- | :--- | :--- |
| `--token TOKEN` | *(Prompt)* | Amp self-hosted orb provider token (`aop_live_...`) |
| `--api-key KEY` | *(Prompt)* | Agent37 workspace API key (`sk_live_...`) |
| `--image IMAGE` | `official` | Orb base image: `official` or `arch` |
| `--region REGION` | `us` | Default Agent37 region (`us`, `eu`, `ap-south`) |
| `--type TYPE` | `default` | Default instance type: `default`, `performance`, or `vm` |
| `--resources SHAPE` | `2:4:5` | Default CPU:Memory:Disk string (e.g. `4:8:5`) |
| `--disk-grow` | Enabled | Enable automated disk autogrow timer |
| `--no-disk-grow` | — | Disable automated disk autogrow |
| `--update-images` | Enabled | Resolve the preset base digests and build the derived images on Agent37. Existing instances keep their current revisions. |
| `--no-update-images` | — | Skip updating Agent37 template images |
| `--no-install-amp` | — | Skip auto-installing the Amp CLI if missing |
| `--non-interactive` | — | Fail immediately if required parameters are missing |

### Upgrading an Existing Installation

Run the same install command to upgrade the provider scripts and systemd units:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

From a git checkout, run `./install.sh install`. The old `upgrade` command is an alias for `install`.

When a terminal is available, the installer asks for missing values from the install prompts. It keeps existing settings and saves the answers, including any defaults you accept.

Use `--non-interactive` to skip all prompts. The installer applies the configuration options you pass and keeps the other settings. For example, `./install.sh install --non-interactive --region eu` changes the region during the upgrade. With no configuration options, the installer leaves `config.json` and `env` untouched.

By default, `install` and `upgrade` create missing templates and refresh existing ones as needed, even if `orb_type_map` is empty. A fresh workspace needs two cloud builds. Pass `--no-update-images` to skip builds. The installer still checks both templates and stops if either is missing or unusable.

```bash
./install.sh install --non-interactive --no-update-images
```

The installer accepts only `amp-orb` and `amp-orb-arch` in `template` and `orb_type_map`.

The installer resolves the base image digest through the OCI Registry v2 API and builds `FROM <repo>@sha256:<digest>` through `/v1/template-builds`. The image includes `bootstrap-cache.sh`, `orb-entrypoint.sh` and default hooks. It enables `allow-symlinked-store` in `/etc/nix/nix.conf`, runs `tini` as PID 1 and unlocks `user` for SSH. The installer clears old template entrypoint overrides so the image entrypoint runs.

The installer skips a build when the base digest, build context hash, and published image digest all match `build-state.json`. Older state files lack the published digest, so the next image update rebuilds those templates once. Existing instances keep their current revisions.

Cloud builds require a workspace wallet balance and may take a few minutes. If a registry request or rebuild fails, the installer warns and checks the existing template. It continues only if that template passes validation. The installer leaves `config.json` and `env` unchanged unless you pass other configuration options.

Upgrading stops the old archive cleanup timer and removes its units and script. Enable [Idle Orb Cleanup](configuration.md#reclaiming-idle-orbs) in Amp to delete inactive orbs. You can remove `cleanup` from `config.json` and `AMP_M2M_CLIENT_SECRET` from `env`.

The separate `agent37-orb-provider-snapshot-gc.timer` deletes expired [snapshot templates](configuration.md#project-snapshots-snapshots-and-snapshot_gc) hourly unless you set `snapshot_gc.enabled` to `false`.

---

## 3. Post-Install Verification & Status Check

After installation finishes, verify that the services and timers are active and healthy.

### Check Service Status
```bash
# Check provider service and background timers
systemctl --user status agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.timer agent37-orb-provider-snapshot-gc.timer
```

### Inspect Live Logs
```bash
# Stream provider dispatch logs
journalctl --user -u agent37-orb-provider.service -f

# Check recent disk autogrow timer execution
journalctl --user -u agent37-orb-provider-disk-grow.service -n 30 --no-pager

# Check recent snapshot cleanup timer execution
journalctl --user -u agent37-orb-provider-snapshot-gc.service -n 30 --no-pager
```

### Applying Configuration Updates
When you modify configuration:
- After editing `config.json` or `env`:
  ```bash
  systemctl --user restart agent37-orb-provider.service
  ```
- *Note*: The `disk-grow.timer` and `snapshot-gc.timer` read `config.json` freshly on each execution; they do not require a manual restart after config edits.

---

## 4. Manual Installation (Air-Gapped / Custom Environments)

If you prefer to configure everything manually without executing `install.sh`, follow these steps from the root of this repository.

### File Layout Conventions

The provider strictly adheres to XDG Base Directory standards:

| Purpose | Path | Systemd Specifier |
| :--- | :--- | :--- |
| **Main Configuration** | `$XDG_CONFIG_HOME/agent37-orb-provider/config.json` | `%E/agent37-orb-provider/config.json` |
| **Provider Token** | `$XDG_CONFIG_HOME/agent37-orb-provider/env` | `%E/agent37-orb-provider/env` |
| **Executable Scripts** | `$XDG_DATA_HOME/agent37-orb-provider/{common,dispatch,disk-grow,snapshot-gc}.sh` | `%D/agent37-orb-provider/*.sh` |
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
install -m 755 snapshot-gc.sh "$XDG_DATA_HOME/agent37-orb-provider/snapshot-gc.sh"

# 4. Deploy systemd user service and timer definitions
install -d -m 755 "$XDG_CONFIG_HOME/systemd/user"
install -m 644 agent37-orb-provider.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.timer "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-snapshot-gc.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-snapshot-gc.timer "$XDG_CONFIG_HOME/systemd/user/"

# 5. Enable and start units
systemctl --user daemon-reload
systemctl --user enable --now agent37-orb-provider.service
systemctl --user enable --now agent37-orb-provider-disk-grow.timer
systemctl --user enable --now agent37-orb-provider-snapshot-gc.timer

# 6. Enable systemd user lingering (critical for background persistence)
loginctl enable-linger "$USER"
```

> [!NOTE]
> **Why `loginctl enable-linger` is essential**: By default, systemd terminates user processes when you log out of an SSH session. Lingering ensures your systemd user manager stays alive across reboots and disconnected sessions.

---

## 5. Agent37 Template Management

Agent37 enforces that instances cannot be spawned from bare container image URLs; they must reference a pre-registered **Workspace Template**. The provider resolves the template from `config.json` or `orb_type_map`.

### Image Requirements
Any image used for an Amp orb must satisfy:
- Architecture: `linux/amd64`. Agent37 rejects an arm64 image, although Amp publishes its official image for both architectures.
- Pre-installed `amp` CLI binary (located at `/home/user/.amp/bin/amp` or symlinked to `/usr/local/bin/amp`).
- Default user `user` with home directory `/home/user` (and passwordless `sudo` privileges).
- A non-exiting foreground process.

### Built-in Templates

The installer manages only the two preset bases:

- `amp-orb`: `us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest` (official Amp orb image). Its base `CMD` is `python3`, which exits immediately in a detached container; the derived image replaces it with the baked `ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/agent37-orb-entrypoint"]` and keeps the container alive.
- `amp-orb-arch`: `ghcr.io/xyenon/arch-orb:latest` (community Arch Linux orb image). Its base `CMD ["sleep", "infinity"]` is replaced by the same tini entrypoint and hooks.

The provider supplies `cache_dirs` at runtime. Changing the list does not trigger a build. Existing instances keep their current revisions.

To create or repair the built-in templates, run `./install.sh install --non-interactive --api-key ...` (or the interactive installer). Pass `--no-update-images` only when both templates already have usable builds.

---

## 6. Uninstallation & Cleanup

To stop the provider and remove all installed files:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- uninstall
```

*(From a checkout: `./install.sh uninstall`).*

The script prompts for confirmation before removing:
- Stops and disables the provider, disk grow, and snapshot cleanup units, and removes the archive cleanup timer that earlier releases installed.
- Removes script files and systemd unit files.
- Removes configuration files (`config.json`, `env`) and ephemeral state.
- Disables `loginctl linger` (only if this installer originally enabled it).

### Useful Uninstallation Flags
- `-y`, `--yes`: Non-interactive, bypass confirmation prompt.
- `--keep-config`: Preserve `config.json` and `env` for future re-installations.
- `--keep-linger`: Leave user lingering enabled.

> [!NOTE]
> Uninstalling does **not** delete instances running on Agent37, your provider registration in Amp, or `amp-snap-*` snapshot templates. Terminate cloud instances and delete leftover snapshot templates via the Agent37 dashboard if they are no longer required; snapshot templates remain billed until deleted.
