# Configuration Reference

The Agent37 Orb Provider is configured via two files residing in `$XDG_CONFIG_HOME/agent37-orb-provider/` (defaults to `~/.config/agent37-orb-provider/`):

1. **`config.json`**: Primary JSON configuration containing Agent37 credentials, defaults, timeouts, custom orb types, and disk autogrow policies.
2. **`env`** contains `AMP_ORB_PROVIDER_TOKEN`. The systemd service loads it as an `EnvironmentFile`.

> [!IMPORTANT]
> Both `config.json` and `env` contain sensitive secrets. Ensure permissions remain set to `0600` (`chmod 600 config.json env`).

---

## Configuration Profiles

### Minimal Example
```json
{
  "agent37_api_key": "sk_live_YOUR_AGENT37_KEY",
  "template": "amp-orb",
  "region": "us"
}
```

### Production Example (Recommended)
```json
{
  "agent37_api_key": "sk_live_YOUR_AGENT37_KEY",
  "template": "amp-orb",
  "region": "us",
  "type": "default",
  "resources": {"cpu": 2, "memory": 4, "disk": 5},
  "orb_type_map": {
    "s":         {"template": "amp-orb",      "type": "default",     "cpu": 2, "memory": 4,  "disk": 5},
    "m":         {"template": "amp-orb",      "type": "default",     "cpu": 4, "memory": 8,  "disk": 5},
    "l":         {"template": "amp-orb",      "type": "default",     "cpu": 4, "memory": 16, "disk": 5},
    "vm-m":      {"template": "amp-orb",      "type": "vm",          "cpu": 4, "memory": 8,  "disk": 5},
    "arch-m":    {"template": "amp-orb-arch", "type": "default",     "cpu": 4, "memory": 8,  "disk": 5}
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

---

## Detailed Field Reference

Fields are grouped below by functional domain.

### 1. Authentication & Endpoints

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `agent37_api_key` | `string` | **Required** | Your Agent37 workspace API key (`sk_live_...`). |
| `api_base` | `string` | `https://api.agent37.com` | Base URL for Agent37 control-plane REST API. |
| `exec_base` | `string` | `https://sandbox.agent37.app` | Base URL for Agent37 in-container execution API. |

### 2. Default Instance Sizing & Placement

These defaults apply whenever a job does not specify an `ORB_TYPE` or when the given type is omitted from `orb_type_map`.

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `template` | `string` | `amp-orb` | Choose `amp-orb` or `amp-orb-arch`. The same restriction applies to `orb_type_map` entries. |
| `region` | `string` | `us` | Region for new instances (`us`, `eu`, `ap-south`). |
| `type` | `string` | `default` | Virtualization backend: `default` (lightweight container), `performance`, or `vm` (microVM). |
| `resources` | `object` | `{"cpu":2,"memory":4,"disk":5}` | Default resource allocation for unmapped jobs. |
| `auto_delete_seconds` | `integer` or `null` | `null` | When set (3600 to 31536000), Agent37 itself deletes a new instance once it has stayed `stopped` or `sleeping` for this long, even while the provider is offline. Amp does not save the thread's Git changes first. |
| `mount_path` | `string` | `/home/user/workspace` | Mount point for the persistent storage volume. Relocated caches live under `<mount_path>/.orb-cache`. *Never mount on `/home/user` directly.* |
| `bootstrap_log` | `string` | `/home/user/.cache/amp/logs/bootstrap.log` | File that receives the bootstrap's standard output and error inside the container. Its directory is created before the bootstrap starts. Cache setup also writes here. A failed process check prints this file and the `cli.log` beside it, which is where the bootstrap's logger writes. |

### 3. Timeouts, Retries & Execution Budget

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `budget_seconds` | `integer` or `null` | `null` | Use 570 seconds for pauses that save snapshots and 270 seconds for other jobs. An explicit value applies to every job. |
| `api_timeout_seconds` | `integer` | `120` | Maximum timeout for individual HTTP requests to Agent37 API. |
| `start_timeout_seconds` | `integer` | `180` | Maximum seconds to poll until an instance transitions into `running`. |
| `exec_retry_attempts` | `integer` | `10` | Maximum retries for exec requests encountering transient errors (`409 try_again`, `5xx`). |
| `exec_retry_max_delay` | `integer` | `8` | Maximum backoff delay (in seconds) between exec retries. |
| `bootstrap_check_timeout_seconds` | `integer` | `120` | Maximum time for the background Exec PID to finish cache setup and run `amp orb bootstrap`. |
| `lock_wait_seconds` | `integer` | `60` | Maximum wait for an orb or snapshot lock. Dispatch also limits snapshot waits to the remaining job budget. Disk growth uses half this value for requests and retries under the lock. |
| `state_dir` | `string` | `null` | Directory for file locks. Automatically discovers `RUNTIME_DIRECTORY` or `$XDG_RUNTIME_DIR`. |
| `debug` | `boolean` | `false` | When `true`, logs every HTTP method, path, and status code. (Never logs authorization tokens or payloads). |

