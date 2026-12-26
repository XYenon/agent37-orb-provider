# Operations & Troubleshooting Guide

Use this reference for day-to-day commands, lifecycle behavior, diagnostics, and network constraints.

## 1. Operational Commands

### Services & Timers

```bash
# Provider service
systemctl --user status agent37-orb-provider.service
journalctl --user -u agent37-orb-provider.service -f
systemctl --user restart agent37-orb-provider.service

# Disk autogrow timer
systemctl --user list-timers agent37-orb-provider-disk-grow.timer
systemctl --user start agent37-orb-provider-disk-grow.service
journalctl --user -u agent37-orb-provider-disk-grow.service -n 50 --no-pager

# Snapshot cleanup timer
systemctl --user list-timers agent37-orb-provider-snapshot-gc.timer
systemctl --user start agent37-orb-provider-snapshot-gc.service
journalctl --user -u agent37-orb-provider-snapshot-gc.service -n 50 --no-pager
```

### Inspecting an Instance

```bash
instance_id="<AGENT37_INSTANCE_ID>"
api_key=$(jq -r .agent37_api_key ~/.config/agent37-orb-provider/config.json)

# Instance state and metadata
curl -sS "https://api.agent37.com/v1/instances/$instance_id" \
  -H "Authorization: Bearer $api_key" | \
  jq '{id, status, status_reason, template, image_ref, type, region, resources, auto_sleep, past_due}'

# Container health and recent logs
curl -sS "https://sandbox.agent37.app/v1/instances/$instance_id/logs?tail=200" \
  -H "X-Agent37-Key: $api_key" | \
  jq '{health, logs}'
```

### SSH Access

```bash
npx agent37 ssh setup          # one-time setup
ssh <instance_id>.agent37.app

# Inside the orb
sudo -u user -i bash -lc 'id; sudo -n true && echo "sudo OK"; amp --version'
tail -n 50 /home/user/.cache/amp/logs/bootstrap.log
grep -F 'headless-bootstrap' /home/user/.cache/amp/logs/cli.log | tail -n 20
```

## 2. Lifecycle Behavior

```mermaid
stateDiagram-v2
    [*] --> NonExistent
    NonExistent --> Running: spawn (create)
    Running --> Paused: pause (stop)
    Paused --> Running: spawn (start)
    Running --> Terminated: delete
    Terminated --> [*]

    state "Recovery Paths" as Recovery {
        Sleeping --> Running: spawn (restart)
        ColdStorage --> Running: spawn (restart)
        DeletingOrFailed --> Running: spawn (wait/delete & recreate)
    }
```

- **`spawn`**: The provider looks up existing instances by `metadata.amp_orb_id`. Running instances skip start, stopped instances start, and sleeping or cold-storage instances restart to clear stale processes. Deleting instances wait to vanish before recreation, and failed instances get deleted and replaced. New instances try a matching snapshot template first and fall back to the base template when unavailable. The provider then launches `amp orb bootstrap` in the background and waits up to `bootstrap_check_timeout_seconds` (120 s) to confirm the process started.
- **`pause`**: The provider stops the instance while leaving cold-storage instances parked. If snapshots are enabled and `ORB_SNAPSHOT_ID` is set, the provider requests a filesystem snapshot once stopped. A failed snapshot leaves the pause successful.
- **`delete`**: The provider deletes the instance and treats HTTP 404 as success. `snapshot-gc.timer` deletes snapshot templates separately.

## 3. Dispatch Timeouts

[Amp](https://ampcode.com/docs/orbs/self-hosted) allows 600 s for snapshot pauses and 300 s for other jobs. The provider reserves 30 s by default (570 s and 270 s). If an older `config.json` sets `budget_seconds: 270`, remove the key or set the value to `null` so snapshot pauses receive the full window.

## 4. Troubleshooting Matrix

| Symptom / Error | Likely Cause | Action |
| :--- | :--- | :--- |
| **`409 try_again` during Exec** | The instance reported `running` before the exec daemon accepted commands. | Normal behavior. The provider retries with backoff. Raise `exec_retry_attempts` only if persistent. |
| **`402 past_due` / `insufficient_balance`** | The Agent37 workspace balance is empty. | Add funds in the [Agent37 Billing Dashboard](https://www.agent37.com/dashboard/cloud/billing). |
| **`409 instance_limit_reached`** | The workspace hit its concurrent instance quota. | Stop unused instances or request a higher quota from Agent37. |
| **`409 capacity_unavailable`** | The region temporarily lacks capacity for the requested shape. | The provider retries automatically. Switch region (for example `us`) or shape if persistent. |
| **Bootstrap timeout (120s)** | Cache migration or bootstrap startup exceeded the timeout. | Check `/home/user/.cache/amp/logs/bootstrap.log` inside the orb. |
| **`amp: command not found`** | `mount_path` was set to `/home/user`, masking `/home/user/.amp/bin/amp`. | Set `mount_path` to `/home/user/workspace` for new orbs. |
| **`no space left on device` on `/`** | Files outside `mount_path` filled the 10 GB OS layer. | Check `df -h /` and `du -sh ~/.cache/* /tmp/* /nix/*`. Add missing paths to `cache_dirs` and check `bootstrap.log` for skipped paths. |
| **Image build failure on install/upgrade** | The Agent37 cloud build failed (for example low balance or timeout). | Fund the wallet, review the printed log tail, and rerun `install.sh install`. |
| **`System has not been booted with systemd`** | Orbs use `tini` as PID 1. | Start background processes via Amp services (`.amp/services.yaml` or `amp orb service start`). |
| **Disk autogrow skips an instance** | The instance is `stopped` or lacks `metadata.amp_orb_id`. | Autogrow monitors only running provider-managed orbs. |
| **New threads rerun `.agents/setup`** | The snapshot was stale, per-member, or unavailable. | Search provider logs for `booting from snapshot template`, `is not available`, `could not look up`, or `failed`. |
| **Snapshot storage keeps growing** | Revisions stay billed until the template expires and gets deleted. | Check `snapshot-gc.timer`, the service journal, and `snapshots.gc.max_age_hours`. |
| **Pause logs `could not save snapshot`** | Agent37 rejected the snapshot (for example low balance, cold storage, or transient error). | The pause succeeded. Fix the logged cause so the next snapshot pause succeeds. |

## 5. Networking & Platform Constraints

Running orbs need outbound HTTPS access to `ampcode.com` (and subdomains `static` and `tunnel`), the Git host, and `storage.googleapis.com`. Agents connecting to macOS satellites also need WSS port 443 access to `*.nscluster.cloud`.

Default containers share the host kernel. Configure `"type": "vm"` for Docker-in-Docker, loop mounts, or headless browsers requiring larger `/dev/shm`. Agent37 stores code and disks in US, EU, or AP data centers, so the setup falls outside strict internal-only VPC rules.
