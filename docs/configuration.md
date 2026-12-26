# Configuration Reference

The provider reads `config.json` and `env` from `$XDG_CONFIG_HOME/agent37-orb-provider/` (default `~/.config/agent37-orb-provider/`). `config.json` stores Agent37 credentials and provider policies. `env` stores `AMP_ORB_PROVIDER_TOKEN`, and systemd loads `env` as an `EnvironmentFile`.

> [!IMPORTANT]
> Keep both files set to mode `0600` (`chmod 600 config.json env`).

## Configuration Profiles

### Minimal

```json
{
  "agent37_api_key": "sk_live_YOUR_AGENT37_KEY",
  "template": "amp-orb",
  "region": "us"
}
```

### Production (Recommended)

```json
{
  "agent37_api_key": "sk_live_YOUR_AGENT37_KEY",
  "template": "amp-orb",
  "region": "us",
  "type": "default",
  "resources": {"cpu": 2, "memory": 4, "disk": 5},
  "orb_type_map": {
    "s":      {"template": "amp-orb",      "type": "default", "cpu": 2, "memory": 4,  "disk": 5},
    "m":      {"template": "amp-orb",      "type": "default", "cpu": 4, "memory": 8,  "disk": 5},
    "l":      {"template": "amp-orb",      "type": "default", "cpu": 4, "memory": 16, "disk": 5},
    "vm-m":   {"template": "amp-orb",      "type": "vm",      "cpu": 4, "memory": 8,  "disk": 5},
    "arch-m": {"template": "amp-orb-arch", "type": "default", "cpu": 4, "memory": 8,  "disk": 5}
  },
  "mount_path": "/home/user/workspace",
  "budget_seconds": null,
  "debug": false,
  "snapshots": {"enabled": true},
  "disk_grow": {
    "enabled": true,
    "step_gb": 5,
    "threshold_percent": 90,
    "min_free_gb": 1,
    "dry_run": false
  },
  "snapshot_gc": {"enabled": true, "max_age_hours": 72}
}
```

## Field Reference

### Authentication & Endpoints

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `agent37_api_key` | `string` | **Required** | Agent37 workspace API key (`sk_live_...`). |
| `api_base` | `string` | `https://api.agent37.com` | Agent37 control-plane REST API base URL. |
| `exec_base` | `string` | `https://sandbox.agent37.app` | Agent37 in-container exec API base URL. |

### Default Sizing & Placement

The defaults apply when a job lacks `ORB_TYPE` or names a type absent from `orb_type_map`.

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `template` | `string` | `amp-orb` | Must be `amp-orb` or `amp-orb-arch`. |
| `region` | `string` | `us` | `us`, `eu`, or `ap-south`. |
| `type` | `string` | `default` | `default` (container), `performance`, or `vm` (microVM). |
| `resources` | `object` | `{"cpu":2,"memory":4,"disk":5}` | Default CPU, memory (GB), and disk (GB). |
| `auto_delete_seconds` | `integer` or `null` | `null` | Agent37 deletes stopped or sleeping instances after `3600`–`31536000` seconds even if the provider is offline. Unsaved Git changes are lost. |
| `mount_path` | `string` | `/home/user/workspace` | Persistent storage mount point. Never set `mount_path` to `/home/user`. |
| `bootstrap_log` | `string` | `/home/user/.cache/amp/logs/bootstrap.log` | Log file for bootstrap and cache relocation inside the orb. |

### Timeouts, Retries & Logging

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `budget_seconds` | `integer` or `null` | `null` | Uses 570 s for snapshot pauses and 270 s for other jobs. Explicit values override both defaults. |
| `api_timeout_seconds` | `integer` | `120` | Per-request HTTP timeout to Agent37 APIs. |
| `start_timeout_seconds` | `integer` | `180` | Max wait for an instance to reach `running`. |
| `exec_retry_attempts` | `integer` | `10` | Max retries for transient exec errors (`409`, `5xx`). |
| `exec_retry_max_delay` | `integer` | `8` | Max backoff delay (seconds) between exec retries. |
| `bootstrap_check_timeout_seconds` | `integer` | `120` | Max wait for the orb to launch `amp orb bootstrap`. |
| `lock_wait_seconds` | `integer` | `60` | Max wait for an orb or snapshot lock. |
| `state_dir` | `string` | `null` | Lockfile directory (uses `RUNTIME_DIRECTORY` or `$XDG_RUNTIME_DIR` automatically). |
| `debug` | `boolean` | `false` | Logs HTTP method, path, and status without tokens or payloads. |

### Disk Autogrow (`disk_grow`)

`agent37-orb-provider-disk-grow.timer` checks running provider-managed orbs every minute. The timer expands the disk when `used% >= threshold_percent` or `free_space < min_free_gb`, stopping at the shape cap.

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `disk_grow.enabled` | `boolean` | `true` | Set `false` to disable automatic resizing. |
| `disk_grow.step_gb` | `integer` | `5` | Disk added per resize step (GB). |
| `disk_grow.threshold_percent` | `integer` | `90` | Utilization percentage that triggers growth. |
| `disk_grow.min_free_gb` | `integer` | `1` | Minimum free space (GB) before triggering growth. |
| `disk_grow.dry_run` | `boolean` | `false` | Log resize decisions without calling the API. |

