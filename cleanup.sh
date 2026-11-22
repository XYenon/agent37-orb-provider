#!/usr/bin/env bash
# Reclaim stopped Agent37 orbs after their Amp threads have been archived.
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"
CONFIG_FILE=${XDG_CONFIG_HOME:-$HOME/.config}/agent37-orb-provider/config.json
AMP_TOKEN=''

log_prefix() { printf 'cleanup'; }

load_config() {
	CONFIG=$(jq -c . "$CONFIG_FILE") || die 'cannot load config.json'
	CFG_API_KEY=$(jq -r '.agent37_api_key // empty' <<<"$CONFIG")
	CFG_API_BASE=$(jq -r '.api_base // "https://api.agent37.com"' <<<"$CONFIG")
	CFG_API_BASE=${CFG_API_BASE%/}
	CFG_API_TIMEOUT_SECONDS=$(jq -r '.api_timeout_seconds // 120' <<<"$CONFIG")
	CFG_LOCK_WAIT_SECONDS=$(jq -r '.lock_wait_seconds // 60' <<<"$CONFIG")
	CFG_STATE_DIR=$(jq -r '.state_dir // empty' <<<"$CONFIG")
	CFG_STATE_DIR=${CFG_STATE_DIR:-$(default_state_dir)}
	MODE=$(jq -r '.cleanup.mode // "personal"' <<<"$CONFIG")
	M2M_CLIENT_ID=$(jq -r '.cleanup.m2m_client_id // empty' <<<"$CONFIG")
	DRY_RUN=$(jq -r '.cleanup.dry_run // false' <<<"$CONFIG")
	RETENTION_DAYS=$(jq -r '.cleanup.retention_days // 7' <<<"$CONFIG")
	AMP_BASE=$(jq -r '.cleanup.amp_base // "https://ampcode.com"' <<<"$CONFIG")
	AMP_BASE=${AMP_BASE%/}
	require_integer 'cleanup.retention_days' "$RETENTION_DAYS" 1 36500
	require_integer 'api_timeout_seconds' "$CFG_API_TIMEOUT_SECONDS" 1 600
	require_integer 'lock_wait_seconds' "$CFG_LOCK_WAIT_SECONDS" 1 600
}

get_workspace_token() {
	local secret=$1 token_url response
	[ -n "$M2M_CLIENT_ID" ] && [ -n "$secret" ] || die 'configure cleanup.m2m_client_id and AMP_M2M_CLIENT_SECRET for workspace cleanup'
	token_url=$(jq -r '.cleanup.m2m_token_url // "https://auth.ampcode.com/oauth2/token"' <<<"$CONFIG")
	response=$(printf '%s' "$secret" | curl -q -fsS --max-time "$CFG_API_TIMEOUT_SECONDS" "$token_url" \
		--data 'grant_type=client_credentials' --data-urlencode "client_id=$M2M_CLIENT_ID" \
		--data-urlencode 'client_secret@-' --data-urlencode 'scope=amp.api:threads.meta:read') || die 'cannot get workspace M2M token'
	AMP_TOKEN=$(jq -er '.access_token | select(type == "string" and test("^[A-Za-z0-9._~+/-]+=*$"))' <<<"$response") || die 'invalid workspace M2M token response'
}

search_personal_thread() {
	local thread_id=$1 archived=$2 limit
	limit=$(http_timeout) || return 1
	timeout -k 0.1s "$limit" env -u AMP_API_KEY "AMP_URL=$AMP_BASE" \
		"$AMP_CLI" threads search "id:$thread_id archived:$archived author:me" --limit 2 --json
}

# Outputs the update time only for a positive, exact archive match.
archived_updated_at() {
	local thread_id=$1 phase=$2 result active
	case "$MODE" in
	workspace)
		http_request GET "$AMP_BASE/api/v2/threads/$thread_id/metadata" "Authorization: Bearer $AMP_TOKEN"
		if [ "$HTTP_STATUS" != 200 ]; then
			log "$thread_id: Amp metadata returned $HTTP_STATUS" >&2
			case "$HTTP_STATUS" in
			401 | 403) return 2 ;;
			*) return 1 ;;
			esac
		fi
		result=$HTTP_BODY
		;;
	personal)
		result=$(search_personal_thread "$thread_id" true) || return 1
		if [ "$phase" = delete ]; then
			active=$(search_personal_thread "$thread_id" false) || return 1
			jq -es 'length == 1 and .[0] == []' <<<"$active" >/dev/null || return 1
		fi
		;;
	esac
	jq -ers --arg id "$thread_id" --arg mode "$MODE" '
		select(length == 1) | .[0]
		| if $mode == "personal" then select(type == "array" and length == 1) | .[0] else . end
		| select(.id == $id and ($mode == "personal" or .archived == true))
		| .updatedAt | select(type == "string" and length > 0)
	' <<<"$result" || return 1
}

