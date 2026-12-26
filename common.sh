#!/usr/bin/env bash
# Shared Agent37 client and lifecycle state for provider scripts.
#
# Sourced, never executed. Callers load their configuration and define
# log_prefix() before using the client.
#
# A script that runs under a wall-clock budget overrides budget_check() and
# http_timeout(); the defaults below do neither.
#
# Requires: bash, curl, jq, flock (util-linux).

# Project snapshots are saved as Agent37 workspace templates named after a hash of
# Amp's ORB_SNAPSHOT_ID. snapshot-gc.sh deletes expired templates by these markers.
# shellcheck disable=SC2034 # used by the scripts that source this file
SNAPSHOT_TEMPLATE_PREFIX=amp-snap-
# shellcheck disable=SC2034 # used by the scripts that source this file
SNAPSHOT_DESCRIPTION_PREFIX='Amp snapshot '

CONFIG_FILE=${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json

DEFAULT_CONFIG='{
  "api_base": "https://api.agent37.com",
  "exec_base": "https://sandbox.agent37.app",
  "template": "amp-orb",
  "region": "us",
  "type": "default",
  "resources": {"cpu": 2, "memory": 4, "disk": 5},
  "auto_delete_seconds": null,
  "snapshots": {
    "enabled": true,
    "gc": {
      "enabled": true,
      "max_age_hours": 72
    }
  },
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
  "budget_seconds": null,
  "debug": false,
  "disk_grow": {
    "enabled": true,
    "step_gb": 5,
    "threshold_percent": 90,
    "min_free_gb": 1,
    "dry_run": false
  }
}'

# Scratch space for the last response body and curl's own stderr. The scripts
# must not install their own EXIT trap.
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agent37-orb.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT
RESPONSE_FILE=$TMP_DIR/response.json
CURL_ERR=$TMP_DIR/curl.err

# Result of the last api()/exec_api() call.
HTTP_STATUS=000
HTTP_BODY=''

log() {
	printf '%s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(log_prefix)" "$*"
}

die() {
	printf '%s %s: ERROR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(log_prefix)" "$*" >&2
	exit 1
}

debug() {
	if [ "${CFG_DEBUG:-false}" = true ]; then
		log "debug: $*"
	fi
}

read_config() {
	# A null in config.json means "not set": drop the top-level ones so they cannot
	# override a default with the string "null" further down.
	jq -c --argjson defaults "$DEFAULT_CONFIG" \
		'$defaults * (. | with_entries(select(.value != null)))' "$CONFIG_FILE" 2>/dev/null ||
		die "cannot read configuration from $CONFIG_FILE"
}

require_commands() {
	local cmd
	for cmd in "$@"; do
		command -v "$cmd" >/dev/null 2>&1 || die "$cmd is required"
	done
}

require_boolean() {
	local name=$1 value=$2
	case "$value" in
	true | false) ;;
	*) die "$name must be true or false" ;;
	esac
}

require_integer() {
	local name=$1 value=$2 min=$3 max=$4
	case "$value" in
	'' | *[!0-9]*) die "$name must be an integer (got \"$value\")" ;;
	esac
	if [ "$value" -lt "$min" ]; then
		die "$name must be at least $min (got $value)"
	fi
	if [ "$max" -gt 0 ] && [ "$value" -gt "$max" ]; then
		die "$name must be between $min and $max (got $value)"
	fi
}

urlencode() {
	jq -rn --arg value "$1" '$value | @uri'
}

shell_quote() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Agent37 answers with {"error":{"code":"..."}} on both API catalogs, but the
# transport rejections in front of sandbox.agent37.app use a flat
# {"error":"..."}. Read both shapes.
error_code() {
	jq -r '
		if (.error | type) == "object" then (.error.code // empty)
		elif (.error | type) == "string" then .error
		else empty end
	' <<<"$HTTP_BODY" 2>/dev/null || true
}

is_retryable_code() {
	case "$1" in
	try_again | no_capacity | provisioning_failed | image_ingest_failed | rate_limited | \
		capacity_unavailable | container_unavailable | container_unreachable | \
		upstream_unreachable | instance_saturated | host_mesh_not_ready | \
		wake_timeout | wake_failed | upstream_timeout | internal_error)
		return 0
		;;
	*) return 1 ;;
	esac
}

