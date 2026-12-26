#!/usr/bin/env bash
# Amp self-hosted orb provider dispatch for Agent37.
#
# Amp runs this once per job with ORB_OPERATION=spawn|pause|delete and the
# variables from its dispatch contract. Each spawn finds or creates an Agent37
# instance, makes sure it is running, and starts `amp orb bootstrap` inside it.
# Pause stops the instance; delete removes it.
#
# Configuration lives in
#   ${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json
# See config.example.json for every field and default.
#
# Requires: bash, curl, jq, flock (util-linux). The Agent37 client itself is
# common.sh, installed next to this script.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

CONFIG_FILE=${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json

# Supplied by `amp orb provider` for every job.
: "${ORB_OPERATION:=}"
: "${ORB_ID:=}"
: "${ORB_TOKEN:=}"
: "${ORB_TYPE:=}"
: "${ORB_IMAGE:=}"
: "${ORB_SNAPSHOT_ID:=}"
: "${AMP_URL:=}"

# Set in validate(); 0 until then, and every budget check fails against it.
RUN_DEADLINE=0

# Loaded from config.json; empty until load_config() runs.
CFG_API_KEY=''
CFG_API_BASE=''
CFG_EXEC_BASE=''
CFG_TEMPLATE=''
CFG_REGION=''
CFG_TYPE=''
CFG_RESOURCES='null'
CFG_ORB_TYPE_MAP='null'
CFG_MOUNT_PATH=''
CFG_BOOTSTRAP_LOG=''
CFG_STATE_DIR=''
CFG_START_TIMEOUT_SECONDS=''
CFG_API_TIMEOUT_SECONDS=''
CFG_EXEC_RETRY_ATTEMPTS=''
CFG_EXEC_RETRY_MAX_DELAY=''
CFG_BOOTSTRAP_CHECK_TIMEOUT_SECONDS=''
CFG_LOCK_WAIT_SECONDS=''
CFG_BUDGET_SECONDS=''
CFG_DEBUG='false'
CFG_CACHE_DIRS=''

DEFAULT_CONFIG='{
  "api_base": "https://api.agent37.com",
  "exec_base": "https://sandbox.agent37.app",
  "template": "amp-orb",
  "region": "us",
  "type": "default",
  "resources": {"cpu": 2, "memory": 4, "disk": 2},
  "orb_type_map": null,
  "mount_path": "/home/user/workspace",
  "bootstrap_log": "/home/user/.cache/amp/logs/bootstrap.log",
  "cache_dirs": [
    ".cache", ".npm", ".bun/install/cache", ".local/share/pnpm/store", ".cargo/registry", ".cargo/git",
    "go/pkg/mod", ".gradle/caches", ".m2/repository", ".nuget/packages", ".yarn/berry/cache", "/tmp", "/nix",
    ".rustup", ".gradle/wrapper", ".m2/wrapper", ".local/share/NuGet/v3-cache", ".pnpm-store", ".bundle/cache",
    ".composer/cache", ".pub-cache", ".ivy2/cache", ".sbt/boot", ".conda/pkgs",
    "/var/cache/apt/archives", "/var/cache/pacman/pkg"
  ],
  "state_dir": null,
  "start_timeout_seconds": 180,
  "api_timeout_seconds": 120,
  "exec_retry_attempts": 10,
  "exec_retry_max_delay": 8,
  "bootstrap_check_timeout_seconds": 120,
  "lock_wait_seconds": 60,
  "budget_seconds": 270,
  "debug": false
}'

INSTANCE_ID=''
INSTANCE_JSON=''
INSTANCES_JSON=''
template=''
type=''
resources=''
region=''

# Shared log lines carry the operation and the orb, so parallel jobs stay apart.
log_prefix() {
	printf '[agent37-orb] %s %s' "${ORB_OPERATION:--}" "${ORB_ID:--}"
}

