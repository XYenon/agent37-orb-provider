# Development & Testing Guide

This guide is for contributors and developers modifying, testing, and debugging the Agent37 Orb Provider scripts.

---

## 1. Architecture & Design Principles

### Why Bash & REST API?
- **Zero Runtime Dependencies**: The provider runs on any standard Linux distribution using only core tools (`bash`, `curl`, `jq`, `flock`). No Python virtual environments, Node.js runtimes, or Go compilation needed.
- **Direct REST Integration**: The official `agent37` CLI manages templates and SSH keys, but does not provide lifecycle control (`/start`, `/stop`, `/resize`) or programmatic container execution (`/exec`). Direct REST API calls eliminate intermediary CLI latency.

### Key Architectural Tenets
1. **Idempotence First**: Network requests and jobs may be interrupted, re-dispatched by Amp, or retried on timeout. Spawning checks for existing instances by `metadata.amp_orb_id`; deleting handles 404 gracefully; resizing caps at shape maximums.
2. **Unified Wall-Clock Budget**: All wait loops and HTTP calls deduct elapsed time against `budget_seconds` (270s). A job fails fast with a clean error rather than hanging past Amp's 5-minute timeout.
3. **Clean Process Lifecycle**: Restoring container memory checkpoints from sleep frequently leaves zombie or conflicting `amp orb bootstrap` processes. The provider explicitly issues a `stop` before `start` to guarantee clean container process tables.

---

## 2. Codebase Organization

| File | Purpose |
| :--- | :--- |
| **`common.sh`** | Shared Agent37 REST API client, HTTP retry handler, error classification, logging formatter, and budget calculation. Sourced by `dispatch.sh` and `disk-grow.sh`. |
| **`dispatch.sh`** | Core Amp dispatch contract handler. Receives `ORB_OPERATION` (`spawn`, `pause`, `delete`) and orchestrates instance creation, transitions, and bootstrap execution. |
| **`bootstrap-cache.sh`** | Runs inside the orb before bootstrap and from the baked image entrypoint. Relocates configured cache directories from the OS layer onto `mount_path` and leaves symlinks behind. |
| **`orb-entrypoint.sh`** | Runs under `tini`, relocates caches, starts `~/.agent37/hooks` in the background, and supervises `sleep infinity`. |
| **`hooks/*.sh`** | Default comments-only `post-image-update.sh` and `post-restart.sh` seeded into new instances. |
| **`disk-grow.sh`** | Automated background disk expansion routine. Inspects running orbs, queries `df`, and resizes storage incrementally. |
| **`install.sh`** | Turnkey interactive and headless installer, template image builder/verifier, Amp CLI bootstrap, and systemd user unit manager. |
| **`config.example.json`** | Reference configuration with complete 16-shape matrix and default values. |
| **`env.example`** | Reference environment file containing `AMP_ORB_PROVIDER_TOKEN`. |
| **`*.service` / `*.timer`** | Production systemd user units configured with XDG directory specifiers. |

---

## 3. Local Verification & Static Checks

All scripts must pass strict linting and formatting before submitting changes:

```bash
# 1. Syntax check
bash -n common.sh dispatch.sh disk-grow.sh cleanup.sh install.sh hooks/*.sh
sh -n bootstrap-cache.sh orb-entrypoint.sh

# 2. ShellCheck with external source resolution (-x allows following sourced files)
shellcheck -x common.sh dispatch.sh disk-grow.sh cleanup.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 3. Code formatting with shfmt
# (Ensure shfmt is installed: nix shell nixpkgs#shfmt --command shfmt -d common.sh ...)
shfmt -d common.sh dispatch.sh disk-grow.sh cleanup.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 4. Verify systemd user units syntax
systemd-analyze --user verify agent37-orb-provider.service agent37-orb-provider-disk-grow.service agent37-orb-provider-disk-grow.timer
```

---

## 4. Test Scenarios & Edge Cases Matrix

When modifying provider logic, verify against the following test scenarios:

### Lifecycle & Dispatch (`dispatch.sh`)
- [ ] **Clean Spawn**: Instance does not exist &rarr; creates instance, waits for `running`, executes `amp orb bootstrap`, verifies process within timeout.
- [ ] **Spawn on Stopped Instance**: Instance is `stopped` &rarr; issues `POST /start` and boots.
- [ ] **Spawn on Sleeping Instance**: Instance is `sleeping` &rarr; issues `POST /stop` first (to discard memory checkpoint), then `POST /start`.
- [ ] **Cold Storage Sleeping**: Instance is parked in cold storage (`stop` returns `400`) &rarr; ignores 400 and calls `/start` directly.
- [ ] **Dead Instance Handling**: Instance status is `deleting` or `deleted` &rarr; waits for it to vanish completely, then creates a fresh instance.
- [ ] **Failed Instance Recovery**: Instance status is `failed` &rarr; deletes old instance and provisions a new one.
- [ ] **Exec 409 Race Condition**: Container reports `running`, but exec returns `409 try_again` &rarr; retries with exponential backoff (1s, 2s, 4s, 8s).
- [ ] **Wall-Clock Budget Depletion**: API repeatedly returns 409 &rarr; aborts cleanly when `budget_seconds` (270s) expires; curl timeouts are dynamically clamped.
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
- [ ] **Template Filtering**: Only instances matching the active `template` or entries in `orb_type_map` are monitored.
- [ ] **Step Increment**: Expands in 5 GB steps up to the shape limit (e.g. `s`: 5 &rarr; 10 &rarr; 12 GB; `m`: 5 &rarr; 10 &rarr; 15 &rarr; 20 GB).
- [ ] **Live Migration (HTTP 202)**: Cloud migration in progress &rarr; polls until instance status returns to `running`.
- [ ] **Robust Output Parsing**: Handles variations in `df` output (empty lines, CRLF, trailing newlines).
- [ ] **Dry Run Mode**: `"disk_grow": {"dry_run": true}` logs decisions without invoking the resize endpoint.

### Installer (`install.sh`)
- [ ] **Template Validation**: The installer clears old entrypoint overrides and stops if either template lacks a usable build, even with `--no-update-images`.
- [ ] **Idempotent Upgrade**: On an existing installation, `./install.sh install` asks only for missing setup values. A second run skips the completed prompts. With `--non-interactive`, explicit configuration options update their settings and omitted options keep their saved values.
- [ ] **Graceful Uninstall**: `./install.sh uninstall -y` stops services, removes units and configurations, and disables user linger if originally enabled.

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
