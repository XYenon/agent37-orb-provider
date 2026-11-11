# Configuration Reference

The Agent37 Orb Provider is configured via two files residing in `$XDG_CONFIG_HOME/agent37-orb-provider/` (defaults to `~/.config/agent37-orb-provider/`):

1. **`config.json`**: Primary JSON configuration containing Agent37 credentials, defaults, timeouts, custom orb types, and disk autogrow policies.
2. **`env`**: Shell environment file containing only `AMP_ORB_PROVIDER_TOKEN`. (Separated so the Amp CLI can inherit the token via systemd `EnvironmentFile` without exposing API keys).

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
| `template` | `string` | `amp-orb` | Workspace template registered in Agent37. |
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
| `lock_wait_seconds` | `integer` | `60` | Wait timeout for acquiring the local file lock for a specific `ORB_ID`. |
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
  - Maximum disk cap: 100 GB.
  - Required if running in European (`eu`) or Asia Pacific (`ap-south`) regions.

> [!WARNING]
> **Instance Immutability**:
> Once created, an instance's template, region, and initial mount path are permanently locked. Modifying an orb type in `config.json` only takes effect for newly created orbs.

---

## Disk Autogrow Deep Dive

### How Autogrow Operates
1. `agent37-orb-provider-disk-grow.timer` runs `disk-grow.sh` every minute.
2. It fetches all instances tagged with `metadata.amp_orb_id` matching your configured templates.
3. For each active (`running`) instance, it issues a non-blocking `df -P -k` on `mount_path`.
4. If `used% >= threshold_percent` (default 90%) OR `free_space < min_free_gb` (default 1GB):
   - Computes new disk: `min(current_disk + step_gb, max_disk_for_shape)`.
   - Calls `POST /v1/instances/{id}/resize`.
5. If the current host cannot accommodate the expansion, Agent37 performs a live instance migration (`202 Accepted`) while preserving disk contents.

> [!CAUTION]
> **Container Re-creation**: Resizing increases the persistent disk in place without data loss, but **re-creates the container**, which resets ephemeral in-memory state. Persistent files under `/home/user/workspace` remain intact.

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
