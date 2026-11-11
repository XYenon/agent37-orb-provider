# Development

## How the scripts were verified

The scripts were checked during development against a local mock of the Agent37 API. Those mock
harnesses are not part of this repository, so what follows records what was exercised rather than
a test suite you can run.

For the dispatch, the mock covered create, start, stop, exec, delete, template lookup, orb-type
resources, per-type template, region, and mount-path selection, snapshot-id handling, failed
template lookup, concurrent spawns, the `deleting`-state recreate path, `pause` during
`waking`/`stopping`, pause on a sleeping instance, spawn on a sleeping or waking instance (stop
before start, so no checkpoint is restored), a sleeper parked in cold storage (stop answers `400`,
so the spawn starts it instead of failing), and the time budget: a spawn whose execs keep
answering `409` fails at `budget_seconds` (270s default, under the five minutes Amp allows)
instead of retrying past the limit, with every HTTP request's timeout clamped to what is left.
Setting `"debug": true` in `config.json` was checked to log request lines but never the API key,
`ORB_TOKEN`, or auth headers. The retry paths were exercised too: `409 try_again` and
`429 rate_limited` retry, `409 instance_limit_reached` does not, a bootstrap check with exit_code
1 retries, stop and delete retry `409`, a `stopping` instance waits then starts, and a start
`409 capacity_unavailable` retries.

For `disk-grow.sh`, the mock instance list, exec, and resize endpoints exercised growth from 5G to
10G and then 12G, the stop at the shape max, `m` going 5 -> 10 -> 15 -> 20, skipping sleeping
instances, skipping non-provider templates such as `agent37-app`, and skipping instances whose
`metadata.amp_orb_id` is missing, null, or empty, so an instance created outside the provider is
never exec'd or resized even on a monitored template. It also covered a 202 move handled by
polling, a 409 capacity error logged without retrying in the same run, and an instance whose `df`
output is empty being skipped. The mock kept the trailing newline in `stdout`, as the API does,
which is why the parse takes the last non-empty line: no trailing newline, one, three, CRLF, and
blank lines all resolve to the same `df` line. Its execs carry a per-run `name`, so a resend after
a lost response returns the first run instead of re-running `df`. A config with
`disk_grow.enabled` false was checked to exit before any API call.

`install.sh` was checked with mock `systemctl`, `loginctl`, and `amp` commands in a temporary
home: a fresh install with flags, interactive prompts for every install option, an install on
existing `config.json` and `env` (auto-upgrade without changing either), an explicit `upgrade`,
`uninstall --yes`, `--keep-config`, `--keep-linger`, uninstall without an installation, a
non-interactive install with missing tokens, and a non-TTY uninstall without `--yes`. The checks
also covered that `config.json` holds the supplied Agent37 key and settings with the template
derived from the image, invalid type and resources values are rejected before either file is
written, `env` holds only `AMP_ORB_PROVIDER_TOKEN`, the disk-grow timer is enabled or disabled to
match `disk_grow.enabled`, and linger is disabled only when this installer enabled it.

The template check was exercised against a local mock of the Agent37 templates API, pointed at
with `AGENT37_API_BASE`: an official template with the right entrypoint, a missing template
registered automatically, a wrong official entrypoint patched through `PATCH`, an arch template
registered without an entrypoint, an unreachable API that aborts the install, and an upgrade that
also ensures the configured template. Registration bodies were checked to carry
`entrypoint: ["sleep", "infinity"]` for the official image and no entrypoint for arch. The checks
also covered existing installs, a trailing-slash API base, an empty 200 body, and a 201 PATCH
response.

The missing-Amp path was checked with a curl stub for the official installer: the default install
created `~/.local/bin/amp` and continued, an interactive prompt could install or abort,
`--no-install-amp` aborted before writing files, and a failing installer aborted too.

## Real Agent37 smoke test

The dispatch has also been run against a real Agent37 workspace: a live spawn created an instance
and started bootstrap, and that run exposed the race where Agent37 reports `running` before its
exec endpoint accepts commands, which is why the exec retry loop exists. That run predates the
shared client in `common.sh`, so re-run it after touching the transport. A first real smoke test
should create one instance, exec `id && sudo -n true && amp --version`, then stop, start, and
delete it.

## Static checks

`bash -n`, `shellcheck -x`, and `shfmt` pass on `common.sh`, `dispatch.sh`, `disk-grow.sh`, and
`install.sh`. `dispatch.sh` and `disk-grow.sh` source `common.sh`, so shellcheck needs `-x` to
follow it. The timer and service pass `systemd-analyze --user verify` when installed at the XDG
paths in [Installation](installation.md).
