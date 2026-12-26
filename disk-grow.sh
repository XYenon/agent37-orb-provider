#!/usr/bin/env bash
# Grow Agent37 orb disks when their persistent workspace is nearly full.
#
# Run by agent37-orb-provider-disk-grow.service/timer. It lists the provider's
# Agent37 instances, checks disk metrics (falling back to df), and calls
# the resize API with min(current + step, shape max) when the threshold is
# reached.
#
# An instance belongs to this provider only when it carries the
# metadata.amp_orb_id that dispatch.sh sets on create. Instances made any other
# way (dashboard, another tool, a hand-written request) are never exec'd or
# resized. Instances created from project snapshot templates carry the same
# metadata, so they are monitored too.
#
# Configuration lives in
#   ${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json
# See config.example.json for every field and default.
#
# Requires: bash, curl, jq, flock (util-linux). The Agent37 client itself is
# common.sh, installed next to this script.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

CONFIG_FILE=${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json

# Loaded from config.json; empty until load_config() runs.
CFG_API_KEY=''
CFG_API_BASE=''
CFG_EXEC_BASE=''
CFG_STATE_DIR=''
CFG_EXEC_RETRY_ATTEMPTS=''
CFG_EXEC_RETRY_MAX_DELAY=''
CFG_API_TIMEOUT_SECONDS=''
CFG_LOCK_WAIT_SECONDS=''
CFG_DEBUG='false'
CFG_DISK_GROW_ENABLED='true'
CFG_DISK_GROW_STEP_GB=''
CFG_DISK_GROW_THRESHOLD_PERCENT=''
CFG_DISK_GROW_MIN_FREE_GB=''
CFG_DISK_GROW_DRY_RUN='false'

DEFAULT_CONFIG='{
  "api_base": "https://api.agent37.com",
  "exec_base": "https://sandbox.agent37.app",
  "state_dir": null,
  "exec_retry_attempts": 10,
  "exec_retry_max_delay": 8,
  "api_timeout_seconds": 120,
  "lock_wait_seconds": 60,
  "debug": false,
  "disk_grow": {
    "enabled": true,
    "step_gb": 5,
    "threshold_percent": 90,
    "min_free_gb": 1,
    "dry_run": false
  }
}'

log_prefix() {
	printf 'disk-grow'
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
		(.state_dir // ""),
		(.exec_retry_attempts | tostring),
		(.exec_retry_max_delay | tostring),
		(.api_timeout_seconds | tostring),
		(.lock_wait_seconds | tostring),
		(.debug | tostring),
		(.disk_grow.enabled | tostring),
		(.disk_grow.step_gb | tostring),
		(.disk_grow.threshold_percent | tostring),
		(.disk_grow.min_free_gb | tostring),
		(.disk_grow.dry_run | tostring)
	] | map(tostring) | join("\u001f")' <<<"$config") || die "cannot parse configuration from $CONFIG_FILE"
	IFS=$'\x1f' read -r CFG_API_KEY CFG_API_BASE CFG_EXEC_BASE \
		CFG_STATE_DIR CFG_EXEC_RETRY_ATTEMPTS CFG_EXEC_RETRY_MAX_DELAY \
		CFG_API_TIMEOUT_SECONDS CFG_LOCK_WAIT_SECONDS CFG_DEBUG CFG_DISK_GROW_ENABLED \
		CFG_DISK_GROW_STEP_GB CFG_DISK_GROW_THRESHOLD_PERCENT CFG_DISK_GROW_MIN_FREE_GB \
		CFG_DISK_GROW_DRY_RUN <<<"$values"
	CFG_API_BASE=${CFG_API_BASE%/}
	CFG_EXEC_BASE=${CFG_EXEC_BASE%/}
	if [ -z "$CFG_STATE_DIR" ]; then
		CFG_STATE_DIR=$(default_state_dir)
	fi
}

shape_max() {
	local type=$1 cpu=$2 memory=$3
	case "$type:$cpu:$memory" in
	vm:2:4 | performance:2:4) printf '60\n' ;;
	vm:* | performance:*) printf '100\n' ;;
	*)
		case "$cpu:$memory" in
		2:4) printf '12\n' ;;
		4:8) printf '20\n' ;;
		4:16) printf '40\n' ;;
		4:32) printf '80\n' ;;
		*)
			log "unknown default shape ${cpu}vCPU/${memory}GB; using 80 GB max" >&2
			printf '80\n'
			;;
		esac
		;;
	esac
}

