# Agent37 Orb Provider for Amp

[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](LICENSE)
[![Amp](https://img.shields.io/badge/Amp-Self--Hosted%20Orbs-purple.svg)](https://ampcode.com)
[![Agent37](https://img.shields.io/badge/Agent37-Sandbox%20API-emerald.svg)](https://www.agent37.com)

Run [Amp](https://ampcode.com) self-hosted orbs seamlessly on [Agent37](https://www.agent37.com) cloud sandboxes.

`dispatch.sh` implements Amp's self-hosted orb provider contract on top of Agent37's Sandbox REST API. It gives you flexible compute shapes (containers and VMs), official and Arch Linux orb images, automatic disk resizing, and state persistence with minimal operational overhead.

---

## Architecture Overview

```mermaid
flowchart LR
    subgraph AmpCloud["Amp Platform"]
        AmpUI["Amp Web / CLI"]
        AmpDispatcher["Amp Job Dispatcher"]
    end

    subgraph Host["Provider Host (Any Linux Machine / VPS)"]
        AmpCLI["amp orb provider"]
        Dispatch["dispatch.sh\n(Job Handler)"]
        DiskTimer["disk-grow.timer\n(disk-grow.sh)"]
        SnapGC["snapshot-gc.timer\n(snapshot-gc.sh)"]
        Config["~/.config/agent37-orb-provider/\nconfig.json & env"]
    end

    subgraph Agent37Cloud["Agent37 Cloud"]
        A37API["REST Control Plane\n(api.agent37.com)"]
        A37Exec["Exec Endpoint\n(sandbox.agent37.app)"]
        OrbInstance["Agent37 Sandbox / VM\n(/home/user/workspace)"]
    end

    AmpDispatcher -- "spawn / pause / delete" --> AmpCLI
    AmpCLI -- runs per job --> Dispatch
    Dispatch -- "Reads credentials" --> Config
    Dispatch -- "Create / Start / Stop / Delete" --> A37API
    Dispatch -- "Run 'amp orb bootstrap'" --> A37Exec
    A37Exec --> OrbInstance
    DiskTimer -- "GET /metrics & POST /resize" --> A37API
    DiskTimer -- "df fallback" --> A37Exec
    SnapGC -- "DELETE expired templates" --> A37API
    OrbInstance -- "Connects back (wss / tunnel)" --> AmpCloud
```

### How Amp Operations Map to Agent37

| Amp Job | Agent37 Action | Lifecycle & Cost Behavior |
| :--- | :--- | :--- |
| **`spawn`** | Reuses the orb's instance or creates one from a snapshot or the base template. Runs `amp orb bootstrap` once the instance is running. | Agent37 bills compute and memory while the instance runs. |
| **`pause`** | Stops the instance and saves a filesystem snapshot when Amp requests one and snapshots are enabled. | Compute and memory charges stop. Disk and snapshot charges continue. |
| **`delete`** | Deletes the instance and treats HTTP 404 as success. | Disk charges stop. The cleanup timer removes expired snapshot templates separately. |

---

## Key Features

- **Dependencies**: Bash scripts call the Agent37 API directly using `curl`, `jq`, `tar`, `sha256sum` and `flock`.
- **Pre-Configured Sizing Matrix**: Out-of-the-box support for 16 orb shapes (Official Debian-based or Arch Linux × Container or Full VM × S / M / L / XL).
- **Automated Disk Growth**: The timer checks Agent37 disk metrics and falls back to `df` when it lacks a recent sample.
- **Derived Orb Images with Boot Hooks**: The installer uses Agent37 cloud builds for both `amp-orb` and `amp-orb-arch`. Both images include cache relocation and `~/.agent37/hooks` (`post-image-update.sh` and `post-restart.sh`). On boot and spawn, the cache script links tool caches, `/tmp`, and `/nix` to the mounted disk so they count toward disk autogrow and stay off Agent37's 10 GB OS layer.
- **Project Snapshots**: New threads can skip `.agents/setup` when Amp finds a matching shared snapshot.
- **Dispatch Timeouts**: The provider allows 570 seconds for pauses that save snapshots and 270 seconds for other jobs by default.
- **Turnkey Deployment**: Single-command interactive installer, automated template building and verification, and full systemd user units with `loginctl linger` persistence across reboots.

---

## Quick Start

### Prerequisites

- **Provider Host**: Any Linux machine with a systemd user manager, bash, `curl`, `jq`, and `flock` (`util-linux`).
- **Network**: Outbound HTTPS access to `api.agent37.com`, `sandbox.agent37.app`, `ampcode.com`, and `static.ampcode.com`.
- **API Credentials**:
  - An Agent37 workspace API key (`sk_live_...`) from the [Agent37 Dashboard](https://www.agent37.com/dashboard/cloud/api-keys).
  - An Amp self-hosted provider token (`aop_live_...`) from **Amp Settings &rarr; Orbs**.

### One-Click Installation

Run the installer on your host machine:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | bash -s -- install
```

The installer will:
1. Ensure the `amp` CLI is installed (installs to `~/.local/bin/amp` if missing).
2. Interactively prompt for credentials, image preference, region, and default resources.
3. Build or refresh `amp-orb` and `amp-orb-arch` on Agent37 and stop if either template is unusable.
4. Install systemd user services and enable persistent user lingering.

### Unattended / Non-Interactive Install

For automated provisioning or CI/CD pipelines:

```bash
curl -fsSL https://raw.githubusercontent.com/XYenon/agent37-orb-provider/main/install.sh | \
  bash -s -- install \
    --non-interactive \
    --token "aop_live_YOUR_TOKEN" \
    --api-key "sk_live_YOUR_KEY" \
    --image official \
    --region us
```

---

## Documentation Guide

Find the documentation tailored to your needs:

| Guide | Target Audience | Key Questions Answered |
| :--- | :--- | :--- |
| 📖 **[Installation Guide](docs/installation.md)** | **DevOps / Sysadmins** | How to install via CLI flags? How to verify systemd status? How to manually set up services without the script? How to uninstall? |
| ⚙️ **[Configuration Reference](docs/configuration.md)** | **Administrators / Architects** | How to customize `config.json`? How to map custom CPU/RAM/Disk orb types? How does disk autogrow work? How to choose regions and VM vs default container? |
| 🛠️ **[Operations & Troubleshooting](docs/operations.md)** | **SREs / Operators** | How to inspect instances and bootstrap logs? How are states (`waking`, `stopping`, `failed`) handled? How to debug HTTP 409, 402, and timeout issues? |
| 💻 **[Development Guide](docs/development.md)** | **Contributors / Developers** | How is the project structured? What design choices govern idempotency and timeouts? How to run static checks and smoke tests? |

---

## Important Operational Notes

> [!IMPORTANT]
> **Single Provider Instance**: Run **exactly one** `amp orb provider` daemon per provider token. Running multiple daemons concurrently with the same token causes race conditions and split job handling.

> [!NOTE]
> Archiving a thread leaves its orb and disk intact. Enable [Idle Orb Cleanup](docs/configuration.md#reclaiming-idle-orbs) in Amp's provider settings to delete orbs after a period of inactivity.

> [!NOTE]
> Agent37 bills each snapshot revision until the provider deletes the template. The hourly cleanup timer removes templates whose last update was more than 72 hours ago. See [snapshot settings](docs/configuration.md#project-snapshots-snapshots-and-snapshot_gc) to change retention or disable snapshots.

> [!NOTE]
> **Data Residency**: Agent37 is a third-party cloud infrastructure provider. All repository clones, container runtimes, and persistent disk volumes reside within Agent37 data centers, not on the provider host.

---

## License

This project is licensed under the **AGPL-3.0-or-later** license. See the [LICENSE](LICENSE) file for details. If you run a modified version of this provider to serve others over a network, you are required to make the modified source code available.
