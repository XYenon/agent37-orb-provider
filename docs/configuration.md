# Configuration

Settings live in `$XDG_CONFIG_HOME/agent37-orb-provider/config.json`, usually
`~/.config/agent37-orb-provider/config.json`. `dispatch.sh` and `disk-grow.sh` read it directly; the
systemd units do not load other environment configuration. The adjacent `env` file holds only
`AMP_ORB_PROVIDER_TOKEN`, because `amp orb provider` reads that token from the environment.

The installer writes `config.json` and `env` with mode `0600`. `config.json` holds only the
values supplied during installation: `agent37_api_key`, plus `template`, `region`, `type`,
`resources`, or `disk_grow.enabled` when they were given. `dispatch.sh` and `disk-grow.sh` fill
every omitted field from the defaults below. `config.example.json` lists every field with its
default for reference, and `env.example` holds only the provider token.

## Fields

Required:

| JSON key | Meaning |
| --- | --- |
| `agent37_api_key` | Agent37 workspace API key (`sk_live_...`) |

Optional:

| JSON key | Default | Meaning |
| --- | --- | --- |
| `api_base` | `https://api.agent37.com` | Control-plane API base |
| `exec_base` | `https://sandbox.agent37.app` | Exec API base |
| `template` | `amp-orb` | Default workspace template; orb types can override it |
| `region` | `us` | Default region for new instances; an `orb_type_map` entry can override it |
| `type` | `default` | `default`, `performance`, or `vm` |
| `resources` | `{"cpu":2,"memory":4,"disk":2}` | Object, e.g. `{"cpu":2,"memory":4,"disk":5}` |
| `orb_type_map` | `null` | Map from Amp `ORB_TYPE` to `{template, type, cpu, memory, disk}` |
| `mount_path` | `/home/user/workspace` | Persistent disk path; fixed for an instance's life |
| `bootstrap_log` | `/home/user/.amp-bootstrap.log` | Where bootstrap output goes inside the orb |
| `state_dir` | `RUNTIME_DIRECTORY`, `STATE_DIRECTORY`, `$XDG_RUNTIME_DIR/agent37-orb-provider`, or `$TMPDIR/agent37-amp-orbs` | Per-orb lock files |
| `start_timeout_seconds` | `180` | How long to wait for `running` |
| `api_timeout_seconds` | `120` | HTTP request timeout |
| `exec_retry_attempts` | `10` | Exec attempts for transient `409`/`5xx` errors |
| `exec_retry_max_delay` | `8` | Maximum seconds between exec retries |
| `bootstrap_check_timeout_seconds` | `120` | How long to wait for the bootstrap process to appear |
| `lock_wait_seconds` | `60` | How long to wait for a concurrent job on the same orb |
| `budget_seconds` | `270` | Wall-clock budget for one dispatch job. Amp requires a job to finish within 5 minutes, so every wait and retry stops when the budget runs out, each HTTP request caps its timeout at what is left, and the job fails instead of overrunning; Amp re-dispatches it |
| `debug` | `false` | Log every API call (method, path, HTTP status). Debug lines never include the API key, `ORB_TOKEN`, or request and response bodies, so it is safe to leave on in the provider log; a request that ultimately fails still prints the response body in its error line |
| `disk_grow.enabled` | `true` | Check disk usage and grow disks on each timer run; `false` makes every run exit immediately |
| `disk_grow.step_gb` | `5` | Grow by this many GB when the threshold is reached |
| `disk_grow.threshold_percent` | `90` | Grow when `df` reports at least this percentage used |
| `disk_grow.min_free_gb` | `1` | Also grow when free space is below this many GB |
| `disk_grow.dry_run` | `false` | Log decisions without resizing |