## Project Snapshots (`snapshots` and `snapshot_gc`)

Pausing an orb with `ORB_SNAPSHOT_ID` saves the filesystem as a private Agent37 template named `amp-snap-*`. New threads with a matching shared snapshot skip `.agents/setup`. The provider falls back to the base template if a snapshot is unavailable.

Shared snapshots expire at most 72 hours after the base image build, and per-member snapshots last up to 24 hours per [Amp docs](https://ampcode.com/docs/orbs/customizing). Agent37 bills every snapshot revision until the entire template is deleted per [Agent37 docs](https://www.agent37.com/docs/agents-api/instances/snapshot.md). The hourly cleanup timer deletes `amp-snap-*` templates older than `max_age_hours`.

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `snapshots.enabled` | `boolean` | `true` | Enable saving and restoring project snapshots. |
| `snapshot_gc.enabled` | `boolean` | `true` | Enable hourly cleanup of expired snapshot templates. |
| `snapshot_gc.max_age_hours` | `integer` | `72` | Retention window (`1`–`8760` hours) since last update. |

## Reclaiming Idle Orbs

Agent37 continues billing for a paused orb's disk after a thread is archived.

- **Recommended**: Enable **Idle Orb Cleanup** in Amp's provider settings (3–30 days of inactivity). Amp warns members and saves Git changes before deleting the orb.
- **Offline safety net**: Set `auto_delete_seconds` in `config.json` so Agent37 deletes stopped or sleeping instances while the provider host is offline. Unsaved Git changes are lost.

Deleting an orb leaves project snapshot templates in place until `snapshot_gc` removes them.

## Cache Relocation (`cache_dirs`)

Files outside `mount_path` share a 10 GB OS layer that resets on instance `update`. Cache relocation moves configured directories onto `mount_path` so caches persist and scale with `disk_grow`.

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `cache_dirs` | `array<string>` | See below | Relative paths under `/home/user` or absolute paths symlinked onto `<mount_path>/.orb-cache`. Set `[]` to disable. Rejects `.`, `..`, and empty segments. |

Default list:

```json
"cache_dirs": [
  ".cache", ".npm", ".bun/install/cache", ".local/share/pnpm/store",
  ".cargo/registry", ".cargo/git", "go/pkg/mod",
  ".gradle/caches", ".m2/repository", ".nuget/packages", ".yarn/berry/cache",
  "/tmp", "/nix",
  ".rustup", ".gradle/wrapper", ".m2/wrapper", ".local/share/NuGet/v3-cache",
  ".pnpm-store", ".bundle/cache", ".composer/cache", ".pub-cache",
  ".ivy2/cache", ".sbt/boot", ".conda/pkgs",
  "/var/cache/apt/archives", "/var/cache/pacman/pkg"
]
```

Changes apply on the next `spawn` without rebuilding images. Removing an entry leaves existing symlinks intact. Both images enable [Nix's `allow-symlinked-store`](https://nix.dev/manual/nix/2.36/command-ref/conf-file.html#conf-allow-symlinked-store); omit `/nix` if your builds require a physical `/nix` directory. Persistent boot hooks live at `~/.agent37/hooks/{post-image-update,post-restart}.sh` (symlinked to `<mount_path>/.agent37`). Large initial cache copies can delay first boot, so keep `disk_grow` enabled or size the disk accordingly.

## Orb Type Mapping (`orb_type_map`)

Define orb type names in **Amp Settings &rarr; Orbs &rarr; Edit Provider** and map them in `config.json`. `config.example.json` defines 16 shapes combining OS (`amp-orb` or `amp-orb-arch`), isolation (`default` container or `vm`), and sizes (`s`: 2 CPU / 4 GB, `m`: 4 CPU / 8 GB, `l`: 4 CPU / 16 GB, `xl`: 4 CPU / 32 GB). Shape names follow the pattern `s`–`xl`, `vm-s`–`vm-xl`, `arch-s`–`arch-xl`, and `vm-arch-s`–`vm-arch-xl`.

### Choosing Types & Regions

| Type | Startup & Features | Max Disk |
| :--- | :--- | :--- |
| **`default` (container)** | Fast startup (~1–3 s) and lower cost for general coding and tests. | `s`: 12 GB, `m`: 20 GB, `l`: 40 GB, `xl`: 80 GB |
| **`vm` / `performance`** | Full kernel isolation, Docker-in-Docker, and larger `/dev/shm` for headless browsers. | 2 vCPU / 4 GB: 60 GB; larger shapes: 100 GB |

| Region | Supported Types |
| :--- | :--- |
| `us` | `default`, `performance`, `vm` |
| `eu` | `vm`, `performance` |
| `ap-south` | `vm`, `performance` |

> [!WARNING]
> Template, region, and `mount_path` are locked when Agent37 creates an instance. Edits to `config.json` apply only to newly created orbs.

## Cost Optimization Tips

1. **Rely on `pause`**: Stopping idle orbs halts compute and memory billing, leaving only storage fees.
2. **Start at 5 GB disk**: Let `disk_grow` expand storage only when repositories and caches require more space.
3. **Enable Idle Orb Cleanup**: Remove orbs for archived threads instead of paying for idle disks.
