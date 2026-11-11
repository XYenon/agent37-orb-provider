# Agent37 orb provider for Amp

Run [Amp](https://ampcode.com) self-hosted orbs on [Agent37](https://www.agent37.com).
`dispatch.sh` implements Amp's self-hosted orb provider contract on top of Agent37's Sandbox
REST API.

| Amp job | What happens |
| --- | --- |
| `spawn` | Finds an instance by `metadata.amp_orb_id`, creates or starts it, waits for `running`, then starts `amp orb bootstrap` inside it |
| `pause` | `POST /stop` releases memory and keeps the disk; the next spawn boots fresh |
| `delete` | `DELETE /v1/instances/{id}`; a 404 counts as already deleted |

It is a single bash script that calls the [Sandbox API](https://www.agent37.com/docs/agents-api)
directly, because the `agent37` CLI covers templates and SSH but not instance lifecycle or exec.

## Quick start

1. [Register an Agent37 template](docs/installation.md#register-templates): `amp-orb` for the
   official Amp image, or `amp-orb-arch` for Arch Linux.
2. Install the provider:

   ```bash
   curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
   ```

   The script downloads the provider files from the same branch, prompts for the Amp provider
   token, Agent37 API key, template, and region, then installs and starts the systemd user units.
   Pass `--non-interactive --token ... --api-key ...` to run it unattended, or run
   `./install.sh install` from a checkout. See
   [Installation](docs/installation.md#one-click-install) for every flag and the manual steps.

## Documentation

| Guide | Contents |
| --- | --- |
| [Installation](docs/installation.md) | Template registration, one-click install, manual systemd setup |
| [Configuration](docs/configuration.md) | JSON configuration, orb types, disk autogrow, regions and cost |
| [Operations](docs/operations.md) | Behaviour, limits, and debugging |
| [Development](docs/development.md) | Local verification and smoke tests |

## Requirements

- bash, curl, jq, and flock (util-linux)
- An Agent37 workspace API key (`sk_live_...`) and an Amp self-hosted orb provider token
  (`aop_live_...`)
- A systemd user manager for the installer and service
- The Amp CLI at `~/.local/bin/amp` (the units use that path)
- Outbound HTTPS from the provider host to `api.agent37.com`, `sandbox.agent37.app`, and
  `ampcode.com`

Run exactly one `amp orb provider` per token; the provider does not need to run inside Agent37.
Agent37 is a third-party cloud, so the repository checkout and orb disk live there, not in your
own network.

## License

AGPL-3.0-or-later: see [LICENSE](LICENSE). If you run a modified version for others to use over a
network, the license requires you to offer them its source.
