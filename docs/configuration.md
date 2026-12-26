# Configuration Reference

The Agent37 Orb Provider is configured via two files residing in `$XDG_CONFIG_HOME/agent37-orb-provider/` (defaults to `~/.config/agent37-orb-provider/`):

1. **`config.json`**: Primary JSON configuration containing Agent37 credentials, defaults, timeouts, custom orb types, and disk autogrow policies.
2. **`env`** contains `AMP_ORB_PROVIDER_TOKEN` and, for workspace cleanup, `AMP_M2M_CLIENT_SECRET`. The systemd services load it as an `EnvironmentFile`.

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
  "budget_seconds": 270,
  "debug": false,
  "disk_grow": {
    "enabled": true,
    "step_gb": 5,
    "threshold_percent": 90,
    "min_free_gb": 1,
    "dry_run": false
  }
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
| `resources` | `object` | `{"cpu":2,"memory":4,"disk":2}` | Default resource allocation for unmapped jobs. |
| `mount_path` | `string` | `/home/user/workspace` | Mount point for the persistent storage volume. *Never mount on `/home/user` directly.* |
| `bootstrap_log` | `string` | `/home/user/.amp-bootstrap.log` | Destination path for the bootstrap agent logs inside the container. |

### 3. Timeouts, Retries & Execution Budget

| JSON Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `budget_seconds` | `integer` | `270` | Total wall-clock budget for one dispatch job. (Amp times out at 300s). All HTTP timeouts and wait loops are dynamically clamped to this remainder. |
| `api_timeout_seconds` | `integer` | `120` | Maximum timeout for individual HTTP requests to Agent37 API. |
| `start_timeout_seconds` | `integer` | `180` | Maximum seconds to poll until an instance transitions into `running`. |
| `exec_retry_attempts` | `integer` | `10` | Maximum retries for exec requests encountering transient errors (`409 try_again`, `5xx`). |
| `exec_retry_max_delay` | `integer` | `8` | Maximum backoff delay (in seconds) between exec retries. |
| `bootstrap_check_timeout_seconds` | `integer` | `120` | Maximum wait time for the `amp orb bootstrap` process to register in process table. |
| `lock_wait_seconds` | `integer` | `60` | Time dispatch waits for an Orb lock. Cleanup and disk grow cap their locked requests and retry waits at half this value. |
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

### 5. Archived Sandbox Cleanup (`cleanup`)

Use one Amp orb provider per Agent37 workspace. The hourly timer finds instances by `metadata.amp_orb_id`, including instances created before cleanup was installed. An instance is eligible when it is stopped or sleeping, its Amp thread is archived, and the thread's `updatedAt` is at least `retention_days` days old. The first scan can delete an instance that already meets these conditions. The service starts with the oldest eligible thread and checks all conditions again before deleting each instance and its disk. The Amp thread remains available. A later message starts a fresh orb, and files that existed only on the deleted disk are lost.

| JSON Key | Default | Description |
| --- | --- | --- |
| `cleanup.enabled` | `true` | Set to `false` to disable cleanup. The installer disables the timer and stops any running scan. |
| `cleanup.mode` | `personal` | Use the saved Amp CLI login in `personal` mode or set `workspace` to use M2M. The interactive installer asks for this mode when cleanup is enabled and no mode is saved. |
| `cleanup.retention_days` | `7` | Minimum number of days since the archived thread's last update. |
| `cleanup.dry_run` | `false` | Set to `true` to log eligible instances without deleting them. |
| `cleanup.m2m_client_id` | `null` | Workspace M2M OAuth client ID. |
| `cleanup.amp_base` | `https://ampcode.com` | Amp server origin. Use the workspace's required custom domain if applicable. |
| `cleanup.m2m_token_url` | `https://auth.ampcode.com/oauth2/token` | OAuth client credentials endpoint. |

For a workspace provider, create an Amp M2M application in the same workspace with the `amp.api:threads.meta:read` scope. Set `cleanup.mode` to `workspace`, put the client ID in `cleanup.m2m_client_id`, and put `AMP_M2M_CLIENT_SECRET` in `env`. The scan requires both credentials.

For a personal provider, set `cleanup.mode` to `personal` and use the provider owner's Amp CLI account. The interactive installer checks the saved login and runs `amp login` if needed. For a manual setup, run `amp login` as the system user that runs the provider.

To disable cleanup manually, set `cleanup.enabled` to `false`, disable the timer, and stop the service.

```bash
systemctl --user disable --now agent37-orb-provider-cleanup.timer
systemctl --user stop agent37-orb-provider-cleanup.service
```

Review runs with `journalctl --user -u agent37-orb-provider-cleanup.service`. If a DELETE times out, the service logs an unknown outcome and checks eligibility again on the next scan. A spawn that sees the instance as `deleting` waits for it to disappear before creating a fresh orb. If the instance still appears stopped, a spawn may start it while the earlier DELETE is pending. The public API does not document a state precondition or how it orders those requests. [Agent37 DELETE reference](https://www.agent37.com/docs/agents-api/instances/delete)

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
2. It fetches all instances tagged with `metadata.amp_orb_id` matching your configured templates.
3. It runs `df -P -k` on the `mount_path` reported by each running instance. It skips instances that report no usable path.
4. If `used% >= threshold_percent` (default 90%) OR `free_space < min_free_gb` (default 1GB):
   - Computes new disk: `min(current_disk + step_gb, max_disk_for_shape)`.
   - Calls `POST /v1/instances/{id}/resize`.
5. If the current host cannot accommodate the expansion, Agent37 performs a live instance migration (`202 Accepted`) while preserving disk contents.

> [!CAUTION]
> **Container Re-creation**: Resizing increases the persistent disk without data loss, but **re-creates the container**, which resets ephemeral in-memory state. Agent37 keeps the whole disk across resize, including the operating-system layer and `/home/user/workspace`; only an instance `update` resets the operating-system layer outside `mount_path`.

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