instance_is_inactive() {
	local id=$1 orb=$2 status
	api GET "/v1/instances/$id"
	[ "$HTTP_STATUS" != 404 ] || return 1
	if [ "$HTTP_STATUS" != 200 ] || ! status=$(jq -ers --arg id "$id" --arg orb "$orb" '
		select(length == 1) | .[0]
		| select(.id == $id and .metadata.amp_orb_id == $orb)
		| .status // "unknown"
	' <<<"$HTTP_BODY"); then
		log "$orb $id: skipped, instance lookup or Orb ID check failed ($HTTP_STATUS)"
		return 1
	fi
	case "$status" in
	stopped | sleeping) ;;
	*)
		log "$orb $id: skipped, instance is $status"
		return 1
		;;
	esac
}

# Observation is read-only. Only the final recheck and delete hold the Orb lock.
check_candidate() (
	local id=$1 orb=$2 phase=$3 updated updated_epoch due now lock_deadline=''
	[[ "$id" =~ ^[a-z0-9]{10}$ ]] || exit 0
	[[ "$orb" =~ ^amp-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || exit 0
	if [ "$phase" = observe ]; then
		instance_is_inactive "$id" "$orb" || exit 0
	else
		mkdir -p -- "$CFG_STATE_DIR" || die 'cannot create lock directory'
		lock_deadline=$(orb_lock_deadline) || die 'cannot read cleanup lock clock'
		try_orb_lock "$orb" || {
			[ "$?" = 1 ] || die 'cannot open Orb lock'
			log "$orb $id: skipped, Orb lock busy"
			exit 0
		}
	fi
	updated=$(archived_updated_at "T-${orb#amp-}" "$phase") || {
		if [ "$?" = 2 ]; then die 'workspace M2M authentication or scope rejected'; fi
		log "$orb $id: skipped, archive status not confirmed"
		exit 0
	}
	if ! [[ "$updated" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$ ]] ||
		! updated_epoch=$(date -u -d "$updated" +%s.%N 2>/dev/null); then
		log "$orb $id: skipped, invalid thread update timestamp"
		exit 0
	fi
	due=$((${updated_epoch%.*} + RETENTION_DAYS * 86400))
	now=$(date +%s.%N)
	if (( ${now%.*} < due || (${now%.*} == due && 10#${now#*.} < 10#${updated_epoch#*.}) )); then
		log "$orb $id: eligible on $(date -u -d "@$due.${updated_epoch#*.}" +%FT%T.%NZ)"
		exit 0
	fi
	if [ "$phase" = observe ]; then
		printf '%s\t%s\t%s\n' "$updated_epoch" "$id" "$orb" >>"$TMP_DIR/due"
		exit 0
	fi
	# Agent37 can wake instances without taking the provider lock.
	instance_is_inactive "$id" "$orb" || exit 0
	if [ "$DRY_RUN" = true ]; then
		log "$orb $id: dry run, would delete instance"
		exit 0
	fi
	api DELETE "/v1/instances/$id"
	case "$HTTP_STATUS" in
	2*) log "$orb $id: delete accepted ($HTTP_STATUS)" ;;
	404) log "$orb $id: instance already gone" ;;
	400 | 401 | 403 | 405 | 409 | 422 | 429) log "$orb $id: delete rejected ($HTTP_STATUS)" ;;
	*) log "$orb $id: delete outcome unknown ($HTTP_STATUS)" ;;
	esac
)

main() {
	local id orb count instances m2m_secret=${AMP_M2M_CLIENT_SECRET:-}
	unset AMP_M2M_CLIENT_SECRET
	load_config
	[ -n "$CFG_API_KEY" ] || die 'agent37_api_key is missing'
	if jq -e '.cleanup.enabled == false' <<<"$CONFIG" >/dev/null; then return; fi
	if [ "$MODE" = workspace ]; then
		get_workspace_token "$m2m_secret"
	else
		AMP_CLI=$HOME/.local/bin/amp
		if [ ! -x "$AMP_CLI" ]; then
			AMP_CLI=$(command -v amp) || die 'Amp CLI is required for personal cleanup'
		fi
	fi
	api GET /v1/instances
	[ "$HTTP_STATUS" = 200 ] || die "Agent37 instance list failed ($HTTP_STATUS)"
	instances=$(instance_list_json) || die 'invalid Agent37 instance list'
	jq -r '
		.data | map(select(.status != "deleted" and (.metadata.amp_orb_id | type) == "string"))
		| group_by(.metadata.amp_orb_id)[] | . as $group
		| .[] | [.id, .metadata.amp_orb_id, ($group | length)] | @tsv
	' <<<"$instances" >"$TMP_DIR/instances" || die 'invalid Agent37 instance list'
	: >"$TMP_DIR/due"
	while IFS=$'\t' read -r id orb count; do
		if [ "$count" != 1 ]; then
			log "$orb $id: skipped, multiple instances share the Orb ID"
		else
			check_candidate "$id" "$orb" observe
		fi
	done <"$TMP_DIR/instances"
	LC_ALL=C sort -n -k1,1 "$TMP_DIR/due" >"$TMP_DIR/sorted"
	while IFS=$'\t' read -r _ id orb; do
		check_candidate "$id" "$orb" delete
	done <"$TMP_DIR/sorted"
}

main "$@"