is_retryable_http() {
	local code
	code=$(error_code)
	if [ -n "$code" ]; then
		is_retryable_code "$code"
		return
	fi
	case "$HTTP_STATUS" in
	502 | 503 | 504) return 0 ;;
	*) return 1 ;;
	esac
}

# Overridden by a script that has a wall-clock budget to stay inside.
budget_check() {
	return 0
}

# Linux uptime is monotonic and has centisecond precision.
monotonic_cs() {
	local uptime
	IFS=' ' read -r uptime _ </proc/uptime || return 1
	printf '%d' "$((10#${uptime/./}))"
}

# Leave half the dispatch lock wait available for dispatch itself.
orb_lock_deadline() {
	local now
	now=$(monotonic_cs) || return 1
	printf '%d' "$((now + CFG_LOCK_WAIT_SECONDS * 50))"
}

# Both request timeouts and retry sleeps use the same remaining lock budget.
bounded_lock_timeout() {
	if [ -z "${lock_deadline:-}" ]; then
		printf '%s' "$1"
		return
	fi
	local now remaining limit=$(($1 * 100))
	now=$(monotonic_cs) || return 1
	remaining=$((lock_deadline - now))
	((remaining > 0)) || return 1
	if ((remaining < limit)); then limit=$remaining; fi
	printf '%d.%02d' "$((limit / 100))" "$((limit % 100))"
}

# Dispatch overrides this with its job budget.
http_timeout() {
	bounded_lock_timeout "$CFG_API_TIMEOUT_SECONDS"
}

# headers holds any further request headers, one per line. They reach curl on
# stdin with the auth header, so neither appears in a process list.
http_request() {
	local method=$1 url=$2 auth=$3 data=${4-} headers=${5-}
	local timeout header_lines=$auth
	if ! timeout=$(http_timeout); then
		HTTP_STATUS=000
		HTTP_BODY='request time budget exhausted'
		return 0
	fi
	local curl_args=(-sS -o "$RESPONSE_FILE" -w '%{http_code}' -X "$method" "$url"
		--max-time "$timeout")
	if [ -n "$data" ]; then
		curl_args+=(-H 'Content-Type: application/json' --data "$data")
	fi
	if [ -n "$headers" ]; then
		header_lines+=$'\n'"$headers"
	fi
	if HTTP_STATUS=$(printf '%s\n' "$header_lines" | curl -q -H @- "${curl_args[@]}" 2>"$CURL_ERR"); then
		HTTP_BODY=$(cat "$RESPONSE_FILE")
	else
		HTTP_STATUS=000
		HTTP_BODY=$(cat "$CURL_ERR" 2>/dev/null || true)
	fi
}

api() {
	local method=$1 path=$2 data=${3-} headers=${4-}
	http_request "$method" "$CFG_API_BASE$path" "Authorization: Bearer $CFG_API_KEY" "$data" "$headers"
	debug "$method $path -> $HTTP_STATUS"
}

exec_api() {
	local id=$1 command=$2 name=$3 background=${4:-false}
	local body
	body=$(jq -n --arg command "$command" --arg name "$name" --argjson background "$background" \
		'{command:$command, name:$name, background:$background}') ||
		die "failed to build exec request"
	http_request POST "$CFG_EXEC_BASE/v1/instances/$id/exec" "X-Agent37-Key: $CFG_API_KEY" "$body"
	debug "exec $id -> $HTTP_STATUS"
}

retry_request() {
	local method=$1 path=$2 data=${3-} attempts=${4:-3} delay=${5:-1} max_delay=${6:-0}
	local attempt=1
	while :; do
		budget_check
		api "$method" "$path" "$data"
		if [ "$HTTP_STATUS" -ge 200 ] && [ "$HTTP_STATUS" -lt 300 ]; then
			return 0
		fi
		if [ "$attempt" -ge "$attempts" ] || ! is_retryable_http; then
			die "$method $path failed with $HTTP_STATUS: $HTTP_BODY"
		fi
		log "retrying $method $path in ${delay}s after $HTTP_STATUS"
		sleep "$delay"
		delay=$((delay * 2))
		if [ "$max_delay" -gt 0 ] && [ "$delay" -gt "$max_delay" ]; then
			delay=$max_delay
		fi
		attempt=$((attempt + 1))
	done
}

