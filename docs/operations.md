# Operations & Troubleshooting Guide

This guide details the operational mechanics, failure recovery procedures, lifecycle state machine, and troubleshooting diagnostics for the Agent37 Orb Provider.

---

## 1. Quick Reference: Operational Commands

### Service Management
```bash
# Check provider status and recent logs
systemctl --user status agent37-orb-provider.service

# Stream provider logs in real-time
journalctl --user -u agent37-orb-provider.service -f

# Restart provider service (e.g., after editing config.json or env)
systemctl --user restart agent37-orb-provider.service
```

### Disk Autogrow Timer
```bash
# Check timer schedule and next trigger
systemctl --user list-timers agent37-orb-provider-disk-grow.timer

# Trigger an immediate manual run of disk autogrow
systemctl --user start agent37-orb-provider-disk-grow.service

# View output from recent disk checks
journalctl --user -u agent37-orb-provider-disk-grow.service -n 50 --no-pager
```

### Snapshot Cleanup Timer
```bash
# Check timer schedule and next trigger
systemctl --user list-timers agent37-orb-provider-snapshot-gc.timer

# Trigger an immediate cleanup of expired snapshot templates
systemctl --user start agent37-orb-provider-snapshot-gc.service

# View output from recent cleanup runs
journalctl --user -u agent37-orb-provider-snapshot-gc.service -n 50 --no-pager
```

### Direct Instance Inspection via CLI
```bash
instance_id="<AGENT37_INSTANCE_ID>"
api_key=$(jq -r .agent37_api_key ~/.config/agent37-orb-provider/config.json)

# Query full instance state and metadata
curl -sS "https://api.agent37.com/v1/instances/$instance_id" \
  -H "Authorization: Bearer $api_key" | \
  jq '{id, status, status_reason, template, image_ref, type, region, resources, auto_sleep, past_due}'

# Query internal container execution health & logs
curl -sS "https://sandbox.agent37.app/v1/instances/$instance_id/logs?tail=200" \
  -H "X-Agent37-Key: $api_key" | \
  jq '{health, logs}'
```

### Direct SSH Access into an Orb
Agent37 provides direct out-of-band SSH access independent of container execution:
```bash
# Configure SSH credentials once
npx agent37 ssh setup

# Connect directly to the sandbox
ssh <instance_id>.agent37.app

# Inside the instance: inspect image user, sudoers, and the bootstrap
sudo -u user -i bash -lc 'id; sudo -n true && echo "sudo OK"; amp --version'
# Startup errors, such as a missing amp binary; empty when the bootstrap starts
tail -n 50 /home/user/.cache/amp/logs/bootstrap.log
# The bootstrap's own progress log
grep -F 'headless-bootstrap' /home/user/.cache/amp/logs/cli.log | tail -n 20
```

---

## 2. Lifecycle State Machine & Resilience

```mermaid
stateDiagram-v2
    [*] --> NonExistent: Orb Request
    NonExistent --> Creating: spawn (not found)
    Creating --> Running: POST /instances
    Running --> Paused: pause (POST /stop)
    Paused --> Starting: spawn (stopped)
    Starting --> Running: POST /start
    Running --> Terminated: delete (DELETE /instances/{id})
    Terminated --> [*]

    state "Special Transitions" as Special {
        Sleeping --> Running: spawn (POST /restart)
        ColdStorage --> Running: spawn (POST /restart)
        DeletingCorpse --> Creating: spawn (wait for deletion & recreate)
    }
```

### Operation Behaviors