wait_for_disk() {
	local id=$1 target=$2 attempt=1
	while [ "$attempt" -le 60 ]; do
		api GET "/v1/instances/$id"
		if [ "$HTTP_STATUS" = 200 ]; then
			if jq -e '.status == "failed"' <<<"$HTTP_BODY" >/dev/null; then
				log "instance $id failed after resize"
				return 1
			fi
			jq -e --argjson target "$target" '.resources.disk | numbers | . >= $target' <<<"$HTTP_BODY" >/dev/null && return 0
		fi
		sleep 2
		attempt=$((attempt + 1))
	done
	log "instance $id did not reach ${target}G before the resize check timed out"
	return 1
}

grow_disk() {
	local id=$1 current=$2 max=$3 new
	new=$((current + CFG_DISK_GROW_STEP_GB))
	if [ "$new" -gt "$max" ]; then
		new=$max
	fi
	if [ "$new" -le "$current" ]; then
		return 0
	fi
	log "growing $id disk from ${current}G to ${new}G (shape max ${max}G)"
	if [ "$CFG_DISK_GROW_DRY_RUN" = true ]; then
		log "dry run: skipping resize"
		return 0
	fi
	api POST "/v1/instances/$id/resize" "$(jq -n --argjson disk "$new" '{disk: $disk}')"
	case "$HTTP_STATUS" in
	200)
		log "resize accepted; $id is ${new}G"
		;;
	202)
		log "resize accepted with 202; polling $id"
		exec {ORB_LOCK_FD}>&-
		lock_deadline=''
		wait_for_disk "$id" "$new" || true
		;;
	*)
		log "resize failed with $HTTP_STATUS: $HTTP_BODY"
		return 1
		;;
	esac
}