The `ORB_*` variables and `AMP_URL` are supplied by `amp orb provider` per job; they are not
configuration. See [Self-hosted orbs](https://ampcode.com/docs/orbs/self-hosted).

## Orb types

Define orb types in the provider's Edit dialog in Amp, then map them in `config.json`. Each type can
choose its Agent37 template, its shape, and its region:

```json
{
  "orb_type_map": {
    "m":         {"template": "amp-orb", "type": "default", "cpu": 4, "memory": 8, "disk": 5},
    "vm-m":      {"template": "amp-orb", "type": "vm", "cpu": 4, "memory": 8, "disk": 5},
    "vm-eu-m":   {"template": "amp-orb", "type": "vm", "region": "eu", "cpu": 4, "memory": 8, "disk": 5},
    "arch-m":    {"template": "amp-orb-arch", "type": "default", "cpu": 4, "memory": 8, "disk": 5},
    "vm-arch-m": {"template": "amp-orb-arch", "type": "vm", "cpu": 4, "memory": 8, "disk": 5}
  }
}
```

`region` falls back to the top-level setting. Only `us` runs `default` instances, so a type in `eu`
or `ap-south` must also set `"type": "vm"` or `"performance"`. An instance keeps the region it was
created in, so changing a type's region affects new instances only; the dispatch logs a warning
when an existing instance sits in another region.

`config.example.json` contains the full 16-type matrix (official/arch × default/vm × s/m/l/xl);
the snippet above is a 4-type subset.

Both images keep the Amp CLI at `/home/user/.amp/bin/amp`, with `/usr/local/bin/amp` symlinked to
it. Agent37's persistent disk hides whatever it mounts on, so the dispatch uses `mount_path`
(default `/home/user/workspace`): that keeps `/home/user` visible and puts the repository at
`/home/user/workspace/repo` on the persistent disk. The path is global, not per orb type; set
`mount_path` only if your image keeps its data elsewhere.

A thread that picks no type uses `template` (default `amp-orb`) and the default resources
(2 CPU, 4 GB memory, 2 GB disk). A type without `template` also falls back to `template`. A
thread keeps its orb type for life, so changing the map affects new instances only; an existing
instance keeps the template it was created from.

The shapes cap disk at 12, 20, 40, and 80 GB for `default` s/m/l/xl and at 100 GB for `vm` and
`performance`; see [Instance sizing](https://www.agent37.com/docs/agents-api/instance-sizing). The
16-type matrix starts every type at 5 GB, and `agent37-orb-provider-disk-grow.timer` grows it to
that cap.

## Disk autogrow

An orb starts at its configured `resources.disk` (5 GB for every type in the example matrix).
`agent37-orb-provider-disk-grow.timer` runs `disk-grow.sh` every minute. It lists the provider's
Agent37 instances and keeps only the ones this
provider created: those carrying the `metadata.amp_orb_id` that `dispatch.sh` sets on create. An
instance made any other way, in the dashboard or by another tool, is never exec'd or resized, even
when it uses a monitored template. Of those it filters to the templates named by `template` plus
every `template` in `orb_type_map`, and skips anything that is not `running`. For each running
instance it execs `df -P -k` on `mount_path` and, when usage is at least
`disk_grow.threshold_percent` (default 90) or free space is below `disk_grow.min_free_gb`
(default 1), calls `POST /v1/instances/{id}/resize` with
`{"disk": min(current + 5, shape max)}`. Output it cannot parse is logged and skipped, so a failed
`df` never triggers a resize.

The last step is capped at the max, so `s` goes 5 -> 10 -> 12, `m` goes 5 -> 10 -> 15 -> 20, and
so on. Disk only grows; it cannot shrink. The disk grows in place and the data is kept, but the
container is recreated, so in-memory state is lost. When the host cannot fit the increase,
Agent37 moves the instance:

> A move that runs longer than the request returns `202` with the instance still `updating`, and
> the platform finishes it on its own
>
> — [Resize an instance](https://www.agent37.com/docs/agents-api/instances/resize)

`disk-grow.sh` polls until `running`. A `409 capacity_unavailable` is logged and retried on the
next timer run. Sleeping and stopped instances are not woken by the timer; they are checked after
they wake.

Run it once by hand:

```bash
systemctl --user start agent37-orb-provider-disk-grow.service
journalctl --user -u agent37-orb-provider-disk-grow.service -n 30 --no-pager
```

Set `"disk_grow": {"enabled": false}` in `config.json` to turn automatic growth off; each run
then exits without listing instances or calling the API. The installer's `--no-disk-grow` flag
writes this setting and leaves the timer disabled, and `./install.sh upgrade` enables or disables
the timer to match `config.json`. Set `"disk_grow": {"dry_run": true}` to log what would grow
without calling resize. To change the interval, edit `OnBootSec` and `OnUnitActiveSec` in
`agent37-orb-provider-disk-grow.timer` and run `systemctl --user daemon-reload`.

## Regions and cost

> `us` is the only region that runs every instance type.
>
> — [Create an instance](https://www.agent37.com/docs/agents-api/instances/create)

`eu` and `ap-south` run only `vm` and `performance` instances, so set `"type"` accordingly when
using them. Cost depends on the shape and on whether the instance is awake; see
[Billing](https://www.agent37.com/docs/agents-api/billing).

## Runtime assumptions

The script assumes an Amp orb image, official or arch-orb: the default user is `user` and the home
is `/home/user`. Keep the Agent37 instance network at the default `allow-all`; the orb must reach
`ampcode.com`, `tunnel.ampcode.com`, your Git host, and `storage.googleapis.com`. If you restrict
it, include those destinations.