#### `spawn` (Start / Resume Session)
1. **Orb ID Tracking**: Searches Agent37 instances by `metadata.amp_orb_id == ORB_ID`.
2. Dispatch and disk growth share a per-orb lock in `state_dir` on the provider host.
3. **State Recovery**:
   - **New instance**: With snapshots enabled and `ORB_SNAPSHOT_ID` set, the provider locks and looks up `amp-snap-<sha256(ORB_SNAPSHOT_ID)[:24]>`. Agent37 can boot a `saving` revision and supplies its type, region and disk size. The provider falls back to the base template if the lookup fails, the revision has failed or Agent37 rejects creation. Existing instances keep their own disk.
   - **Create retries**: The provider uses `ORB_ID` as the `Idempotency-Key` when valid. Before retrying, it looks for any instance the previous request created. New instances have `auto_sleep` and `auto_wake` disabled.
   - **`running`**: Skips start; immediately ensures `amp orb bootstrap` is running.
   - **`stopped`**: Issues `POST /v1/instances/{id}/start` and waits for `running`.
   - **`sleeping`**: The provider calls `POST /restart`, including for cold storage. A fresh boot keeps the disk and discards stale bootstrap processes. For `waking`, the provider waits for the transition to finish and uses `/start` if the instance ends up stopped.
   - **`deleting` or `deleted`**: Waits for the defunct instance to fully disappear from the API, then creates a clean instance.
   - **`failed`**: Deletes the broken instance and creates a fresh replacement.
4. The provider starts a background Exec that refreshes `<mount_path>/.orb-cache/cache_dirs`, runs the image's cache script and replaces the shell with `amp orb bootstrap`. If the image lacks the script, the shell logs the error to `/home/user/.cache/amp/logs/bootstrap.log` and continues.
5. The provider checks the PID returned by Exec. It waits up to `bootstrap_check_timeout_seconds` (120 seconds by default) for the shell to start Amp. A missing or zombie process fails the check immediately. A running process alone does not confirm a connection to Amp. If the process exits, the check prints the bootstrap log and the last 20 bootstrap entries from the adjacent `cli.log`.

#### `pause` (Stop Session)
1. The provider waits for active transitions to finish and calls `POST /v1/instances/{id}/stop`. It leaves instances in cold storage parked and skips their snapshots.
2. With snapshots enabled and `ORB_SNAPSHOT_ID` set, the provider waits for `stopped` and locks the template name. It calls `POST /v1/instances/{id}/snapshot` with `mode: "filesystem"` and returns once Agent37 accepts the request.
3. A failed save leaves the pause successful. The provider retries transient API errors. If it loses the response, it skips the retry because Agent37 may have created a billable revision.
4. Storage charges continue for the stopped disk and for each snapshot revision until you delete the corresponding instance or template.

#### `delete` (Destroy Session)
1. Issues `DELETE /v1/instances/{id}`.
2. If Agent37 returns HTTP 404, it is treated as an idempotent success.
3. Snapshot templates are not tied to the instance and are removed by `agent37-orb-provider-snapshot-gc.timer` once they expire.

---

## 3. Dispatch timeouts