check_instance() (
	local id=$1 status=$2 type=$3 cpu=$4 memory=$5 disk=$6 orb=$7 max avail used_percent min_free_kb
	local sample='' lock_deadline mount
	if [ "$status" != running ]; then
		debug "skip $id: status $status"
		return 0
	fi
	if [ -z "$disk" ] || [ "$disk" -le 0 ]; then
		log "skip $id: no disk in resources"
		return 0
	fi
	max=$(shape_max "$type" "$cpu" "$memory")
	if [ "$disk" -ge "$max" ]; then
		debug "skip $id: disk ${disk}G is at the ${max}G shape max"
		return 0
	fi
	# Host metrics never wake an instance. New disks can take two samples to appear.
	api GET "/v1/instances/$id/metrics?hours=1"
	if [ "$HTTP_STATUS" = 200 ]; then
		sample=$(jq -er --argjson disk "$disk" '
			.limits.disk_bytes as $limit
			| select($limit == $disk * 1073741824)
			| .series.disk_bytes[-1] as [$time, $used]
			| select($time | numbers | . >= now - 120 and . <= now)
			| select($used | numbers | . >= 0)
			| [($used * 100 / $limit | floor), (($limit - $used) / 1024 | floor)] | @tsv
		' <<<"$HTTP_BODY" 2>/dev/null) || sample=''
	fi
	min_free_kb=$((CFG_DISK_GROW_MIN_FREE_GB * 1024 * 1024))
	if [ -n "$sample" ]; then
		read -r used_percent avail <<<"$sample"
		if [ "$used_percent" -lt "$CFG_DISK_GROW_THRESHOLD_PERCENT" ] && [ "$avail" -ge "$min_free_kb" ]; then
			debug "$id ${used_percent}% used, ${avail} KB free, disk ${disk}G; ok"
			return 0
		fi
	fi
	lock_deadline=$(orb_lock_deadline) || die 'cannot read disk grow lock clock'
	try_orb_lock "$orb" || {
		[ "$?" = 1 ] || return 1
		log "skip $id: Orb lock busy"
		return 0
	}
	# Recheck under the Orb lock before resize or Exec, which can wake a sleeper.
	api GET "/v1/instances/$id"
	if [ "$HTTP_STATUS" != 200 ] || ! jq -e --arg orb "$orb" --argjson disk "$disk" '
		.status == "running" and .metadata.amp_orb_id == $orb and .resources.disk == $disk
	' <<<"$HTTP_BODY" >/dev/null; then
		log "skip $id: instance changed before disk check"
		return 0
	fi
	if [ -z "$sample" ]; then
		mount=$(jq -r '.mount_path // empty' <<<"$HTTP_BODY")
		if [[ $mount != /* || $mount == / ]]; then
			log "skip $id: instance has no usable mount_path"
			return 0
		fi
		if ! retry_exec "$id" "df -P -k $(shell_quote "$mount") | tail -n 1" "disk-grow-df-$id-$(date +%s)"; then
			log "skip $id: cannot read $mount usage"
			return 0
		fi
		sample=$(jq -r '
			.stdout | capture("(?m)^\\S+ +[0-9]+ +[0-9]+ +(?<free>[0-9]+) +(?<pct>[0-9]+)%")
			| [.pct, .free] | @tsv
		' <<<"$HTTP_BODY") || sample=''
		if [ -z "$sample" ]; then
			log "skip $id: cannot parse df output"
			return 0
		fi
		read -r used_percent avail <<<"$sample"
	fi
	if [ "$used_percent" -ge "$CFG_DISK_GROW_THRESHOLD_PERCENT" ] || [ "$avail" -lt "$min_free_kb" ]; then
		log "$id ${used_percent}% used, ${avail} KB free, disk ${disk}G; growing"
		grow_disk "$id" "$disk" "$max" || true
	else
		debug "$id ${used_percent}% used, ${avail} KB free, disk ${disk}G; ok"
	fi
)

main() {
	command -v curl >/dev/null 2>&1 || die 'curl is required'
	command -v jq >/dev/null 2>&1 || die 'jq is required'
	command -v flock >/dev/null 2>&1 || die 'flock is required'
	load_config
	case "$CFG_DISK_GROW_ENABLED" in
	true | false) ;;
	*) die 'disk_grow.enabled must be true or false' ;;
	esac
	if [ "$CFG_DISK_GROW_ENABLED" = false ]; then
		debug 'disk autogrow is disabled'
		return 0
	fi
	[ -n "$CFG_API_KEY" ] || die "agent37_api_key is missing from $CONFIG_FILE"
	require_integer 'disk_grow.step_gb' "$CFG_DISK_GROW_STEP_GB" 1 100
	require_integer 'disk_grow.threshold_percent' "$CFG_DISK_GROW_THRESHOLD_PERCENT" 1 100
	require_integer 'disk_grow.min_free_gb' "$CFG_DISK_GROW_MIN_FREE_GB" 0 1000
	require_integer 'exec_retry_attempts' "$CFG_EXEC_RETRY_ATTEMPTS" 1 100
	require_integer 'exec_retry_max_delay' "$CFG_EXEC_RETRY_MAX_DELAY" 1 60
	require_integer 'api_timeout_seconds' "$CFG_API_TIMEOUT_SECONDS" 1 600
	require_integer 'lock_wait_seconds' "$CFG_LOCK_WAIT_SECONDS" 1 600

	open_lock "$CFG_STATE_DIR/disk-grow.lock"

	api GET '/v1/instances'
	[ "$HTTP_STATUS" = 200 ] || die "instance list failed with $HTTP_STATUS: $HTTP_BODY"
	local instances=$HTTP_BODY
	local count=0
	local id status type cpu memory disk orb_id
	while IFS=$'\t' read -r id status type cpu memory disk orb_id; do
		[ -n "$id" ] || continue
		check_instance "$id" "$status" "$type" "$cpu" "$memory" "$disk" "$orb_id"
		count=$((count + 1))
	done < <(
		jq -r '
      .data[]
      | select((.metadata.amp_orb_id // "") != "")
      | [.id, .status, (.type // "default"), (.resources.cpu // 0), (.resources.memory // 0), (.resources.disk // 0), .metadata.amp_orb_id]
      | @tsv
    ' <<<"$instances"
	)
	log "checked $count instance(s)"
}

main "$@"