load_config() {
	local config values
	# A null in config.json means "not set": drop the top-level ones so they cannot
	# override a default with the string "null" further down.
	config=$(jq -c --argjson defaults "$DEFAULT_CONFIG" \
		'$defaults * (. | with_entries(select(.value != null)))' "$CONFIG_FILE" 2>/dev/null) ||
		die "cannot read configuration from $CONFIG_FILE"
	values=$(jq -r '[
		(.agent37_api_key // ""),
		.api_base,
		.exec_base,
		.template,
		.region,
		(.type // ""),
		(.resources | tojson),
		(.orb_type_map | tojson),
		.mount_path,
		.bootstrap_log,
		(.state_dir // ""),
		(.start_timeout_seconds | tostring),
		(.api_timeout_seconds | tostring),
		(.exec_retry_attempts | tostring),
		(.exec_retry_max_delay | tostring),
		(.bootstrap_check_timeout_seconds | tostring),
		(.lock_wait_seconds | tostring),
		(.budget_seconds | tostring),
		(.debug | tostring)
	] | map(tostring) | join("\u001f")' <<<"$config") || die "cannot parse configuration from $CONFIG_FILE"
	IFS=$'\x1f' read -r CFG_API_KEY CFG_API_BASE CFG_EXEC_BASE CFG_TEMPLATE CFG_REGION \
		CFG_TYPE CFG_RESOURCES CFG_ORB_TYPE_MAP CFG_MOUNT_PATH CFG_BOOTSTRAP_LOG CFG_STATE_DIR \
		CFG_START_TIMEOUT_SECONDS CFG_API_TIMEOUT_SECONDS CFG_EXEC_RETRY_ATTEMPTS \
		CFG_EXEC_RETRY_MAX_DELAY CFG_BOOTSTRAP_CHECK_TIMEOUT_SECONDS CFG_LOCK_WAIT_SECONDS \
		CFG_BUDGET_SECONDS CFG_DEBUG <<<"$values"
	CFG_API_BASE=${CFG_API_BASE%/}
	CFG_EXEC_BASE=${CFG_EXEC_BASE%/}
	if [ -z "$CFG_STATE_DIR" ]; then
		CFG_STATE_DIR=$(default_state_dir)
	fi
	CFG_CACHE_DIRS=$(jq -r '
		if (.cache_dirs | type) == "array"
			and all(.cache_dirs[]; type == "string" and length > 0
				and (contains("\n") | not) and (contains("\r") | not))
		then .cache_dirs[] else error("cache_dirs must be an array of nonempty strings") end
	' <<<"$config") || die "cache_dirs in $CONFIG_FILE must be an array of nonempty strings"
}

validate_cache_dirs() {
	local dir
	while IFS= read -r dir; do
		[ -n "$dir" ] || continue
		case "$dir" in
		. | .. | ./* | ../* | */./* | */../* | */. | */.. | */ | *//*)
			die "cache_dirs entries must be paths without . or .. components: $dir"
			;;
		esac
	done <<<"$CFG_CACHE_DIRS"
}

# A dispatch runs inside a wall-clock budget, so the shared client's retry
# loops and request timeouts both have to stay inside what is left of it.
budget_check() { check_budget; }
http_timeout() { request_timeout; }

# For a dispatch a failed exec is fatal: the bootstrap has to run.
retry_exec_or_die() {
	retry_exec "$@" || die "exec failed in $1"
}

# The whole job must finish within one wall-clock budget, because Amp requires a
# dispatch to complete within five minutes. Wait loops clamp their deadlines to
# the remaining budget, retry loops stop when it is gone, and every HTTP request
# caps its curl timeout at what is left, so a job cannot run far past it.

check_budget() {
	if [ "$(date +%s)" -ge "$RUN_DEADLINE" ]; then
		die "time budget of ${CFG_BUDGET_SECONDS}s ran out during ${ORB_OPERATION:-dispatch}"
	fi
}

remaining_seconds() {
	local remaining=$((RUN_DEADLINE - $(date +%s)))
	if [ "$remaining" -lt 1 ]; then
		remaining=1
	fi
	printf '%s' "$remaining"
}

clamp_timeout() {
	local seconds=$1 remaining
	check_budget
	remaining=$(remaining_seconds)
	if [ "$remaining" -lt "$seconds" ]; then
		printf '%s' "$remaining"
	else
		printf '%s' "$seconds"
	fi
}

request_timeout() {
	local timeout
	timeout=$(remaining_seconds)
	if [ "$timeout" -gt "$CFG_API_TIMEOUT_SECONDS" ]; then
		timeout=$CFG_API_TIMEOUT_SECONDS
	fi
	printf '%s' "$timeout"
}

select_options() {
	local options
	jq -e --arg default "$CFG_TEMPLATE" '
		all($default, (. // {})[].template; . == null or . == "amp-orb" or . == "amp-orb-arch")
	' <<<"$CFG_ORB_TYPE_MAP" >/dev/null || die 'template must be amp-orb or amp-orb-arch in config.json and orb_type_map'
	options=$(jq -n \
		--arg default_template "$CFG_TEMPLATE" \
		--arg default_type "$CFG_TYPE" \
		--arg default_region "$CFG_REGION" \
		--arg orb_type "$ORB_TYPE" \
		--argjson default_resources "$CFG_RESOURCES" \
		--argjson type_map "$CFG_ORB_TYPE_MAP" '
			($type_map // {}) as $map
			| ($map[$orb_type] // {}) as $entry
			| {
				template: ($entry.template // $default_template),
				type: ($entry.type // $default_type // ""),
				region: ($entry.region // $default_region // ""),
				resources: (
					(($default_resources // {}) + ($entry | {cpu, memory, disk} | with_entries(select(.value != null))))
					| if length > 0 then . else null end
				)
			}
		') || die "failed to build create options; check orb_type_map and resources in $CONFIG_FILE"
	values=$(jq -r '
		[.template, (.type // ""), (.resources // ""), (.region // "")]
		| map(if type == "object" then tojson else . end)
		| join("\u001f")
	' <<<"$options")
	IFS=$'\x1f' read -r template type resources region <<<"$values"
}

list_instances() {
	retry_request GET "/v1/instances" "" 3 1
	INSTANCES_JSON=$(instance_list_json) || die 'invalid instance list'
}

find_instance() {
	local count id
	list_instances
	count=$(jq --arg orb_id "$ORB_ID" '[.data[] | select(.metadata.amp_orb_id == $orb_id)] | length' <<<"$INSTANCES_JSON")
	if [ "$count" -gt 1 ]; then
		log "warning: $count instances carry amp_orb_id=$ORB_ID; using the first"
	fi
	id=$(jq -r --arg orb_id "$ORB_ID" '[.data[] | select(.metadata.amp_orb_id == $orb_id)][0].id // empty' <<<"$INSTANCES_JSON")
	if [ -z "$id" ]; then
		return 1
	fi
	INSTANCE_ID=$id
	INSTANCE_JSON=$(jq -c --arg id "$id" '.data[] | select(.id == $id)' <<<"$INSTANCES_JSON")
	return 0
}

get_instance() {
	retry_request GET "/v1/instances/$1" "" 3 1
	INSTANCE_JSON=$HTTP_BODY
}

wait_status() {
	local id=$1
	shift
	local timeout status reason wanted deadline
	timeout=$(clamp_timeout "$CFG_START_TIMEOUT_SECONDS")
	deadline=$(($(date +%s) + timeout))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		get_instance "$id"
		status=$(jq -r '.status // "unknown"' <<<"$INSTANCE_JSON")
		if jq -e '.past_due == true' <<<"$INSTANCE_JSON" >/dev/null 2>&1; then
			die "instance $id is past_due; fund the Agent37 workspace"
		fi
		for wanted in "$@"; do
			if [ "$status" = "$wanted" ]; then
				return 0
			fi
		done
		case "$status" in
		failed)
			reason=$(jq -r '.status_reason | if type == "object" then ([.code, .message] | map(select(. != null)) | join(": ")) else (. // "no reason given") end' <<<"$INSTANCE_JSON")
			die "instance $id is failed: $reason"
			;;
		deleted) die "instance $id was deleted" ;;
		deleting) die "instance $id is being deleted" ;;
		esac
		sleep 2
	done
	die "instance $id did not reach $* within ${timeout}s (last status: $status)"
}

wait_running() {
	wait_status "$1" running
}

wait_stopped() {
	wait_status "$1" stopped
}

# Wait for a deleting instance to disappear (GET answers 404 once it is gone).
wait_deleted() {
	local id=$1 timeout status='' deadline
	timeout=$(clamp_timeout "$CFG_START_TIMEOUT_SECONDS")
	deadline=$(($(date +%s) + timeout))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		api GET "/v1/instances/$id"
		case "$HTTP_STATUS" in
		404)
			log "instance $id is gone"
			return 0
			;;
		200)
			status=$(jq -r '.status // "unknown"' <<<"$HTTP_BODY")
			if [ "$status" = "deleted" ]; then
				log "instance $id is deleted"
				return 0
			fi
			;;
		429 | 5*)
			log "instance $id lookup returned $HTTP_STATUS; retrying"
			;;
		*)
			die "cannot watch instance $id: $HTTP_STATUS: $HTTP_BODY"
			;;
		esac
		sleep 2
	done
	die "instance $id did not disappear within ${timeout}s (last status: ${status:-unknown})"
}

create_instance() {
	local body id
	body=$(jq -n \
		--arg template "$template" \
		--arg name "$ORB_ID" \
		--arg mount_path "$CFG_MOUNT_PATH" \
		--arg cache_dirs "$CFG_CACHE_DIRS" \
		--arg region "$region" \
		--arg type "$type" \
		--argjson resources "${resources:-null}" \
		--arg orb_id "$ORB_ID" '
			{
				template: $template,
				name: $name,
				metadata: {amp_orb_id: $orb_id},
				mount_path: $mount_path,
				env: {ORB_MOUNT_PATH: $mount_path, ORB_CACHE_DIRS: $cache_dirs},
				auto_sleep: false
			}
			+ (if $region != "" then {region: $region} else {} end)
			+ (if $type != "" then {type: $type} else {} end)
			+ (if $resources != null then {resources: $resources} else {} end)
		') || die "failed to build create request"
	log "creating instance from template $template${ORB_TYPE:+ (orb type $ORB_TYPE)}"
	retry_request POST "/v1/instances" "$body"
	id=$(jq -r '.id // empty' <<<"$HTTP_BODY")
	[ -n "$id" ] || die "create response has no id: $HTTP_BODY"
	INSTANCE_ID=$id
	INSTANCE_JSON=$HTTP_BODY
}

start_instance() {
	log "starting instance $1"
	retry_request POST "/v1/instances/$1/start" "" 10 1 8
}

stop_instance() {
	local id=$1 attempt=1 delay=1 status
	log "stopping instance $id"
	while [ "$attempt" -le 10 ]; do
		check_budget
		api POST "/v1/instances/$id/stop"
		case "$HTTP_STATUS" in
		2*) return 0 ;;
		400)
			get_instance "$id"
			status=$(jq -r '.status // "unknown"' <<<"$INSTANCE_JSON")
			if [ "$status" = "stopped" ]; then
				log "instance $id is already stopped"
				return 0
			fi
			# A sleeper parked in cold storage cannot be stopped: Agent37 answers 400
			# and only start or delete gets it back. Say so separately, so callers can
			# start it (which boots fresh) instead of failing the job.
			if [ "$status" = "sleeping" ]; then
				log "instance $id is parked in cold storage; it cannot be stopped"
				return 2
			fi
			return 1
			;;
		*)
			if ! is_retryable_http; then
				return 1
			fi
			sleep "$delay"
			delay=$((delay * 2))
			[ "$delay" -le 8 ] || delay=8
			attempt=$((attempt + 1))
			;;
		esac
	done
	return 1
}

delete_instance() {
	local id=$1 attempt=1 delay=1
	log "deleting instance $id"
	while [ "$attempt" -le 10 ]; do
		check_budget
		api DELETE "/v1/instances/$id"
		case "$HTTP_STATUS" in
		2*) return 0 ;;
		404)
			log "instance $id was already deleted"
			return 0
			;;
		*)
			if ! is_retryable_http; then
				return 1
			fi
			sleep "$delay"
			delay=$((delay * 2))
			[ "$delay" -le 8 ] || delay=8
			attempt=$((attempt + 1))
			;;
		esac
	done
	return 1
}

cache_command() {
	local mount root args
	mount=$(jq -r '.mount_path // empty' <<<"$INSTANCE_JSON")
	if [[ $mount != /* || $mount == / ]]; then
		log "skipping cache relocation: instance has no usable mount_path" >&2
		return 0
	fi
	root=$(shell_quote "$mount/.orb-cache")
	mount=$(shell_quote "$mount")
	args=$(printf '%s' "$CFG_CACHE_DIRS" | jq -Rnr '[inputs] | @sh')
	cat <<EOF
(
[ -d $mount ] || exit 0
mkdir -p $root || exit 0
list=$root/cache_dirs
set -- $args
EOF
	cat <<'EOF'
tmp=$(mktemp "$list.XXXXXXXX") || exit 0
if [ "$#" -gt 0 ]; then
  printf '%s\n' "$@" > "$tmp" || { rm -f "$tmp"; exit 0; }
fi
if cmp -s "$tmp" "$list"; then
  rm -f "$tmp"
else
  mv -fT "$tmp" "$list" || exit 0
fi
EOF
	if [ -n "$args" ]; then
		printf 'sh /usr/local/lib/agent37-orb-cache/bootstrap-cache.sh %s "$@"\n' "$mount"
	fi
	printf ') >> %s 2>&1 || true\n' "$(shell_quote "$CFG_BOOTSTRAP_LOG")"
}

bootstrap_command() {
	local cmd
	cmd="set -eu
export HOME=/home/user
export USER=user
export ORB_TOKEN=$(shell_quote "$ORB_TOKEN")"
	if [ -n "$AMP_URL" ]; then
		cmd="$cmd
export AMP_URL=$(shell_quote "$AMP_URL")"
	fi
	# A redirect into a missing directory stops the shell before the bootstrap starts,
	# and a new orb may not have the log directory yet.
	cmd="$cmd
mkdir -p $(shell_quote "$(dirname -- "$CFG_BOOTSTRAP_LOG")")
: > $(shell_quote "$CFG_BOOTSTRAP_LOG")
$(cache_command)
exec amp orb bootstrap </dev/null >> $(shell_quote "$CFG_BOOTSTRAP_LOG") 2>&1"
	printf '%s' "$cmd"
}

# While it starts normally, the bootstrap writes nothing to the log it is started with.
# When it is not running, also show what its logger wrote to the Amp CLI log beside it,
# as "LEVEL: message".
bootstrap_check_command() {
	local pid=$1 cli_log
	cli_log=$(dirname -- "$CFG_BOOTSTRAP_LOG")/cli.log
	cat <<EOF
state=\$(sed 's/^.*) //;s/ .*//' /proc/$pid/stat 2>/dev/null)
case "\$state" in
''|Z|X)
  echo "bootstrap process is not running"
  tail -n 50 $(shell_quote "$CFG_BOOTSTRAP_LOG") 2>/dev/null || true
  log_lines=\$(grep -F 'headless-bootstrap' $(shell_quote "$cli_log") 2>/dev/null | tail -n 20)
  if [ -n "\$log_lines" ]; then
    echo "last bootstrap log lines:"
    printf '%s\n' "\$log_lines" | sed -E 's/.*"level":"([A-Z]+)","message":"([^"]*)".*/\1: \2/'
  fi
  exit 1 ;;
esac
# While the cache script runs, this PID is still sh -c, with the token in argv.
tr '\000' ' ' < /proc/$pid/cmdline | grep -Eq '(^|/)amp orb bootstrap $' || exit 2
EOF
}

check_bootstrap() {
	local id=$1 pid=$2 deadline check_name result='' timeout exit_code
	timeout=$(clamp_timeout "$CFG_BOOTSTRAP_CHECK_TIMEOUT_SECONDS")
	deadline=$(($(date +%s) + timeout))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		check_name="amp-bootstrap-check-$(date +%s)-$RANDOM"
		retry_exec_or_die "$id" "$(bootstrap_check_command "$pid")" "$check_name"
		result=$HTTP_BODY
		# A body without an exit_code is not a success: stop instead of polling a
		# response this script does not understand.
		exit_code=$(jq -r '.exit_code' <<<"$result" 2>/dev/null) || exit_code=''
		if [[ ! "$exit_code" =~ ^-?[0-9]+$ ]]; then
			die "bootstrap check returned no exit_code: $result"
		fi
		if [ "$exit_code" -eq 0 ]; then
			return 0
		fi
		[ "$exit_code" -eq 2 ] || break
		check_budget
		sleep 2
	done
	die "bootstrap check failed: $(jq -r '.stdout // ""' <<<"$result")$(jq -r '.stderr // ""' <<<"$result")"
}

start_bootstrap() {
	local id=$1 run_name pid
	run_name="amp-bootstrap-$(date +%s)-$RANDOM"
	log "starting amp orb bootstrap in $id"
	retry_exec_or_die "$id" "$(bootstrap_command)" "$run_name" true
	pid=$(jq -r '.pid // empty' <<<"$HTTP_BODY")
	[[ $pid =~ ^[1-9][0-9]*$ ]] || die 'bootstrap start returned no valid pid'
	check_bootstrap "$id" "$pid"
	log "bootstrap is running in $id"
}

acquire_lock() {
	open_lock "$(orb_lock_path "$ORB_ID")"
}

# Stop an instance so the next start boots fresh. A sleeper parked in cold storage
# cannot be stopped, and starting it boots fresh anyway, so that counts as done.
stop_for_clean_boot() {
	local id=$1 rc=0
	stop_instance "$id" || rc=$?
	case "$rc" in
	0) wait_stopped "$id" ;;
	2) log "instance $id stays parked; the start below boots it fresh" ;;
	*) die "failed to stop instance $id" ;;
	esac
}

do_spawn() {
	local status instance_template instance_mount instance_region
	if [ -n "$ORB_IMAGE" ]; then
		log "ignoring ORB_IMAGE=$ORB_IMAGE; the Agent37 template decides the image"
	fi
	if [ -n "$ORB_SNAPSHOT_ID" ]; then
		log "ignoring ORB_SNAPSHOT_ID=$ORB_SNAPSHOT_ID; project snapshots are not implemented"
	fi
	if find_instance; then
		status=$(jq -r '.status // "unknown"' <<<"$INSTANCE_JSON")
		instance_template=$(jq -r '.template // "unknown"' <<<"$INSTANCE_JSON")
		instance_mount=$(jq -r '.mount_path // ""' <<<"$INSTANCE_JSON")
		instance_region=$(jq -r '.region // ""' <<<"$INSTANCE_JSON")
		log "found instance $INSTANCE_ID ($status, template $instance_template)"
		if [ "$instance_template" != "unknown" ] && [ "${instance_template%@*}" != "${template%@*}" ]; then
			log "warning: instance template $instance_template differs from selected template $template; keeping the existing instance"
		fi
		if [ -n "$instance_mount" ] && [ "$instance_mount" != "$CFG_MOUNT_PATH" ]; then
			log "warning: instance mount_path $instance_mount differs from config mount_path $CFG_MOUNT_PATH; keeping the existing instance"
		fi
		if [ -n "$instance_region" ] && [ -n "$region" ] && [ "$instance_region" != "$region" ]; then
			log "warning: instance region $instance_region differs from selected region $region; an instance cannot move between regions"
		fi
		case "$status" in
		failed)
			log "instance $INSTANCE_ID is failed; deleting and recreating"
			delete_instance "$INSTANCE_ID" || die "failed to delete failed instance $INSTANCE_ID"
			# The delete is asynchronous: recreate only after the old instance is gone,
			# so find_instance cannot pick the one that is still disappearing.
			wait_deleted "$INSTANCE_ID"
			create_instance
			;;
		running) ;;
		stopped)
			start_instance "$INSTANCE_ID"
			;;
		sleeping)
			log "instance $INSTANCE_ID is sleeping; stopping it for a clean boot"
			stop_for_clean_boot "$INSTANCE_ID"
			start_instance "$INSTANCE_ID"
			;;
		stopping)
			log "instance $INSTANCE_ID is stopping; waiting before start"
			wait_stopped "$INSTANCE_ID"
			start_instance "$INSTANCE_ID"
			;;
		waking)
			log "instance $INSTANCE_ID is waking from a sleep checkpoint; waiting, then stopping it for a clean boot"
			wait_status "$INSTANCE_ID" running stopped sleeping
			status=$(jq -r '.status // "unknown"' <<<"$INSTANCE_JSON")
			if [ "$status" = "running" ] || [ "$status" = "sleeping" ]; then
				stop_for_clean_boot "$INSTANCE_ID"
			fi
			start_instance "$INSTANCE_ID"
			;;
		starting | restarting | updating | provisioning)
			log "instance $INSTANCE_ID is $status; waiting for it to settle"
			;;
		deleting | deleted)
			log "instance $INSTANCE_ID is $status; waiting for it to disappear before recreating"
			wait_deleted "$INSTANCE_ID"
			create_instance
			;;
		*)
			start_instance "$INSTANCE_ID"
			;;
		esac
	else
		create_instance
	fi
	wait_running "$INSTANCE_ID"
	start_bootstrap "$INSTANCE_ID"
}