[Amp](https://ampcode.com/docs/orbs/self-hosted) allows 600 seconds for a snapshot pause and 300 seconds for other jobs. By default the provider reserves 30 seconds, leaving 570 seconds for a pause that saves a snapshot and 270 seconds otherwise.

An explicit `budget_seconds` applies to every job. If an older config sets it to `270`, remove it or set it to `null` to use the longer snapshot timeout. The provider limits HTTP requests to the remaining budget and warns if the configured value exceeds Amp's limit.

---

## 4. Troubleshooting Diagnostic Matrix

| Symptom / Error | Root Cause | Resolution |
| :--- | :--- | :--- |
| **`409 try_again` during Exec** | Race condition: Agent37 reports status `running` slightly before the internal container exec daemon is accepting commands. | **Normal behavior**. The provider automatically retries with exponential backoff (1s, 2s, 4s, 8s). If persistent, raise `exec_retry_attempts` in `config.json`. |
| **`402 past_due` or `insufficient_balance`** | The Agent37 workspace balance has run out. | Top up credits in the [Agent37 Billing Dashboard](https://www.agent37.com/dashboard/cloud/billing). |
| **`409 instance_limit_reached`** | Concurrently awake instances have hit your workspace quota. | Terminal error. Shut down unused instances or contact Agent37 support to increase concurrent instance limits. |
| **`409 capacity_unavailable`** | The target cloud region temporarily lacks compute capacity for the requested shape. | The provider retries transiently. For disk autogrow, it skips and retries on the next timer run. Consider using another region (`us`) or shape. |
| **Bootstrap timeout (120s)** | The background command did not reach `amp orb bootstrap` in time. | Check `/home/user/.cache/amp/logs/bootstrap.log` for slow cache migration or startup errors. |
| **`amp: command not found` inside container** | `mount_path` was accidentally set to `/home/user`. | Mounting persistent storage onto `/home/user` masks the container image's default files, including `/home/user/.amp/bin/amp`. Always keep `mount_path` set to `/home/user/workspace`. |
| **`no space left on device` on the root filesystem** | Build/package caches or other writable paths filled the 10 GB Agent37 operating-system layer outside `mount_path`. Disk autogrow only grows `mount_path`. | Check `df -h /` and `du -sh ~/.cache/* /tmp/* /nix/*`. Paths listed in `cache_dirs`, including `/tmp` and `/nix` by default, are relocated to `<mount_path>/.orb-cache` on spawn; add missing paths to `cache_dirs`, and clear toolchains or other large data that live on `/`. Inspect `/home/user/.cache/amp/logs/bootstrap.log` for `cache relocated` or `cache relocation skipped` lines; absolute paths can be skipped when they are mount points or when the copy or `sudo` fails. An instance `update` resets the OS layer outside `mount_path`; the next spawn restores the symlinks. |
| **Image build warning during install/upgrade** | Agent37 cloud build failed (for example `402 insufficient_balance`, `build_failed`, or build timeout). | The installer reports the build error and log tail; an existing provider-built template is kept, otherwise installation fails because there is no direct-image fallback. Fund the workspace wallet, fix the reported build failure, and rerun `install.sh install` to build the derived image with baked hooks. |
| **`System has not been booted with systemd as init system (PID 1)` inside the orb** | The image runs `tini` as PID 1 and no systemd unit runs in the orb. | `systemctl` cannot start anything here, so a `.agents/setup` written for Amp-hosted orbs that runs `sudo systemctl enable --now <unit>` fails. Start the program as an Amp service instead (`.amp/services.yaml` or `amp orb service start`). |
| **Disk Autogrow fails to trigger** | Instance is not tagged with `metadata.amp_orb_id`, or is currently `stopped`. | Disk autogrow intentionally ignores manual instances created outside this provider and only inspects `running` orbs. Instances created from `amp-snap-*` templates carry the metadata and are included. |
| **New threads rerun `.agents/setup`** | Amp can rerun setup for stale or per-member snapshots. The provider may also have fallen back to the base template. | Check the log for `booting from snapshot template`, `is not available`, `could not look up`, or `failed`. |
| **Snapshot storage keeps growing** | Each save adds a billed revision and resets the template's cleanup age. | Check `systemctl --user list-timers agent37-orb-provider-snapshot-gc.timer`, the service journal and `snapshot_gc.max_age_hours`. |
| **Pause logs `could not save snapshot`** | Agent37 rejected the snapshot, for example `402 insufficient_balance`, `409 invalid_request` for cold storage, or a transient error after three attempts. | The pause still succeeds. Fix the cause shown in the log (top up the Agent37 wallet, or start a parked instance) and the next snapshot pause tries again. |

---

## 5. Security, Networking & Platform Constraints

### Network Egress Requirements
Each running Agent37 orb container requires unrestricted outbound HTTPS access to:
- `ampcode.com`, `static.ampcode.com`, & `tunnel.ampcode.com` (Amp communication, updates, and telemetry)
- Your Git repository host (GitHub, GitLab, etc.)
- `storage.googleapis.com` (Package downloads, ripgrep)
- `*.nscluster.cloud` over WSS 443 (SSH to a macOS satellite that an agent starts)

### Cloud Sandboxing Boundaries
- **Container vs VM**: Lightweight containers share the host kernel. If your Amp workloads require Docker-in-Docker, custom loop mounts, or deep browser automation requiring large `/dev/shm`, configure `"type": "vm"` in `config.json` or `orb_type_map`.
- **Data Residency**: Code repositories and persistent disks reside in Agent37's cloud infrastructure (US/EU/AP regions). This setup does not satisfy strict internal-only VPC data-residency mandates.
