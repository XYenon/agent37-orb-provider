# Installation Guide

Follow this guide to install, upgrade, verify, manually deploy, or uninstall the Agent37 Orb Provider on a Linux host.

## 1. Prerequisites

The host needs Linux with systemd user session support and outbound HTTPS access to `api.agent37.com`, `sandbox.agent37.app`, `ampcode.com`, and `static.ampcode.com`. The host also needs `bash` (>= 4.0), `curl`, `jq`, `tar`, `flock` (`util-linux`), and `sha256sum` (`coreutils`). The installer places the Amp CLI at `~/.local/bin/amp` if the CLI is missing.

Obtain the required credentials before starting:
- **Amp provider token** (`aop_live_...`) from **Amp Web &rarr; Settings &rarr; Orbs &rarr; Add Provider** (see [Amp Self-Hosted Orbs](https://ampcode.com/docs/orbs/self-hosted)).
- **Agent37 workspace API key** (`sk_live_...`) from the [Agent37 Dashboard](https://www.agent37.com/dashboard/cloud/api-keys).

> [!IMPORTANT]
> Run exactly one provider process per Amp provider token. Duplicate processes cause job collisions.

## 2. Automated Installation

### Interactive Install

Run the installer command on the host:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

From a git checkout, run `./install.sh install`. The wizard prompts for the token, API key, default image (`official` or `arch`), region (`us`, `eu`, or `ap-south`), instance type (`default`, `performance`, or `vm`), resource shape (`CPU:MEMORY:DISK`, default `2:4:5`), and disk autogrow toggle.

The installer builds both `amp-orb` and `amp-orb-arch` templates on Agent37. The build requires a workspace wallet balance. The image prompt sets the default for new orbs, and both templates must succeed for installation to finish.

### Non-Interactive Install

Pass explicit flags for unattended installs:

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

#### CLI Options

| Option | Default | Description |
| :--- | :--- | :--- |
| `--token TOKEN` | *(Prompt)* | Amp provider token (`aop_live_...`) |
| `--api-key KEY` | *(Prompt)* | Agent37 workspace API key (`sk_live_...`) |
| `--image IMAGE` | `official` | Default orb image: `official` or `arch` |
| `--region REGION` | `us` | Default region: `us`, `eu`, or `ap-south` |
| `--type TYPE` | `default` | Default type: `default`, `performance`, or `vm` |
| `--resources SHAPE` | `2:4:5` | Default `CPU:Memory:Disk` (for example `4:8:5`) |
| `--disk-grow` / `--no-disk-grow` | Enabled | Toggle the disk autogrow timer |
| `--snapshots` / `--no-snapshots` | Enabled | Toggle saving and restoring project snapshots |
| `--update-images` / `--no-update-images` | Enabled | Toggle rebuilding Agent37 templates |
| `--no-install-amp` | — | Skip installing the Amp CLI if missing |
| `--non-interactive` | — | Fail immediately if required values are missing |

### Upgrading

Rerun the install command to upgrade (the old `upgrade` subcommand works as an alias). Interactive runs keep existing settings and ask only for missing values. Non-interactive runs update only the flags you pass:

```bash
./install.sh install --non-interactive --no-update-images
```

The installer creates missing templates and rebuilds outdated ones by default. Existing instances keep their current revisions. Pass `--no-update-images` only if both `amp-orb` and `amp-orb-arch` already have usable builds.

Upgrading removes the legacy archive cleanup timer and script. Enable [Idle Orb Cleanup](configuration.md#reclaiming-idle-orbs) in Amp to replace archive cleanup. You can also remove `cleanup` from `config.json` and `AMP_M2M_CLIENT_SECRET` from `env`. The installer enables `agent37-orb-provider-snapshot-gc.timer` unless `snapshots.gc.enabled` is `false` (see [snapshot settings](configuration.md#project-snapshots-snapshots)).

## 3. Verification

Check the service and timers after installation:

```bash
systemctl --user status agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.timer agent37-orb-provider-snapshot-gc.timer

journalctl --user -u agent37-orb-provider.service -f
```

Restart the main service after editing `config.json` or `env`:

```bash
systemctl --user restart agent37-orb-provider.service
```

The `disk-grow` and `snapshot-gc` timers read `config.json` on each run and need no restart.

## 4. Manual Installation

Use the XDG layout below for air-gapped or custom setups:

| Purpose | Path |
| :--- | :--- |
| Main config | `$XDG_CONFIG_HOME/agent37-orb-provider/config.json` (`0600`) |
| Provider token | `$XDG_CONFIG_HOME/agent37-orb-provider/env` (`0600`) |
| Scripts | `$XDG_DATA_HOME/agent37-orb-provider/{common,dispatch,disk-grow,snapshot-gc}.sh` |
| Build state | `$XDG_DATA_HOME/agent37-orb-provider/build-state.json` |
| Runtime locks | `$XDG_RUNTIME_DIR/agent37-orb-provider` |
| Systemd user units | `$XDG_CONFIG_HOME/systemd/user/` |

Copy the files, edit the credentials, enable the units, and turn on lingering:

```bash
: "${XDG_CONFIG_HOME:=$HOME/.config}"
: "${XDG_DATA_HOME:=$HOME/.local/share}"

install -d -m 700 "$XDG_CONFIG_HOME/agent37-orb-provider"
install -m 600 config.example.json "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
install -m 600 env.example "$XDG_CONFIG_HOME/agent37-orb-provider/env"
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/env"

install -d -m 755 "$XDG_DATA_HOME/agent37-orb-provider"
install -m 755 common.sh dispatch.sh disk-grow.sh snapshot-gc.sh "$XDG_DATA_HOME/agent37-orb-provider/"

install -d -m 755 "$XDG_CONFIG_HOME/systemd/user"
install -m 644 agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.{service,timer} \
  agent37-orb-provider-snapshot-gc.{service,timer} \
  "$XDG_CONFIG_HOME/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.timer \
  agent37-orb-provider-snapshot-gc.timer

# Keeps user services alive after SSH logout and reboots
loginctl enable-linger "$USER"
```

## 5. Managed Templates

The provider supports only `amp-orb` and `amp-orb-arch` in `config.json` and `orb_type_map`:

- **`amp-orb`**: Built from `us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest` (`linux/amd64`).
- **`amp-orb-arch`**: Built from `ghcr.io/xyenon/arch-orb:latest` (`linux/amd64`).

Run `./install.sh install` with an API key (and without `--no-update-images`) to create or repair either template.

## 6. Uninstallation

Run the uninstall command to stop the services and remove local files:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- uninstall
```

From a checkout, run `./install.sh uninstall`. Useful flags include `-y` / `--yes` (skip confirmation), `--keep-config` (keep `config.json` and `env`), and `--keep-linger` (keep user lingering enabled).

> [!NOTE]
> Uninstalling leaves Agent37 instances, the Amp provider registration, and `amp-snap-*` snapshot templates intact. Delete unused instances and snapshots in the Agent37 dashboard to stop storage billing.