# Retry an exec while Agent37 says to. A terminal failure is logged here and
# reported as a nonzero return, so the caller decides whether it is fatal.
retry_exec() {
	local attempt=1 delay=1 code pause
	while :; do
		budget_check
		exec_api "$@"
		if [ "$HTTP_STATUS" -ge 200 ] && [ "$HTTP_STATUS" -lt 300 ]; then
			return 0
		fi
		code=$(error_code)
		if [ "$attempt" -ge "$CFG_EXEC_RETRY_ATTEMPTS" ] || ! is_retryable_http; then
			log "exec failed with $HTTP_STATUS${code:+ ($code)}: $HTTP_BODY"
			return 1
		fi
		pause=$(bounded_lock_timeout "$delay") || return 1
		log "retrying exec in ${pause}s after $HTTP_STATUS${code:+ ($code)}"
		sleep "$pause"
		attempt=$((attempt + 1))
		delay=$((delay * 2))
		if [ "$delay" -gt "$CFG_EXEC_RETRY_MAX_DELAY" ]; then
			delay=$CFG_EXEC_RETRY_MAX_DELAY
		fi
	done
}

default_state_dir() {
	local dir
	if [ -n "${RUNTIME_DIRECTORY:-}" ]; then
		dir=${RUNTIME_DIRECTORY%%:*}
	elif [ -n "${STATE_DIRECTORY:-}" ]; then
		dir=${STATE_DIRECTORY%%:*}
	elif [ -n "${XDG_RUNTIME_DIR:-}" ]; then
		dir=$XDG_RUNTIME_DIR/agent37-orb-provider
	else
		dir=${TMPDIR:-/tmp}/agent37-amp-orbs
	fi
	printf '%s' "$dir"
}

instance_list_json() {
	jq -ces 'select(length == 1) | .[0]
		| select(type == "object" and (.data | type) == "array")' <<<"$HTTP_BODY"
}

orb_lock_path() {
	local orb_id=$1
	printf '%s/%s.lock' "$CFG_STATE_DIR" "${orb_id//[^A-Za-z0-9._-]/_}"
}

# Call in a subshell. Return 2 when the file cannot be opened, or 1 when flock fails.
try_orb_lock() {
	local lock_file
	lock_file=$(orb_lock_path "$1")
	exec {ORB_LOCK_FD}>"$lock_file" || return 2
	flock -n "$ORB_LOCK_FD" || return 1
}

# open_lock <lock-file>: take an exclusive lock, creating the directory first.
open_lock() {
	local lock_file=$1 dir
	dir=$(dirname -- "$lock_file")
	mkdir -p "$dir" || die "cannot create state directory $dir"
	exec {LOCK_FD}>"$lock_file" || die "cannot open lock file $lock_file"
	flock -w "$CFG_LOCK_WAIT_SECONDS" "$LOCK_FD" || die "timed out waiting for lock $lock_file"
}

# Only for operations safe to repeat after a lost response (HTTP 000).
can_retry_request() {
	[ "$1" -lt 3 ] && { [ "$HTTP_STATUS" = 000 ] || is_retryable_http; }
}

# Dispatch passes its deadline. The cleanup timer only has the lock wait limit.
lock_snapshot() {
	local deadline=${2:-} wait=$CFG_LOCK_WAIT_SECONDS remaining
	mkdir -p "$CFG_STATE_DIR" || return 1
	if [ -n "$deadline" ]; then
		remaining=$((deadline - $(date +%s)))
		((remaining > 0)) || return 1
		if ((remaining < wait)); then wait=$remaining; fi
	fi
	exec {SNAPSHOT_LOCK_FD}>"$CFG_STATE_DIR/$1.lock" || return 1
	flock -w "$wait" "$SNAPSHOT_LOCK_FD" || {
		unlock_snapshot
		return 1
	}
}

unlock_snapshot() {
	exec {SNAPSHOT_LOCK_FD}>&-
}