### 4. Disk Autogrow (`disk_grow`)

The provider includes an automated disk resize subsystem executed periodically by systemd timer (`agent37-orb-provider-disk-grow.timer`).

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `disk_grow.enabled` | `boolean` | `true` | When `false`, timer runs exit immediately without performing API calls. |
| `disk_grow.step_gb` | `integer` | `5` | Disk increment added to current disk size on resize. |
| `disk_grow.threshold_percent` | `integer` | `90` | Percentage of disk utilization that triggers an expansion. |
| `disk_grow.min_free_gb` | `integer` | `1` | Free storage threshold in GB; expands if available space drops below this. |
| `disk_grow.dry_run` | `boolean` | `false` | When `true`, logs expansion decisions without calling the resize endpoint. |

## Project Snapshots (`snapshots` and `snapshot_gc`)

When Amp sends `pause` with `ORB_SNAPSHOT_ID`, the provider stops the instance and saves its filesystem as a private Agent37 workspace template. A later `spawn` with that ID can use the template for a new instance. The provider falls back to the base template if the snapshot is unavailable or Agent37 rejects it. Existing instances keep their own disks.

[Amp](https://ampcode.com/docs/orbs/customizing) skips `.agents/setup` for a matching shared snapshot. It can restore a stale snapshot and run setup again. Shared snapshots expire at most 72 hours after the original base image build. Refreshing a snapshot does not reset that clock. Per-member snapshots last up to 24 hours and rerun setup.

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `snapshots.enabled` | `boolean` | `true` | Save and restore project snapshots. When `false`, `ORB_SNAPSHOT_ID` is ignored and every new thread starts from the base template. |
| `snapshot_gc.enabled` | `boolean` | `true` | Run the hourly snapshot cleanup timer. When `false`, the timer exits without calling Agent37. |
| `snapshot_gc.max_age_hours` | `integer` | `72` | Keep templates for 1 to 8760 hours after the last update. If the update time is missing, use the creation time. |

Each save under the same ID adds a revision. [Agent37](https://www.agent37.com/docs/agents-api/instances/snapshot.md) bills every revision until the whole template is deleted. The provider measures retention from the last template update, so charges can continue after Amp stops using a snapshot.

The hourly cleanup job locks each candidate and checks its age again. It only deletes workspace templates with names starting with `amp-snap-` and descriptions starting with `Amp snapshot `. Deletion leaves existing instances intact.

## Reclaiming Idle Orbs

Agent37 keeps billing for a paused orb's disk, even after you archive the thread.

Enable **Idle Orb Cleanup** in Amp's provider settings and choose 3 to 30 days of inactivity. Amp warns thread members and saves Git changes for the next orb before sending a `delete` job. Other files are lost.

If the provider goes offline, `auto_delete_seconds` lets Agent37 delete stopped or sleeping instances after the configured interval. Agent37 does not save Git changes first.

Deleting an orb leaves its project snapshot template in place until the hourly cleanup job removes it.

### 6. Cache Relocation (`cache_dirs`)

Writes outside `mount_path` share a 10 GB OS layer. Agent37 keeps that layer across stops, starts, restarts, resizes and host moves. An instance `update` resets it. Cache relocation moves directories onto the data disk, where autogrow can expand them, and links the original paths to the mounted copies.

The provider passes the initial list in `ORB_CACHE_DIRS` when it creates the instance. Each spawn saves the current list to `<mount_path>/.orb-cache/cache_dirs` and runs the migration script before starting Amp. On boot, the entrypoint prefers the saved list, even when empty. Changes take effect on the next spawn without an image rebuild. Removing a path from the list leaves existing symlinks in place.

Both images enable [Nix's `allow-symlinked-store`](https://nix.dev/manual/nix/2.36/command-ref/conf-file.html#conf-allow-symlinked-store) so `/nix` can point to the data disk. Builds that resolve symlinks can record the underlying path and become less portable. Omit `/nix` before creating an instance if your builds require a physical `/nix` directory.

Relative paths are resolved under `/home/user` and stored at `<mount_path>/.orb-cache/<path>`. Absolute paths are stored at `<mount_path>/.orb-cache/<path without leading slash>`, so `/tmp` maps to `.orb-cache/tmp` and `/nix` maps to `.orb-cache/nix`.

On spawn, the provider uses the running instance's `mount_path`, even if the configured path has changed. If the instance reports no usable path or the directory is missing, bootstrap continues without relocating caches.

For caches and `~/.agent37`, the script builds a temporary directory on the mount. It links existing mounted files into that directory and copies missing files from the original. If a file exists in both places, the mounted copy wins. The script keeps the previous directory until it creates the symlink and restores it if linking fails. It leaves existing symlinks alone, even if they point outside the mount.

On first boot and after an `update`, the script replaces a real `/tmp` directory with a link to an empty directory with mode `1777` so stale sockets and locks do not linger. A lock keeps the boot and spawn runs from overlapping.

The image runs `tini` as PID 1 to reap orphaned processes. After cache relocation, the entrypoint runs two hooks in the background. It runs `post-image-update.sh` for up to 900 seconds when `AGENT37_RUNTIME_IMAGE_REF` changes, then `post-restart.sh` for up to 300 seconds on every boot. The entrypoint creates missing hooks in `~/.agent37/hooks` with comments only.

The entrypoint links `~/.agent37` to `<mount_path>/.agent37` so hooks survive an instance `update`. New instances store the mount path in `ORB_MOUNT_PATH`. On boot, instances without this variable use `/home/user/workspace`.

The installer clears any old `entrypoint` override after a build so the image's own entrypoint runs. It records the base image digest, the build context hash (including the generated Dockerfile), and the published image digest in `$XDG_DATA_HOME/agent37-orb-provider/build-state.json`. It skips a build only when all three match. Replacing the remote image or upgrading from a state file without a published digest triggers a rebuild.

Cloud builds require a workspace wallet balance and time out after 45 minutes. On failure, the installer shows the tail of the build log and checks the existing template. Installation and upgrade require usable builds of both `amp-orb` and `amp-orb-arch`, regardless of the default template.

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `cache_dirs` | `array<string>` | See below | Relative paths under `/home/user` or absolute paths to relocate onto `mount_path`. Set to `[]` to disable cache relocation. Paths must not contain `.` or `..` components or empty components. |

Default value:

```json
"cache_dirs": [
  ".cache",
  ".npm",
  ".bun/install/cache",
  ".local/share/pnpm/store",
  ".cargo/registry",
  ".cargo/git",
  "go/pkg/mod",
  ".gradle/caches",
  ".m2/repository",
  ".nuget/packages",
  ".yarn/berry/cache",
  "/tmp",
  "/nix",
  ".rustup",
  ".gradle/wrapper",
  ".m2/wrapper",
  ".local/share/NuGet/v3-cache",
  ".pnpm-store",
  ".bundle/cache",
  ".composer/cache",
  ".pub-cache",
  ".ivy2/cache",
  ".sbt/boot",
  ".conda/pkgs",
  "/var/cache/apt/archives",
  "/var/cache/pacman/pkg"
]
```

Large caches can delay the first boot. Allow enough free space on `mount_path` for missing files and directory entries. If a copy fails, the script keeps the original directory and retries on the next boot or spawn. Keep `disk_grow` enabled or size the mounted disk for the relocated data.

The script skips mount points and uses passwordless `sudo` for absolute paths whose parent directory is not writable. Check `/home/user/.cache/amp/logs/bootstrap.log` for migration errors during spawn.

---

## Orb Type Mapping (`orb_type_map`)

Amp lets users assign specific "Orb Types" to threads or repositories. You configure these type names in **Amp Settings &rarr; Orbs &rarr; Edit Provider**, then map them to Agent37 specifications in `config.json`.

### Example 16-Shape Matrix
`config.example.json` defines a standard 16-type matrix covering:
- **OS**: Official (`amp-orb`) vs Arch Linux (`amp-orb-arch`)
- **Isolation**: Container (`default`) vs MicroVM (`vm`)
- **Sizes**: S (2 CPU/4GB), M (4 CPU/8GB), L (4 CPU/16GB), XL (4 CPU/32GB)

```json
{
  "orb_type_map": {
    "s":          {"template":"amp-orb",      "type":"default", "cpu":2, "memory":4,  "disk":5},
    "m":          {"template":"amp-orb",      "type":"default", "cpu":4, "memory":8,  "disk":5},
    "l":          {"template":"amp-orb",      "type":"default", "cpu":4, "memory":16, "disk":5},
    "xl":         {"template":"amp-orb",      "type":"default", "cpu":4, "memory":32, "disk":5},
    "vm-s":       {"template":"amp-orb",      "type":"vm",      "cpu":2, "memory":4,  "disk":5},
    "vm-m":       {"template":"amp-orb",      "type":"vm",      "cpu":4, "memory":8,  "disk":5},
    "vm-l":       {"template":"amp-orb",      "type":"vm",      "cpu":4, "memory":16, "disk":5},
    "vm-xl":      {"template":"amp-orb",      "type":"vm",      "cpu":4, "memory":32, "disk":5},
    "arch-s":     {"template":"amp-orb-arch", "type":"default", "cpu":2, "memory":4,  "disk":5},
    "arch-m":     {"template":"amp-orb-arch", "type":"default", "cpu":4, "memory":8,  "disk":5},
    "arch-l":     {"template":"amp-orb-arch", "type":"default", "cpu":4, "memory":16, "disk":5},
    "arch-xl":    {"template":"amp-orb-arch", "type":"default", "cpu":4, "memory":32, "disk":5},
    "vm-arch-s":  {"template":"amp-orb-arch", "type":"vm",      "cpu":2, "memory":4,  "disk":5},
    "vm-arch-m":  {"template":"amp-orb-arch", "type":"vm",      "cpu":4, "memory":8,  "disk":5},
    "vm-arch-l":  {"template":"amp-orb-arch", "type":"vm",      "cpu":4, "memory":16, "disk":5},
    "vm-arch-xl": {"template":"amp-orb-arch", "type":"vm",      "cpu":4, "memory":32, "disk":5}
  }
}
```

### Choosing Shapes and Types
- **Default Containers (`"type": "default"`)**:
  - Starts in ~1–3 seconds.
  - Lower baseline cost.
  - Ideal for standard coding, unit tests, and light web backends.
  - Disk maximum caps: `s`: 12 GB, `m`: 20 GB, `l`: 40 GB, `xl`: 80 GB.
- **MicroVM (`"type": "vm"`)**:
  - Full Linux kernel isolation, `/dev/shm` capacity, Docker-in-Docker support, and headless browser automation (Playwright/Puppeteer).
  - VM and Performance instances allow 60 GB on the 2 vCPU, 4 GB RAM shape and 100 GB on larger shapes.
  - Required if running in European (`eu`) or Asia Pacific (`ap-south`) regions.

> [!WARNING]
> **Instance Immutability**:
> Once created, an instance's template, region, and initial mount path are permanently locked. Modifying an orb type in `config.json` only takes effect for newly created orbs.

---

## Disk Autogrow Deep Dive

### How Autogrow Operates
1. `agent37-orb-provider-disk-grow.timer` runs `disk-grow.sh` every minute.
2. It fetches all instances tagged with `metadata.amp_orb_id`, including instances created from project snapshot templates.
3. For running instances below the size limit, it checks the latest Agent37 disk sample. If the sample is invalid, older than 120 seconds or for a different disk size, it runs `df -P -k` on the instance's `mount_path`. It skips this fallback if the path is missing or unsafe.
4. If `used% >= threshold_percent` (default 90%) OR `free_space < min_free_gb` (default 1GB):
   - Computes new disk: `min(current_disk + step_gb, max_disk_for_shape)`.
   - Calls `POST /v1/instances/{id}/resize`.
5. If Agent37 returns `202 Accepted`, the provider releases the orb lock and polls until `resources.disk` reaches the requested size. The instance can already report `running` while the resize is pending.

Relocated cache directories live under `mount_path`, so their growth triggers autogrow together with repositories and other workspace files.

Disk expansion usually keeps the instance running. Agent37 may move the instance to another host if the current host lacks capacity. Both the OS layer and the workspace survive the move.

---

## Region & Cost Considerations

| Region | Supported Instance Types | Notes |
| :--- | :--- | :--- |
| `us` | `default`, `performance`, `vm` | Only region supporting lightweight container instances. |
| `eu` | `vm`, `performance` | Must specify `"type": "vm"` or `"performance"`. |
| `ap-south` | `vm`, `performance` | Must specify `"type": "vm"` or `"performance"`. |

### Cost Optimization Tips
1. **Rely on `pause`**: Amp automatically calls `pause` when a thread goes idle. Pausing an instance immediately stops compute and memory charges on Agent37, leaving only nominal storage fees.
2. **Start Small**: Start orbs at 5 GB initial disk; let the autogrow subsystem incrementally scale storage up to the shape cap only when repositories actually need it.
