# Development & Testing Guide

This guide is for contributors and developers modifying, testing, and debugging the Agent37 Orb Provider scripts.

---

## 1. Architecture & Design Principles

### Why Bash & REST API?
- **Zero Runtime Dependencies**: The provider runs on any standard Linux distribution using only core tools (`bash`, `curl`, `jq`, `flock`). No Python virtual environments, Node.js runtimes, or Go compilation needed.
- **Direct REST Integration**: The official `agent37` CLI manages templates and SSH keys, but does not provide lifecycle control (`/start`, `/stop`, `/resize`) or programmatic container execution (`/exec`). Direct REST API calls eliminate intermediary CLI latency.

### Key Architectural Tenets
1. **Safe retries**: The provider finds existing instances by `metadata.amp_orb_id` and uses a valid `ORB_ID` as the create request's `Idempotency-Key`. Deletion treats HTTP 404 as success. Disk growth respects the shape limit.
2. **Dispatch timeouts**: The provider reserves 30 seconds of Amp's time limit by default. Snapshot pauses get 570 seconds and other jobs get 270 seconds.
3. **Clean boots**: A normal pause uses `/stop`. If the instance is sleeping, `spawn` uses `/restart` to discard stale `amp orb bootstrap` processes.

---

## 2. Codebase Organization

| File | Purpose |
| :--- | :--- |
| **`common.sh`** | Shared Agent37 REST client, retry logic, logging, locks, and snapshot helpers for `dispatch.sh`, `disk-grow.sh`, and `snapshot-gc.sh`. |
| **`dispatch.sh`** | Handles `spawn`, `pause`, and `delete`, including project snapshot creation, restore, and bootstrap. |
| **`install.sh`** | Builds and verifies template images, installs the Amp CLI, and manages systemd user units. |
| **`bootstrap-cache.sh`** | Runs inside the orb before bootstrap and from the baked image entrypoint. Relocates configured cache directories from the OS layer onto `mount_path` and leaves symlinks behind. |
| **`orb-entrypoint.sh`** | Runs under `tini`, relocates caches, starts `~/.agent37/hooks` in the background, and supervises `sleep infinity`. |
| **`hooks/*.sh`** | Default comments-only `post-image-update.sh` and `post-restart.sh` seeded into new instances. |
| **`disk-grow.sh`** | Checks Agent37 metrics for running orbs, falls back to `df` and grows disks in steps. |
| **`snapshot-gc.sh`** | Hourly cleanup routine that deletes expired `amp-snap-*` project snapshot templates from Agent37. |
| **`config.example.json`** | Reference configuration with complete 16-shape matrix and default values. |
| **`env.example`** | Reference environment file containing `AMP_ORB_PROVIDER_TOKEN`. |
| **`*.service` / `*.timer`** | Production systemd user units configured with XDG directory specifiers. |

---

## 3. Local Verification & Static Checks

All scripts must pass strict linting and formatting before submitting changes:

```bash
# 1. Syntax check
bash -n common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh hooks/*.sh
sh -n bootstrap-cache.sh orb-entrypoint.sh

# 2. ShellCheck with external source resolution (-x allows following sourced files)
shellcheck -x common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 3. Code formatting with shfmt
# (Ensure shfmt is installed: nix shell nixpkgs#shfmt --command shfmt -d common.sh ...)
shfmt -d common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 4. Verify systemd user units syntax
systemd-analyze --user verify agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.service agent37-orb-provider-disk-grow.timer \
  agent37-orb-provider-snapshot-gc.service agent37-orb-provider-snapshot-gc.timer
```

---

## 4. Test Scenarios & Edge Cases Matrix

When modifying provider logic, verify against the following test scenarios:

### Lifecycle & Dispatch (`dispatch.sh`)
- [ ] **Clean Spawn**: Instance does not exist &rarr; creates instance, waits for `running`, executes `amp orb bootstrap`, verifies process within timeout.
- [ ] **Create Sent Again**: Create returns `503 no_capacity` or no answer &rarr; the dispatch sends it again with the same `Idempotency-Key`, up to three attempts. A failed create that left an instance behind is reused, never duplicated.
- [ ] **Missing Bootstrap**: `amp orb bootstrap` is not running &rarr; the error also lists the bootstrap's last lines from `~/.cache/amp/logs/cli.log`.
- [ ] A `spawn` can use a `saving` or `ready` snapshot without setting `type`, `region`, `disk` or an entrypoint override.
- [ ] A missing or failed snapshot, failed lookup or rejected create falls back to the base template.
- [ ] A snapshot pause saves a filesystem revision under the same name. A lost response does not trigger another save. A failed save leaves the old template intact and the pause succeeds.
- [ ] **Snapshot Cleanup**: `snapshot-gc.sh` locks and rechecks each template before deleting only expired workspace templates whose name starts with `amp-snap-` and description starts with `Amp snapshot `.
- [ ] **Spawn on Stopped Instance**: Instance is `stopped` &rarr; issues `POST /start` and boots.
- [ ] A `spawn` uses `/restart` for sleeping instances, including those in cold storage. A `pause` leaves parked instances alone.
- [ ] **Dead Instance Handling**: Instance status is `deleting` or `deleted` &rarr; waits for it to vanish completely, then creates a fresh instance.
- [ ] **Failed Instance Recovery**: Instance status is `failed` &rarr; deletes old instance and provisions a new one.
- [ ] **Exec 409 Race Condition**: Container reports `running`, but exec returns `409 try_again` &rarr; retries with exponential backoff (1s, 2s, 4s, 8s).
- [ ] Repeated transient errors stop at the dispatch deadline. Explicit `budget_seconds` overrides both defaults.
- [ ] **Sensitive Data Scrubbing**: With `"debug": true`, API requests are logged without leaking API keys, `ORB_TOKEN`, or Bearer headers.

