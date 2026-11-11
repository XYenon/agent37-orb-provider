# Installation

`dispatch.sh` is a self-contained bash script. This guide registers the Agent37 template it uses,
starts the provider, and optionally installs it as a systemd user service.

The template commands below use a local `api_key` shell variable. Replace the placeholder with
your Agent37 workspace API key:

```bash
api_key='sk_live_...'
```

## Register templates

Agent37 rejects direct image references on instance create, so register each image you want to
use as a workspace template first. The dispatch chooses the template from the Amp orb type. The
one-click installer registers the selected image's template automatically; the commands here are
for a manual install or for repairing a template by hand.

The image needs a long-running `ENTRYPOINT`/`CMD`, a shell, and the default `user`/`/home/user`
(or the `mount_path` you choose) for the Amp bootstrap. The `amp` CLI must be present. The official
`amp-orb` image's `CMD` is `python3`, which exits, so its template overrides the entrypoint with
`sleep infinity`; the `arch-orb` image already ends with `sleep infinity`. Agent37's template
`entrypoint` replaces both the image's `ENTRYPOINT` and `CMD`; the template API has no separate
`cmd` field. An image with no HTTP service can omit `default_port` and be driven through exec.
Build for `linux/amd64` and keep it under the image cap; see
[Register a workspace template](https://www.agent37.com/docs/agents-api/templates).

### Official Amp orb image

The official image's default `CMD` is `python3`, which exits immediately, so its template must
override the entrypoint with a long-running command:

```bash
curl -X POST https://api.agent37.com/v1/templates \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "amp-orb",
    "image_ref": "us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest",
    "entrypoint": ["sleep", "infinity"]
  }'
```

If the template was registered without the override, the container runs `python3`, exits, and
Agent37 reports a failed or restarting instance rather than a usable one. Patch the template and
update the instance; the disk survives, memory does not:

```bash
curl -X PATCH https://api.agent37.com/v1/templates/amp-orb \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"entrypoint":["sleep","infinity"]}'
curl -X POST https://api.agent37.com/v1/instances/<id>/update \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"template":"amp-orb"}'
```

Existing instances keep the entrypoint they were created with until that update. Check the
template's actual command with:

```bash
curl -sS https://api.agent37.com/v1/templates/amp-orb \
  -H "Authorization: Bearer $api_key" |
  jq '{name,scope,image_ref,image_digest,default_port,entrypoint,revision}'
```

If Agent37 rejects the multi-architecture index, use the amd64 manifest digest instead:

```text
us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb@sha256:95c969db0a65487a0830ca5c7e966e74720586e56759c89c1b745010063340a8
```

For automatic registration, set `AGENT37_OFFICIAL_IMAGE_REF` to that digest.

### arch-orb image (template `amp-orb-arch`)

[arch-orb](https://github.com/XYenon/arch-orb) is an Arch Linux image for Amp orbs, published
publicly at `ghcr.io/xyenon/arch-orb:latest`. Its Dockerfile already sets `USER user`,
`WORKDIR /home/user`, and `CMD ["sleep", "infinity"]`, so it needs no entrypoint override:

```bash
curl -X POST https://api.agent37.com/v1/templates \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"name": "amp-orb-arch", "image_ref": "ghcr.io/xyenon/arch-orb:latest"}'
```

The GHCR package is public. If you make it private, add
`"registry_auth": {"username": "XYenon", "password": "<GHCR PAT with read:packages>"}`. The image
is `linux/amd64` and about 1.19 GB compressed, well under the image cap.

### Registration time and size

Registration copies the image into Agent37's private storage, so it can take a few minutes. If it
returns `image_too_large`, build a slimmer image on top of Amp's and register that. Re-register
when either image publishes a new tag; existing instances keep the image they were created from.

## Start the provider

Create the Amp provider in Settings -> Orbs (personal or workspace), or see
[Self-hosted orbs](https://ampcode.com/docs/orbs/self-hosted), and copy the `aop_live_...` token
it shows once. The Agent37 key is `sk_live_...` from
[the Agent37 dashboard](https://www.agent37.com/dashboard/cloud/api-keys).

For a manual run, create the two configuration files at the default XDG paths:

```bash
mkdir -p ~/.config/agent37-orb-provider
cp config.example.json ~/.config/agent37-orb-provider/config.json
cp env.example ~/.config/agent37-orb-provider/env
chmod 600 ~/.config/agent37-orb-provider/config.json ~/.config/agent37-orb-provider/env
$EDITOR ~/.config/agent37-orb-provider/config.json
$EDITOR ~/.config/agent37-orb-provider/env
```

`config.json` holds the Agent37 API key and all settings; `env` holds only
`AMP_ORB_PROVIDER_TOKEN`. Then start the provider on a machine that can reach `api.agent37.com`,
`sandbox.agent37.app`, and `ampcode.com`:

```bash
chmod +x dispatch.sh
set -a
. ~/.config/agent37-orb-provider/env
set +a
amp orb provider ./dispatch.sh
```

Run exactly one `amp orb provider` per token. The provider does not need to run inside Agent37.

## One-click install

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

The script downloads the provider files from the same branch when it is not sitting in a checkout,
so this works from any directory. From a checkout, `./install.sh install` does the same.

The installer prompts for the Amp provider token (`aop_live_...`), Agent37 API key
(`sk_live_...`), Amp orb image (official or arch), region, instance type (default `default`),
default resources (`CPU:MEMORY:DISK`, default `2:4:2`), and whether to grow orb disks
automatically. The token and API key prompts do not echo the value. Choosing an image derives the
template name (`amp-orb` or `amp-orb-arch`); there is no separate template prompt.

It writes `env` and a `config.json` with the Agent37 API key and the template derived from the
image, plus `region`, `type`, `resources`, or `disk_grow.enabled` when you enter a value instead
of accepting the default. Pass `--image`, `--region`, `--type`, `--resources`, `--disk-grow`, or
`--no-disk-grow` to skip the matching prompt.

If the Amp CLI is missing, the installer runs the official install command
`curl -fsSL https://ampcode.com/install.sh | bash` before continuing. An interactive install asks
first; `--no-install-amp` disables the automatic install.

Before writing the files, the installer checks the selected template through the Agent37 API. It
confirms that the template exists and, for the official image, that its entrypoint is
`["sleep","infinity"]`. It registers a missing template and patches a wrong official entrypoint
without asking. On an existing installation it reads `config.json` and ensures that template in
the same way. Everything else comes from the defaults in
[Configuration](configuration.md#fields), and you can add any of those keys to `config.json`
later. The installer then installs the scripts and systemd user units, enables the provider (and
the disk-grow timer unless `--no-disk-grow` is used), and enables linger so the provider keeps
running after you log out.

For an unattended install, pass the values as flags:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh |
  bash -s -- install --non-interactive --token aop_live_... --api-key sk_live_...
```

Add `--image`, `--type`, `--resources`, `--no-disk-grow`, or `--no-install-amp` to the same
command when you want a different image or default shape, no automatic disk growth, or to skip
installing a missing Amp CLI.

`--non-interactive` makes a missing required value an error instead of a prompt.

Run `install` again to upgrade. If `config.json` and `env` already exist, it updates the scripts
and units, leaves both files unchanged, and ensures the template named in `config.json` is
registered. `./install.sh upgrade` does the same explicitly.

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- uninstall
```

From a checkout, `./install.sh uninstall` does the same. Uninstall stops and disables the units,
removes the scripts, units, `config.json`, `env`, state, and runtime files, and disables linger if
this installer enabled it. It asks for confirmation; use `--yes` for unattended removal,
`--keep-config` to keep `config.json` and `env`, or `--keep-linger` to leave linger enabled. The
Amp provider record and Agent37 instances are not deleted; remove them separately if you no longer
need them.

## Manual systemd installation

The installer above performs these steps. Use this section only if you prefer to install the
units by hand.

The repository also contains `agent37-orb-provider.service`,
`agent37-orb-provider-disk-grow.service`, `agent37-orb-provider-disk-grow.timer`,
`common.sh`, `dispatch.sh`, `disk-grow.sh`, `install.sh`, `config.example.json`, and `env.example`.
The units use systemd's XDG specifiers:

| What | Where |
| --- | --- |
| Configuration | `$XDG_CONFIG_HOME/agent37-orb-provider/config.json` (`%E`) |
| Amp provider token | `$XDG_CONFIG_HOME/agent37-orb-provider/env` (`%E`) |
| Dispatch and disk-grow programs | `$XDG_DATA_HOME/agent37-orb-provider/{common,dispatch,disk-grow}.sh` (`%D`) |
| Lock files | `$XDG_RUNTIME_DIR/agent37-orb-provider` (`%t`, via `RuntimeDirectory`) |
| systemd units | `$XDG_CONFIG_HOME/systemd/user/agent37-orb-provider.service`, `agent37-orb-provider-disk-grow.service`, `agent37-orb-provider-disk-grow.timer` |

### Install the units

From the repository root, install them:

```bash
: "${XDG_CONFIG_HOME:=$HOME/.config}"
: "${XDG_DATA_HOME:=$HOME/.local/share}"

install -d -m 700 "$XDG_CONFIG_HOME/agent37-orb-provider"
install -m 600 config.example.json "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
install -m 600 env.example "$XDG_CONFIG_HOME/agent37-orb-provider/env"
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/config.json"
$EDITOR "$XDG_CONFIG_HOME/agent37-orb-provider/env"

install -d -m 755 "$XDG_DATA_HOME/agent37-orb-provider"
install -m 755 common.sh "$XDG_DATA_HOME/agent37-orb-provider/common.sh"
install -m 755 dispatch.sh "$XDG_DATA_HOME/agent37-orb-provider/dispatch.sh"
install -m 755 disk-grow.sh "$XDG_DATA_HOME/agent37-orb-provider/disk-grow.sh"

install -d -m 755 "$XDG_CONFIG_HOME/systemd/user"
install -m 644 agent37-orb-provider.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.service "$XDG_CONFIG_HOME/systemd/user/"
install -m 644 agent37-orb-provider-disk-grow.timer "$XDG_CONFIG_HOME/systemd/user/"

systemctl --user daemon-reload
systemctl --user enable --now agent37-orb-provider.service
systemctl --user enable --now agent37-orb-provider-disk-grow.timer
loginctl enable-linger "$USER"
```

`loginctl enable-linger` keeps the user manager, and the provider, running after you log out
and across reboots. `config.json` holds the Agent37 API key and settings; `env` holds only
`AMP_ORB_PROVIDER_TOKEN`. Keep both at mode `0600`. The provider unit reads `env` through
`EnvironmentFile=%E/agent37-orb-provider/env`, runs
`%h/.local/bin/amp orb provider %D/agent37-orb-provider/dispatch.sh`, and restarts on failure.
The disk-grow service has no `EnvironmentFile`; its script reads `config.json` directly.
`RuntimeDirectory=agent37-orb-provider` creates `$XDG_RUNTIME_DIR/agent37-orb-provider` and
sets `RUNTIME_DIRECTORY`; the dispatch uses that for its lock files. No `StateDirectory` is
needed because the only host-side state is the ephemeral locks. The disk-grow service does not
declare `RuntimeDirectory=`: a oneshot that declares it would make systemd remove the directory
when the run ends, and systemd does not count references when several units share one directory,
so the provider's lock files would be deleted every minute. `disk-grow.sh` falls back to
`$XDG_RUNTIME_DIR/agent37-orb-provider` on its own.

`%E` and `%D` are systemd's XDG config and data dirs, so install with the same
`XDG_CONFIG_HOME`/`XDG_DATA_HOME` the user manager sees; when unset, both default to
`~/.config` and `~/.local/share`.

### Check the service

```bash
systemctl --user status agent37-orb-provider.service agent37-orb-provider-disk-grow.timer
journalctl --user -u agent37-orb-provider.service -f
```

### Use a different `amp` path

If `command -v amp` is not `~/.local/bin/amp`, edit the provider unit:

```bash
systemctl --user edit --full agent37-orb-provider.service
```

The units do not set `PATH`; they inherit the systemd user manager's environment, so `curl`,
`jq`, and `flock` must be available there.

## Apply configuration changes

After changing `config.json`, `systemctl --user restart agent37-orb-provider.service`; the
disk-grow timer reads the same file on its next run, so it needs no restart. After changing the
provider token in `env`, restart the provider service. After changing a unit,
`systemctl --user daemon-reload` and restart. Do not also run the provider manually: two
providers on one token split the jobs.

A restart can interrupt a dispatch that is in progress. The dispatch is idempotent: a later
`spawn` finds the Agent37 instance by `metadata.amp_orb_id`, and pause/delete jobs can be
retried, so a restart is safe; it is still best to schedule it when the provider is quiet.
