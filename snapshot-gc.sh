#!/usr/bin/env bash
# Delete expired Agent37 project snapshot templates.
#
# Run by agent37-orb-provider-snapshot-gc.service/timer. dispatch.sh saves each
# project snapshot as a workspace template named amp-snap-<hash> with the
# description "Amp snapshot <ORB_SNAPSHOT_ID>". We measure age from the last
# template update. Deleting a template ends storage charges for all revisions.
# Existing instances keep their own disks.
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

DEFAULT_CONFIG='{
  "api_base": "https://api.agent37.com",
  "state_dir": null,
  "api_timeout_seconds": 120,
  "lock_wait_seconds": 60,
  "debug": false,
  "snapshot_gc": {
    "enabled": true,
    "max_age_hours": 72
  }
}'

log_prefix() {
	printf 'snapshot-gc'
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
		(.state_dir // ""),
		.api_timeout_seconds,
		.lock_wait_seconds,
		.debug,
		.snapshot_gc.enabled,
		.snapshot_gc.max_age_hours
	] | map(tostring) | join("\u001f")' <<<"$config") || die "cannot parse configuration from $CONFIG_FILE"
	IFS=$'\x1f' read -r CFG_API_KEY CFG_API_BASE CFG_STATE_DIR \
		CFG_API_TIMEOUT_SECONDS CFG_LOCK_WAIT_SECONDS CFG_DEBUG CFG_SNAPSHOT_GC_ENABLED \
		CFG_SNAPSHOT_GC_MAX_AGE_HOURS <<<"$values"
	CFG_API_BASE=${CFG_API_BASE%/}
	if [ -z "$CFG_STATE_DIR" ]; then
		CFG_STATE_DIR=$(default_state_dir)
	fi
}

delete_snapshot_template() {
	local path=$1 attempt
	for attempt in 1 2 3; do
		api DELETE "$path"
		case "$HTTP_STATUS" in
		2* | 404) return 0 ;;
		esac
		can_retry_request "$attempt" || break
		sleep "$attempt"
	done
	log "warning: could not delete $path ($HTTP_STATUS: $HTTP_BODY)"
	return 1
}

main() {
	command -v curl >/dev/null 2>&1 || die 'curl is required'
	command -v jq >/dev/null 2>&1 || die 'jq is required'
	command -v flock >/dev/null 2>&1 || die 'flock is required'
	load_config
	case "$CFG_SNAPSHOT_GC_ENABLED" in
	true | false) ;;
	*) die 'snapshot_gc.enabled must be true or false' ;;
	esac
	if [ "$CFG_SNAPSHOT_GC_ENABLED" = false ]; then
		debug 'snapshot cleanup is disabled'
		return 0
	fi
	[ -n "$CFG_API_KEY" ] || die "agent37_api_key is missing from $CONFIG_FILE"
	require_integer 'snapshot_gc.max_age_hours' "$CFG_SNAPSHOT_GC_MAX_AGE_HOURS" 1 8760
	require_integer 'api_timeout_seconds' "$CFG_API_TIMEOUT_SECONDS" 1 600
	require_integer 'lock_wait_seconds' "$CFG_LOCK_WAIT_SECONDS" 1 600

	open_lock "$CFG_STATE_DIR/snapshot-gc.lock"

	retry_request GET '/v1/templates' '' 3 1
	local cutoff templates name path count=0 deleted=0
	cutoff=$(($(date +%s) - CFG_SNAPSHOT_GC_MAX_AGE_HOURS * 3600))
	# Apply the same ownership and age checks again under the snapshot lock.
	local filters=(--arg prefix "$SNAPSHOT_TEMPLATE_PREFIX"
		--arg description "$SNAPSHOT_DESCRIPTION_PREFIX" --argjson cutoff "$cutoff")
	# shellcheck disable=SC2016 # jq binds these variables through --arg and --argjson.
	local expired='.scope == "workspace"
		and ((.name // "") | startswith($prefix))
		and ((.description // "") | startswith($description))
		and ((.updated // .created // 0) as $updated | $updated > 0 and $updated < $cutoff)'
	templates=$(jq -r "${filters[@]}" ".data[] | select($expired) | .name" <<<"$HTTP_BODY") ||
		die "cannot parse template list: $HTTP_BODY"
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		count=$((count + 1))
		if ! lock_snapshot "$name"; then
			log "warning: could not lock snapshot template $name; skipping"
			continue
		fi
		path="/v1/templates/$(urlencode "$name")"
		api GET "$path"
		case "$HTTP_STATUS" in
		404) ;;
		2??)
			if ! jq -e "${filters[@]}" "$expired" <<<"$HTTP_BODY" >/dev/null; then
				debug "skip $name: no longer an expired snapshot template"
			elif delete_snapshot_template "$path"; then
				log "deleted expired snapshot template $name"
				deleted=$((deleted + 1))
			fi
			;;
		*)
			log "warning: could not recheck snapshot template $name ($HTTP_STATUS: $HTTP_BODY); skipping"
			;;
		esac
		unlock_snapshot
	done <<<"$templates"
	log "deleted $deleted of $count expired snapshot template(s)"
}

main "$@"
