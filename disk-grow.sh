#!/usr/bin/env bash
# Grow Agent37 orb disks when their persistent workspace is nearly full.
#
# Run by agent37-orb-provider-disk-grow.service/timer. It lists the provider's
# Agent37 instances, execs `df -P -k` on each instance's mount path, and calls
# the resize API with min(current + step, shape max) when the threshold is
# reached.
#
# An instance belongs to this provider only when it carries the
# metadata.amp_orb_id that dispatch.sh sets on create. Instances made any other
# way (dashboard, another tool, a hand-written request) are never exec'd or
# resized, even when they use a monitored template.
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
CFG_TEMPLATE=''
CFG_ORB_TYPE_MAP='null'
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
  "template": "amp-orb",
  "orb_type_map": null,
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
		.template,
		(.orb_type_map | tojson),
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
	IFS=$'\x1f' read -r CFG_API_KEY CFG_API_BASE CFG_EXEC_BASE CFG_TEMPLATE CFG_ORB_TYPE_MAP \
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

load_templates() {
	jq -nr --arg default "$CFG_TEMPLATE" --argjson map "$CFG_ORB_TYPE_MAP" '
    ([ $default ] + (if ($map | type) == "object" then ($map | to_entries | map(.value.template // $default)) else [] end))
    | unique
    | .[]
  '
}

poll_running() {
	local id=$1 attempt=1 status
	while [ "$attempt" -le 60 ]; do
		api GET "/v1/instances/$id"
		if [ "$HTTP_STATUS" = 200 ]; then
			status=$(jq -r '.status // "unknown"' <<<"$HTTP_BODY" 2>/dev/null || printf 'unknown\n')
		else
			status=unknown
		fi
		case "$status" in
		running) return 0 ;;
		failed)
			log "instance $id failed after resize"
			return 1
			;;
		esac
		sleep 2
		attempt=$((attempt + 1))
	done
	log "instance $id did not return to running after resize"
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
		poll_running "$id" || true
		;;
	*)
		log "resize failed with $HTTP_STATUS: $HTTP_BODY"
		return 1
		;;
	esac
}

check_instance() (
	local id=$1 status=$2 type=$3 cpu=$4 memory=$5 disk=$6 orb=$7 max line used avail capacity used_percent min_free_kb
	local check_name lock_deadline mount
	check_name="disk-grow-df-$id-$(date +%s)"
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
	lock_deadline=$(orb_lock_deadline) || die 'cannot read disk grow lock clock'
	try_orb_lock "$orb" || {
		[ "$?" = 1 ] || return 1
		log "skip $id: Orb lock busy"
		return 0
	}
	# Exec can wake a sleeping instance. Recheck under the Orb lock before df.
	api GET "/v1/instances/$id"
	if [ "$HTTP_STATUS" != 200 ] || ! jq -e --arg orb "$orb" --argjson disk "$disk" '
		.status == "running" and .metadata.amp_orb_id == $orb and .resources.disk == $disk
	' <<<"$HTTP_BODY" >/dev/null; then
		log "skip $id: instance changed before disk check"
		return 0
	fi
	mount=$(jq -r '.mount_path // empty' <<<"$HTTP_BODY")
	if [[ $mount != /* || $mount == / ]]; then
		log "skip $id: instance has no usable mount_path"
		return 0
	fi
	if ! retry_exec "$id" "df -P -k $(shell_quote "$mount") | tail -n 1" "$check_name"; then
		log "skip $id: cannot read $mount usage"
		return 0
	fi
	# stdout keeps whatever trailing newlines `df` produced, and CRLF or blank lines can
	# appear too, so take the last line that holds anything but spaces.
	line=$(jq -r '.stdout // ""
		| split("\n")
		| map(sub("\r$"; ""))
		| map(select(test("^[[:space:]]*$") | not))
		| last // ""' <<<"$HTTP_BODY")
	# IFS is newline+tab for the instance list, so split the df line explicitly.
	IFS=' ' read -r _ _ used avail capacity _ <<<"$line" || true
	used_percent=${capacity%%%}
	case "$used:$avail:$used_percent" in
	*[!0-9:]* | :* | *::*)
		log "skip $id: cannot parse df output: $line"
		return 0
		;;
	esac
	min_free_kb=$((CFG_DISK_GROW_MIN_FREE_GB * 1024 * 1024))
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

	local templates
	templates=$(load_templates) || die "cannot read template or orb_type_map from $CONFIG_FILE"
	if [ -z "$templates" ]; then
		die "no templates to monitor; set template or orb_type_map in $CONFIG_FILE"
	fi
	debug "monitoring templates: $(tr '\n' ' ' <<<"$templates")"

	open_lock "$CFG_STATE_DIR/disk-grow.lock"

	api GET '/v1/instances'
	[ "$HTTP_STATUS" = 200 ] || die "instance list failed with $HTTP_STATUS: $HTTP_BODY"
	local instances=$HTTP_BODY
	local count=0
	local id status template type cpu memory disk orb_id
	while IFS=$'\t' read -r id status template type cpu memory disk orb_id; do
		[ -n "$id" ] || continue
		if [ -z "$orb_id" ]; then
			debug "skip $id: no metadata.amp_orb_id, not created by this provider"
			continue
		fi
		if ! grep -qxF "$template" <<<"$templates"; then
			debug "skip $id: template $template is not monitored"
			continue
		fi
		check_instance "$id" "$status" "$type" "$cpu" "$memory" "$disk" "$orb_id"
		count=$((count + 1))
	done < <(
		jq -r --arg templates "$templates" '
      ($templates | split("\n")) as $template_list
      | .data[]
      | select(.template as $t | $template_list | index($t) != null)
      | [.id, .status, .template, (.type // "default"), (.resources.cpu // 0), (.resources.memory // 0), (.resources.disk // 0), (.metadata.amp_orb_id // "")]
      | @tsv
    ' <<<"$instances"
	)
	log "checked $count instance(s)"
}

main "$@"
