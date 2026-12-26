# Development & Testing Guide

Contributors modifying the Agent37 Orb Provider can use this guide for internals, file layout, linting, edge-case testing, and smoke tests.

## 1. Design Principles

- **Minimal host dependencies**: Bash scripts rely only on `curl`, `jq`, `tar`, `sha256sum`, and `flock`.
- **Direct REST integration**: The scripts call Agent37's REST API directly for lifecycle (`/start`, `/stop`, `/resize`) and execution (`/exec`) to avoid CLI overhead.
- **Safe retries & idempotency**: Lookups match `metadata.amp_orb_id`. Create requests pass valid `ORB_ID` values as `Idempotency-Key`. Delete treats HTTP 404 as success. Disk growth respects shape caps.
- **Clean boots**: Normal pauses call `/stop`. Waking sleeping or cold-storage instances calls `/restart` to drop stale `amp orb bootstrap` processes.
- **Timeout budgeting**: Dispatch reserves 30 s of Amp's limit by default (570 s for snapshot pauses, 270 s otherwise) and caps HTTP requests to the remaining budget.

## 2. Codebase Organization

| File | Purpose |
| :--- | :--- |
| `common.sh` | Shared REST client, retry/backoff logic, logging, locking, and snapshot helpers. |
| `dispatch.sh` | Implements `spawn`, `pause`, and `delete`, including snapshot handling and bootstrap checks. |
| `install.sh` | Resolves base image digests via OCI Registry v2, runs `/v1/template-builds`, tracks `build-state.json`, installs the Amp CLI, and manages systemd user units. |
| `bootstrap-cache.sh` | POSIX `sh` script that relocates configured directories onto `<mount_path>/.orb-cache` with temp-dir staging, symlink safety, and `sudo` fallback. |
| `orb-entrypoint.sh` | Runs under `tini`, invokes cache relocation, starts `~/.agent37/hooks` in the background (`post-image-update.sh`: 900 s cap; `post-restart.sh`: 300 s cap), and supervises `sleep infinity`. |
| `hooks/*.sh` | Comment-only default `post-image-update.sh` and `post-restart.sh` stubs seeded into new instances. |
| `disk-grow.sh` | Polls Agent37 disk metrics for running orbs, falls back to `df -P -k` when samples are missing or stale (>120 s), and polls HTTP 202 resizes until `resources.disk` updates. |
| `snapshot-gc.sh` | Hourly job that locks, rechecks age, and deletes expired `amp-snap-*` templates with description prefix `Amp snapshot `. |
| `config.example.json` / `env.example` | Reference 16-shape config and token env file. |
| `*.service` / `*.timer` | Systemd user units using XDG specifiers. |

### Key Implementation Notes

- **Template builds & `build-state.json`**: Builds pin `FROM <repo>@sha256:<digest>` in `/v1/template-builds` (45-min timeout), enable `allow-symlinked-store` in `/etc/nix/nix.conf`, run `tini` as PID 1, unlock `user` for SSH, and clear legacy `entrypoint` overrides. The installer skips a build only when the base digest, build context hash (including the generated Dockerfile), and published image digest all match `$XDG_DATA_HOME/agent37-orb-provider/build-state.json`.
- **Snapshot naming & revisions**: Private templates use `amp-snap-<sha256(ORB_SNAPSHOT_ID)[:24]>`. On pause, lost snapshot responses skip retry to avoid duplicate billable revisions.
- **Cache migration atomicity**: For caches and `~/.agent37`, `bootstrap-cache.sh` stages a temp directory on the mount, links existing mounted files, copies missing files (mounted copies win), swaps the original with a symlink, and restores the original on failure. Existing symlinks stay untouched. On boot, the script replaces a real `/tmp` with a symlink to a fresh `1777` directory. A lock prevents boot and spawn runs from overlapping.
- **Disk resize polling**: After HTTP 202, `disk-grow.sh` releases the orb lock and polls until `resources.disk` reaches the target size, the instance fails, or the wait times out.

## 3. Static Checks

Run all syntax, lint, format, and unit checks before opening a pull request:

```bash
# 1. Syntax
bash -n common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh hooks/*.sh
sh -n bootstrap-cache.sh orb-entrypoint.sh

# 2. ShellCheck
shellcheck -x common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 3. Formatting
shfmt -d common.sh dispatch.sh disk-grow.sh snapshot-gc.sh install.sh bootstrap-cache.sh orb-entrypoint.sh hooks/*.sh

# 4. Systemd units
systemd-analyze --user verify agent37-orb-provider.service \
  agent37-orb-provider-disk-grow.service agent37-orb-provider-disk-grow.timer \
  agent37-orb-provider-snapshot-gc.service agent37-orb-provider-snapshot-gc.timer
```

## 4. Test Matrix

