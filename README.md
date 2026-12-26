# Agent37 Orb Provider for Amp

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Amp](https://img.shields.io/badge/Amp-Self--Hosted%20Orbs-purple.svg)](https://ampcode.com)
[![Agent37](https://img.shields.io/badge/Agent37-Sandbox%20API-emerald.svg)](https://www.agent37.com)

Run [Amp](https://ampcode.com) self-hosted orbs on [Agent37](https://www.agent37.com) cloud instances.

An **orb** is a remote development environment managed by Amp. `dispatch.sh` connects Amp's self-hosted orb provider contract to Agent37's REST API. You get containers or virtual machines, Debian-based or Arch Linux images, project snapshots, and automatic disk resizing.

## Architecture

```mermaid
flowchart LR
    subgraph AmpCloud["Amp Platform"]
        AmpUI["Amp Web / CLI"]
        AmpDispatcher["Amp Job Dispatcher"]
    end

    subgraph Host["Provider Host (Linux / VPS)"]
        AmpCLI["amp orb provider"]
        Dispatch["dispatch.sh"]
        DiskTimer["disk-grow.timer"]
        SnapGC["snapshot-gc.timer"]
        Config["config.json & env"]
    end

    subgraph Agent37Cloud["Agent37 Cloud"]
        A37API["REST Control Plane"]
        A37Exec["Exec Endpoint"]
        OrbInstance["Agent37 Instance\n(/home/user/workspace)"]
    end

    AmpDispatcher -- "spawn / pause / delete" --> AmpCLI
    AmpCLI -- runs per job --> Dispatch
    Dispatch --> Config
    Dispatch -- "Create / Start / Stop / Delete" --> A37API
    Dispatch -- "amp orb bootstrap" --> A37Exec
    A37Exec --> OrbInstance
    DiskTimer -- "Metrics & resize" --> A37API
    SnapGC -- "Delete expired" --> A37API
    OrbInstance -- "wss / tunnel" --> AmpCloud
```

| Amp Job | Agent37 Action | Billing Impact |
| :--- | :--- | :--- |
| **`spawn`** | Reuses the existing instance or creates a new one from a snapshot or base template, then runs `amp orb bootstrap`. | Agent37 bills compute, memory, and disk while the instance runs. |
| **`pause`** | Stops the instance and optionally saves a project snapshot. | Compute and memory billing stop. Disk and snapshot billing continue. |
| **`delete`** | Deletes the instance. | Disk billing stops. An hourly timer deletes expired snapshots. |

## Key Features

- **Minimal host footprint**: Bash scripts call Agent37's REST API directly with standard Linux tools.
- **16 pre-configured shapes**: Shapes cover official Debian-based or Arch Linux images, container or VM isolation, and sizes S through XL.
- **Automatic disk growth**: The disk timer expands mounted disks in steps as workspace usage increases.
- **Project snapshots**: Shared snapshots let new Amp threads skip `.agents/setup`.
- **Derived orb images**: The installer builds `amp-orb` and `amp-orb-arch` on Agent37 with cache relocation and persistent boot hooks.
- **Systemd deployment**: The installer configures user services that persist across reboots.

## Quick Start

You need a Linux host with systemd user sessions and outbound HTTPS access. You also need an Agent37 API key (`sk_live_...`) from the [Agent37 Dashboard](https://www.agent37.com/dashboard/cloud/api-keys) and an Amp provider token (`aop_live_...`) from **Amp Settings &rarr; Orbs**.

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

Use flags for unattended installs:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | \
  bash -s -- install \
    --non-interactive \
    --token "aop_live_YOUR_TOKEN" \
    --api-key "sk_live_YOUR_KEY" \
    --image official \
    --region us
```

## Documentation

| Guide | Audience | Covers |
| :--- | :--- | :--- |
| [Installation Guide](docs/installation.md) | DevOps / Sysadmins | Prerequisites, CLI options, upgrades, manual setup, verification, and uninstall |
| [Configuration Reference](docs/configuration.md) | Administrators / Architects | `config.json` fields, orb shapes, snapshots, idle cleanup, cache relocation, and costs |
| [Operations & Troubleshooting](docs/operations.md) | SREs / Operators | Service commands, logs, lifecycle behavior, troubleshooting, and network limits |
| [Development Guide](docs/development.md) | Contributors / Developers | Architecture internals, file layout, linting, test matrix, and smoke test |

## Important Notes

> [!IMPORTANT]
> Run exactly one `amp orb provider` process per provider token. Multiple processes sharing a token cause race conditions and split jobs.

> [!NOTE]
> Archiving a thread leaves the orb and disk intact. Enable [Idle Orb Cleanup](docs/configuration.md#reclaiming-idle-orbs) in Amp to remove inactive orbs automatically. Snapshot templates incur charges until the hourly timer deletes them; see [snapshot settings](docs/configuration.md#project-snapshots-snapshots-and-snapshot_gc) to change retention or disable snapshots.

> [!NOTE]
> Agent37 stores all repositories, runtimes, and persistent disks in Agent37 cloud data centers.

## License

The project uses the **AGPL-3.0-or-later** license. See [LICENSE](LICENSE). If you run a modified version to serve others over a network, you must publish the modified source code.
