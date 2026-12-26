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

# Inside the instance: inspect image user, sudoers, and bootstrap progress
sudo -u user -i bash -lc 'id; sudo -n true && echo "sudo OK"; amp --version'
tail -n 50 /home/user/.amp-bootstrap.log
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
        Sleeping --> Stopped: spawn (stop before start)
        Stopped --> Running: start fresh (discard checkpoint)
        ColdStorage --> Running: spawn (start directly)
        DeletingCorpse --> Creating: spawn (wait for deletion & recreate)
    }
```

### Operation Behaviors

#### `spawn` (Start / Resume Session)
1. **Orb ID Tracking**: Searches Agent37 instances by `metadata.amp_orb_id == ORB_ID`.
2. **Local Concurrency Protection**: Acquires a per-orb `flock` in the configured `state_dir`. Dispatch, archive cleanup, and resize use the same lock on the provider host.
3. **State Recovery**:
   - If the instance is missing, the provider creates it with `ORB_ID` as the `Idempotency-Key`. It reuses the same request body and key if the response is lost.
   - **`running`**: Skips start; immediately ensures `amp orb bootstrap` is running.
   - **`stopped`**: Issues `POST /v1/instances/{id}/start` and waits for `running`.
   - **`sleeping`**: **Stops the instance first before starting**. Waking an instance from sleep restores in-memory state containing stale `amp orb bootstrap` processes that conflict with the incoming session. Stopping discards the sleep checkpoint while preserving persistent disk data.
   - **Cold Storage Sleeping**: If parked in cold storage, Agent37 returns `400` on stop. The dispatch safely falls back to calling `/start` directly, booting fresh.
   - **`deleting` or `deleted`**: Waits for the defunct instance to fully disappear from the API, then creates a clean instance.
   - **`failed`**: Deletes the broken instance and creates a fresh replacement.
4. The provider starts a background Exec that refreshes `<mount_path>/.orb-cache/cache_dirs`, runs the image's cache script and replaces the shell with `amp orb bootstrap`. If the image lacks the script, the shell logs the error to `/home/user/.amp-bootstrap.log` and continues.
5. The provider checks the PID returned by Exec. It waits up to `bootstrap_check_timeout_seconds` (120 seconds by default) for the shell to start Amp. A missing or zombie process fails the check immediately. A running process alone does not confirm a connection to Amp.

#### `pause` (Hibernate Session)
1. Issues `POST /v1/instances/{id}/stop`.
2. Waits out any active transitions (`starting`, `waking`, `stopping`) before stopping (since Agent37 returns `400` if stopped during a transition).
3. **Billing impact**: Ceases compute/memory billing immediately; storage volume remains intact.

#### `delete` (Destroy Session)
1. Issues `DELETE /v1/instances/{id}`.
2. If Agent37 returns HTTP 404, it is treated as an idempotent success.

---

## 3. The 270-Second Wall-Clock Budget Model

Amp enforces a strict 5-minute (300-second) timeout on all dispatch jobs. If a provider fails to respond in 300 seconds, Amp considers the job failed.

To guarantee orderly failure and prevent runaway processes:
- `dispatch.sh` enforces a global `budget_seconds` (default: **270s**).
- Every polling loop clamps its remaining wait interval to `budget_remaining`.
- Every HTTP request dynamically sets `curl --max-time min(api_timeout, budget_remaining)`.
- If the budget expires, the dispatch exits cleanly with `error: time budget (270s) ran out`. Amp safely re-dispatches the job, which resumes idempotently.

---

## 4. Troubleshooting Diagnostic Matrix

| Symptom / Error | Root Cause | Resolution |
| :--- | :--- | :--- |
| **`409 try_again` during Exec** | Race condition: Agent37 reports status `running` slightly before the internal container exec daemon is accepting commands. | **Normal behavior**. The provider automatically retries with exponential backoff (1s, 2s, 4s, 8s). If persistent, raise `exec_retry_attempts` in `config.json`. |
| **`402 past_due` or `insufficient_balance`** | The Agent37 workspace balance has run out. | Top up credits in the [Agent37 Billing Dashboard](https://www.agent37.com/dashboard/cloud/billing). |
| **`409 instance_limit_reached`** | Concurrently awake instances have hit your workspace quota. | Terminal error. Shut down unused instances or contact Agent37 support to increase concurrent instance limits. |
| **`409 capacity_unavailable`** | The target cloud region temporarily lacks compute capacity for the requested shape. | The provider retries transiently. For disk autogrow, it skips and retries on the next timer run. Consider using another region (`us`) or shape. |
| **Bootstrap timeout (120s)** | The background command did not reach `amp orb bootstrap` in time. | Check `/home/user/.amp-bootstrap.log` for slow cache migration or startup errors. |
| **`amp: command not found` inside container** | `mount_path` was accidentally set to `/home/user`. | Mounting persistent storage onto `/home/user` masks the container image's default files, including `/home/user/.amp/bin/amp`. Always keep `mount_path` set to `/home/user/workspace`. |
| **`no space left on device` on the root filesystem** | Build/package caches or other writable paths filled the 10 GB Agent37 operating-system layer outside `mount_path`. Disk autogrow only grows `mount_path`. | Check `df -h /` and `du -sh ~/.cache/* /tmp/* /nix/*`. Paths listed in `cache_dirs`, including `/tmp` and `/nix` by default, are relocated to `<mount_path>/.orb-cache` on spawn; add missing paths to `cache_dirs`, and clear toolchains or other large data that live on `/`. Inspect `/home/user/.amp-bootstrap.log` for `cache relocated` or `cache relocation skipped` lines; absolute paths can be skipped when they are mount points or when the copy or `sudo` fails. An instance `update` resets the OS layer outside `mount_path`; the next spawn restores the symlinks. |
| **Disk Autogrow fails to trigger** | Instance is not tagged with `metadata.amp_orb_id`, or is currently `stopped`. | Disk autogrow intentionally ignores manual instances created outside this provider and only inspects `running` orbs. |
| **Image build warning during install/upgrade** | Agent37 cloud build failed (for example `402 insufficient_balance`, `build_failed`, or build timeout). | The installer reports the build error and log tail; an existing provider-built template is kept, otherwise installation fails because there is no direct-image fallback. Fund the workspace wallet, fix the reported build failure, and rerun `install.sh install` to build the derived image with baked hooks. |

---

## 5. Security, Networking & Platform Constraints

### Network Egress Requirements
Each running Agent37 orb container requires unrestricted outbound HTTPS access to:
- `ampcode.com`, `static.ampcode.com`, & `tunnel.ampcode.com` (Amp communication, updates, and telemetry)
- Your Git repository host (GitHub, GitLab, etc.)
- `storage.googleapis.com` (Package downloads, ripgrep)

### Cloud Sandboxing Boundaries
- **Container vs VM**: Lightweight containers share the host kernel. If your Amp workloads require Docker-in-Docker, custom loop mounts, or deep browser automation requiring large `/dev/shm`, configure `"type": "vm"` in `config.json` or `orb_type_map`.
- **Data Residency**: Code repositories and persistent disks reside in Agent37's cloud infrastructure (US/EU/AP regions). This setup does not satisfy strict internal-only VPC data-residency mandates.