### Lifecycle & Dispatch (`dispatch.sh`)
- [ ] **Clean spawn**: Absent instance gets created, reaches `running`, starts `amp orb bootstrap`, and passes the PID check within timeout.
- [ ] **Create retries**: `503 no_capacity` or dropped responses retry with the same `Idempotency-Key` (max 3) and reuse any instance left behind.
- [ ] **Missing bootstrap**: Dead or missing bootstrap PID reports the last 20 bootstrap lines from `~/.cache/amp/logs/cli.log`.
- [ ] **Snapshot restore & fallback**: Boots `saving` or `ready` snapshots without overriding `type`, `region`, `disk`, or entrypoint. Falls back to the base template on missing/failed snapshots, lookup failures, or rejected creates.
- [ ] **Snapshot pause**: Saves a filesystem revision. Lost responses skip retry. Failed saves leave the old template intact and let the pause succeed.
- [ ] **Snapshot cleanup**: `snapshot-gc.sh` locks and rechecks each candidate before deleting only expired `amp-snap-*` / `Amp snapshot ` templates.
- [ ] **Stopped, sleeping & cold storage**: `stopped` calls `/start`. `sleeping` and cold storage call `/restart`. `pause` leaves parked instances alone.
- [ ] **Deleting & failed**: Waits for `deleting`/`deleted` instances to disappear before recreating. Deletes `failed` instances and provisions replacements.
- [ ] **Exec 409 race**: Retries `409 try_again` with exponential backoff (1s, 2s, 4s, 8s) up to the dispatch deadline.
- [ ] **Budget override**: Explicit `budget_seconds` overrides both 570 s and 270 s defaults.
- [ ] **Secret scrubbing**: `"debug": true` omits API keys, `ORB_TOKEN`, and Bearer headers from logs.

### Derived Images & Hooks (`orb-entrypoint.sh`)
- [ ] **Build reuse & fallback**: Reuses builds when all hashes in `build-state.json` match. Skips rebuilds when only `cache_dirs` changes. Falls back to an existing valid template after a failed rebuild.
- [ ] **PID 1 & hooks**: Runs `tini` as PID 1, unlocks `user` for SSH, runs `post-image-update.sh` when `AGENT37_RUNTIME_IMAGE_REF` changes, and runs `post-restart.sh` on every boot.
- [ ] **Spawn integration**: Writes `cache_dirs` to the mount before running the script. `[]` clears the saved list and skips migration. Missing script allows bootstrap to continue.

### Cache Relocation (`bootstrap-cache.sh`)
- [ ] **Safe copy & retry**: Copies missing files to `<mount_path>/.orb-cache` before symlinking. Failed copies preserve original files and skip files already on the mount.
- [ ] **Absolute paths & `/tmp`**: Merges `/nix` entries while preserving mounted content. Recreates `/tmp` with mode `1777`.
- [ ] **Privileges & mounts**: Uses passwordless `sudo` when the parent directory is read-only. Skips mount points and failed operations without failing bootstrap.
- [ ] **Idempotence & symlinks**: Repeated spawns leave valid symlinks (including external symlinks) untouched.
- [ ] **Validation & edge cases**: Skips missing mount paths, non-directories, and nested entries safely. Rejects `.`, `..`, and empty segments.

### Disk Autogrow (`disk-grow.sh`)
- [ ] **Filtering**: Ignores instances lacking `metadata.amp_orb_id`. Monitors snapshot-booted orbs.
- [ ] **Steps & caps**: Grows in 5 GB steps (`s`: 5&rarr;10&rarr;12, `m`: 5&rarr;10&rarr;15&rarr;20; 2 vCPU / 4 GB VM/perf: 60 GB cap, larger: 100 GB cap).
- [ ] **Metrics & fallback**: Fresh metrics skip Exec. Stale, missing, or mismatched samples trigger `df -P -k`.
- [ ] **Async polling**: Polls after HTTP 202 until target disk is reached, the instance fails, or the wait times out.
- [ ] **Parsing & dry run**: Handles CRLF and blank lines in `df`. `"dry_run": true` skips calling resize.

### Installer (`install.sh`)
- [ ] **Template validation**: Clears old entrypoint overrides and fails if either template lacks a usable build (even with `--no-update-images`).
- [ ] **Idempotent upgrade**: Interactive runs prompt only for missing values. `--non-interactive` updates only passed flags.
- [ ] **Uninstall & GC timer**: `-y` removes services, units, and config while reverting linger if the installer enabled it. Enables `snapshot-gc.timer` unless `snapshots.gc.enabled` is `false`.

## 5. Live Smoke Test

```bash
api_key="sk_live_YOUR_KEY"

# 1. Create
instance_id=$(curl -fsSL -X POST https://api.agent37.com/v1/instances \
  -H "Authorization: Bearer $api_key" \
  -H "Content-Type: application/json" \
  -d '{"template":"amp-orb","name":"test-smoke-instance","metadata":{"test":"true"}}' | jq -r .id)
echo "Created instance: $instance_id"

# 2. Wait for running
while :; do
  status=$(curl -fsSL "https://api.agent37.com/v1/instances/$instance_id" \
    -H "Authorization: Bearer $api_key" | jq -r .status)
  echo "Current status: $status"
  [ "$status" = "running" ] && break
  sleep 2
done

# 3. Verify exec
curl -fsSL -X POST "https://sandbox.agent37.app/v1/instances/$instance_id/exec" \
  -H "X-Agent37-Key: $api_key" \
  -H "Content-Type: application/json" \
  -d '{"command":["bash","-c","id && sudo -n true && amp --version"]}' | jq .

# 4. Clean up
curl -fsSL -X DELETE "https://api.agent37.com/v1/instances/$instance_id" \
  -H "Authorization: Bearer $api_key"
echo "Instance deleted."
```