do_pause() {
	local status rc
	if ! find_instance; then
		log "no instance found; nothing to pause"
		return 0
	fi
	if [ -n "$ORB_SNAPSHOT_ID" ]; then
		log "ignoring ORB_SNAPSHOT_ID=$ORB_SNAPSHOT_ID; project snapshots are not implemented"
	fi
	# Stop answers 400 while a transition owns the instance, so wait it out
	# instead of failing; pause is idempotent, so a retry is fine too.
	status=$(jq -r '.status // "unknown"' <<<"$INSTANCE_JSON")
	case "$status" in
	running | stopped | sleeping) ;;
	stopping)
		log "instance $INSTANCE_ID is stopping; waiting for it to settle"
		wait_status "$INSTANCE_ID" stopped sleeping
		;;
	starting | waking | restarting | updating | provisioning)
		log "instance $INSTANCE_ID is $status; waiting for it to settle"
		wait_status "$INSTANCE_ID" running stopped sleeping
		;;
	esac
	# Pause leaves a cold-storage sleeper alone: it holds no CPU or memory, and
	# Agent37 refuses to stop it. It is already parked, which is what pause wants.
	rc=0
	stop_instance "$INSTANCE_ID" || rc=$?
	case "$rc" in
	0) ;;
	2) log "instance $INSTANCE_ID is parked in cold storage; leaving it parked" ;;
	*) die "failed to stop instance $INSTANCE_ID" ;;
	esac
}

