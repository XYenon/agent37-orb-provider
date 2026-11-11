# Operations

## Behaviour and limits

- `spawn` finds the instance by `metadata.amp_orb_id = ORB_ID`, so repeated and concurrent jobs
  reuse the same instance. A local lock per `ORB_ID` prevents two jobs on the same provider
  machine from creating duplicates. The selected template comes from `ORB_TYPE`; an existing
  instance keeps the template it was created from, and the dispatch logs a warning if the current
  map names a different one. The same goes for its region, which Agent37 cannot change in place.
- If the instance is `failed`, the dispatch deletes it and creates a new one. If it is `past_due`,
  start fails with `402`; fund the Agent37 workspace and retry.
- Every job runs inside one wall-clock budget (`budget_seconds`, default 270s, under the
  five minutes Amp allows a dispatch job). Wait loops clamp their deadlines to what is left, retry
  loops stop when it is gone, and every HTTP request caps its curl timeout at the remainder. When
  the budget runs out the job fails with `time budget ... ran out` and Amp re-dispatches it, which
  is safe because every operation is idempotent.
- Agent37 can report the instance as `running` before its exec endpoint accepts commands; the first
  exec then returns `409 try_again`. The dispatch retries exec 10 times with 1/2/4/8s backoff
  (about 55s). Raise `exec_retry_attempts` if a slow start still reaches the limit.
- Retries follow `error.code`, not HTTP status: the transient codes (`try_again`, `no_capacity`,
  `provisioning_failed`, `rate_limited`, `capacity_unavailable`, `internal_error`, and the
  transport/wake codes) are retried; `invalid_request`, `not_found`, `insufficient_balance`,
  `instance_limit_reached`, and other terminal codes are not. See
  [Errors](https://www.agent37.com/docs/agents-api/errors).
- Start, stop, and delete retry 10 times with 1/2/4/8s backoff. Stop also retries
  `409 try_again` while a legacy sleep checkpoint is being written, which takes tens of seconds
  on a large instance.
- The bootstrap process check retries until `bootstrap_check_timeout_seconds` (120s). A
  200 exec with exit_code 1 means the process is not visible yet, not that bootstrap failed.
- The dispatch waits out transitions: `starting`, `restarting`, `updating`, and `provisioning`
  wait for `running`; `stopping` waits for `stopped` and then starts; `running` skips start.
  `waking` is waited out and then stopped, because a restored sleep checkpoint carries stale
  `amp orb bootstrap` and `amp --headless` processes. This avoids calling `/start` while another
  lifecycle operation owns the instance. `pause` does the same before it stops, because stop
  answers `400` while a transition owns the instance.
- An instance stuck in `deleting` (or reported `deleted` by the list) is gone for this orb; the
  spawn waits for it to disappear and then creates a fresh instance, instead of trying to start
  a corpse and failing.
- The dispatch does not poll Agent37's `/v1/health`: that endpoint probes the template's agent
  harness, and the Amp images are shell images with no Agent37 agent gateway. For a shell image,
  the exec endpoint is the readiness signal. Exec retries use a stable run `name`, so a retry after
  a lost response returns the first run instead of starting the command twice.
- Instances are created with `auto_sleep: false`; the Amp provider owns pause/resume, so Agent37
  never sleeps an orb on its own.
- The disk-grow timer grows an orb from its configured `resources.disk` (5 GB for every type in
  the example matrix) in 5 GB steps to the shape max. Growth recreates the container and loses
  in-memory state; files under `mount_path` survive. Disk only grows; it cannot shrink. Stopped
  or sleeping orbs are skipped, and a `409 capacity_unavailable` is retried on the next timer
  run.
- An instance created with a different `mount_path` keeps it for life. If the disk was
  mounted on `/home/user`, it hides the image's `/home/user/.amp` and breaks
  `/usr/local/bin/amp`; delete that instance and let the next spawn create a new one with
  `/home/user/workspace`.
- `pause` always stops the instance: the disk survives, memory and processes do not. A fresh
  boot starts one `amp orb bootstrap` and executor, so a restored sleep checkpoint cannot leave
  stale processes fighting the new session.
- A sleeping instance is stopped before it is started, which discards the checkpoint. If an
  instance was already woken by something else and is stuck reconnecting, stop it once; the next
  spawn then boots fresh.
- A sleeper parked in cold storage cannot be stopped: Agent37 answers `400` until something wakes
  it. `spawn` skips the stop and starts it instead, which boots fresh anyway, and `pause` leaves
  it parked, which is what pause wanted.
- `ORB_IMAGE` and `ORB_SNAPSHOT_ID` are ignored: the registered Agent37 template decides the
  image, and project snapshots are not implemented.
- Agent37 is a third-party cloud. The repository checkout and orb disk live in Agent37, not in
  your own network, so this does not meet a data-residency or private-network requirement.
- Agent37 caps how many instances a workspace runs at once:

  > The limit counts only awake instances.
  >
  > — [Instance limits](https://www.agent37.com/docs/agents-api/billing#instance-limits)

  Top up the workspace to raise it. The cap is the reason to keep `pause` cheap for many
  parallel threads.
- If the default Agent37 sandbox cannot run the orb's browser or desktop stack (for example
  `/dev/shm` is too small), set `"type": "vm"` in `config.json`; it runs the same image on a full
  VM. See [VM instances](https://www.agent37.com/docs/agents-api/vm-instances).

## Debugging

Create returns once the computer is up, while exec can still answer `409 try_again` for a moment;
that race is why the exec retry loop exists. For the Amp images, the exec endpoint is the
readiness signal for shell commands. See
[Instance lifecycle](https://www.agent37.com/docs/agents-api/instance-lifecycle).

Inspect the instance instead of guessing from the dashboard's `running` label:

```bash
instance=<agent37-instance-id>
api_key=$(jq -r .agent37_api_key ~/.config/agent37-orb-provider/config.json)
curl -sS "https://api.agent37.com/v1/instances/$instance" \
  -H "Authorization: Bearer $api_key" |
  jq '{id,status,status_reason,created,template,image_ref,type,region,resources,mount_path,auto_sleep,past_due}'
curl -sS "https://sandbox.agent37.app/v1/instances/$instance/logs?tail=200" \
  -H "X-Agent37-Key: $api_key" |
  jq '{health, logs}'
```

`logs.health.running` tells you whether the container is up, and `status_reason` explains a failed
lifecycle operation; see [Read logs](https://www.agent37.com/docs/agents-api/logs). `created` is
epoch seconds, so `date -d @<created>` shows the age.

SSH is Agent37's own path into the instance, separate from the image: run `npx agent37 ssh setup`
once, then `ssh <instance-id>.agent37.app`. See [SSH](https://www.agent37.com/docs/agents-api/ssh)
for the tunnel, the default `root` login, and the `node@` user form.

Then check the image user and bootstrap:

```bash
sudo -u user -i bash -lc 'id; sudo -n true && echo "sudo ok"; amp --version'
tail -n 50 /home/user/.amp-bootstrap.log
```

The provider log shows each dispatch step; the thread's setup log shows the spawn output. If
the bootstrap check fails, the dispatch prints the last 50 lines of the bootstrap log.

The disk-grow timer logs each decision:

```bash
systemctl --user list-timers agent37-orb-provider-disk-grow.timer
journalctl --user -u agent37-orb-provider-disk-grow.service -n 50 --no-pager
```