### Derived Images and Boot Hooks (`orb-entrypoint.sh`)
- [ ] Install and upgrade create missing templates and reuse unchanged builds. Cloud builds pin both bases by digest and include the cache script, entrypoint and hooks. Changing `cache_dirs` alone skips the build. A failed rebuild can reuse an existing valid template.
- [ ] The image runs `tini` as PID 1 and unlocks `user` for SSH. After cache relocation, the entrypoint runs `post-image-update.sh` on image changes and `post-restart.sh` on every boot in the background.
- [ ] On spawn, `dispatch.sh` writes the current `cache_dirs` list to the mount and runs the script from the image. An empty list clears the saved list and skips migration. Bootstrap still starts if the image lacks the script.

### Cache Relocation (`bootstrap-cache.sh`)
- [ ] The script copies missing files into `<mount_path>/.orb-cache` before replacing home cache directories with symlinks. A retry after a failed copy preserves the original files and skips files already on the mount.
- [ ] **Absolute Paths**: Absolute paths such as `/nix` merge missing entries into the mounted copy and preserve existing content; `/tmp` is recreated with mode `1777` on the mount.
- [ ] **Privileges and Mounts**: Absolute paths use passwordless `sudo` when the parent is not writable; mount points and failed operations are skipped without failing bootstrap.
- [ ] **Idempotence**: Repeated spawns keep existing target content and leave valid symlinks unchanged.
- [ ] The script keeps existing symlinks even when they point outside the mount.
- [ ] **Edge Cases**: Missing mount paths, non-directory paths, and nested entries are skipped safely without failing bootstrap.
- [ ] **Configuration**: `cache_dirs: []` disables relocation; `.`/`..` components and empty components are rejected.

### Disk Autogrow (`disk-grow.sh`)
- [ ] **Metadata Filtering**: Non-provider instances or instances without `metadata.amp_orb_id` are strictly ignored.
- [ ] **Snapshot Templates**: Instances created from `amp-snap-*` templates carry `metadata.amp_orb_id` and are monitored.
- [ ] **Step Increment**: Expands in 5 GB steps up to the shape limit (e.g. `s`: 5 &rarr; 10 &rarr; 12 GB; `m`: 5 &rarr; 10 &rarr; 15 &rarr; 20 GB).
- [ ] **VM Disk Caps**: A 2 CPU / 4 GB `vm` or `performance` instance stops growing at 60 GB; every larger one at 100 GB.
- [ ] Fresh disk metrics avoid Exec. Stale or missing samples trigger a `df` check.
- [ ] After HTTP 202, a running instance with its old disk size still needs polling. Stop when the disk reaches the target, the instance fails or the wait times out.
- [ ] **Robust Output Parsing**: Handles variations in `df` output (empty lines, CRLF, trailing newlines).
- [ ] **Dry Run Mode**: `"disk_grow": {"dry_run": true}` logs decisions without invoking the resize endpoint.

### Installer (`install.sh`)
- [ ] **Template Validation**: The installer clears old entrypoint overrides and stops if either template lacks a usable build, even with `--no-update-images`.
- [ ] **Idempotent Upgrade**: On an existing installation, `./install.sh install` asks only for missing setup values. A second run skips the completed prompts. With `--non-interactive`, explicit configuration options update their settings and omitted options keep their saved values.
- [ ] **Graceful Uninstall**: `./install.sh uninstall -y` stops services, removes units and configurations, and disables user linger if originally enabled.
- [ ] **Snapshot GC Timer**: Install enables `agent37-orb-provider-snapshot-gc.timer` unless `snapshot_gc.enabled` is `false`; uninstall disables and removes it.

---

## 5. Live Smoke Test against Agent37

To run an end-to-end smoke test against a real Agent37 workspace:

```bash
api_key="sk_live_YOUR_KEY"

# 1. Create a test sandbox instance
instance_json=$(curl -fsSL -X POST https://api.agent37.com/v1/instances \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{
    "template": "amp-orb",
    "name": "test-smoke-instance",
    "metadata": {"test": "true"}
  }')
instance_id=$(jq -r .id <<< "$instance_json")
echo "Created instance: $instance_id"

# 2. Wait for instance to become running
while :; do
  status=$(curl -fsSL "https://api.agent37.com/v1/instances/$instance_id" \
    -H "Authorization: Bearer $api_key" | jq -r .status)
  echo "Current status: $status"
  [ "$status" = "running" ] && break
  sleep 2
done

# 3. Test exec execution
curl -fsSL -X POST "https://sandbox.agent37.app/v1/instances/$instance_id/exec" \
  -H "X-Agent37-Key: $api_key" \
  -H "Content-Type: application/json" \
  -d '{"command": ["bash", "-c", "id && sudo -n true && amp --version"]}' | jq .

# 4. Clean up test instance
curl -fsSL -X DELETE "https://api.agent37.com/v1/instances/$instance_id" \
  -H "Authorization: Bearer $api_key"
echo "Instance deleted."
```