do_delete() {
	if ! find_instance; then
		log "no instance found; nothing to delete"
	else
		delete_instance "$INSTANCE_ID" || die "failed to delete instance $INSTANCE_ID"
	fi
}

validate() {
	command -v curl >/dev/null 2>&1 || die "curl is required"
	command -v jq >/dev/null 2>&1 || die "jq is required"
	command -v flock >/dev/null 2>&1 || die "flock is required"
	load_config
	[ -n "$CFG_API_KEY" ] || die "agent37_api_key is missing from $CONFIG_FILE"
	[ -n "$ORB_ID" ] || die "ORB_ID is not set"
	validate_cache_dirs
	case "$ORB_OPERATION" in
	spawn | pause | delete) ;;
	*) die "ORB_OPERATION must be spawn, pause, or delete (got \"$ORB_OPERATION\")" ;;
	esac
	if [ "$ORB_OPERATION" = "spawn" ]; then
		[ -n "$ORB_TOKEN" ] || die "ORB_TOKEN is not set for spawn"
	fi
	require_integer 'budget_seconds' "$CFG_BUDGET_SECONDS" 1 0
	require_integer 'start_timeout_seconds' "$CFG_START_TIMEOUT_SECONDS" 1 0
	require_integer 'api_timeout_seconds' "$CFG_API_TIMEOUT_SECONDS" 1 600
	require_integer 'exec_retry_attempts' "$CFG_EXEC_RETRY_ATTEMPTS" 1 100
	require_integer 'exec_retry_max_delay' "$CFG_EXEC_RETRY_MAX_DELAY" 1 60
	require_integer 'bootstrap_check_timeout_seconds' "$CFG_BOOTSTRAP_CHECK_TIMEOUT_SECONDS" 1 0
	require_integer 'lock_wait_seconds' "$CFG_LOCK_WAIT_SECONDS" 1 600
	if [ "$CFG_BUDGET_SECONDS" -gt 300 ]; then
		log "warning: budget_seconds=$CFG_BUDGET_SECONDS is above the five minutes Amp allows one job"
	fi
	RUN_DEADLINE=$(($(date +%s) + CFG_BUDGET_SECONDS))
}

main() {
	validate
	if [ "$ORB_OPERATION" = "spawn" ]; then
		select_options
	fi
	log "operation=$ORB_OPERATION${template:+ template=$template}${region:+ region=$region}"
	acquire_lock
	case "$ORB_OPERATION" in
	spawn) do_spawn ;;
	pause) do_pause ;;
	delete) do_delete ;;
	esac
	log "done"
}

main "$@"
