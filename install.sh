#!/usr/bin/env bash
# Install, upgrade, or uninstall the Agent37 orb provider.
#
# Usage:
#   ./install.sh [install] [options]
#   ./install.sh upgrade  (alias for install)
#   ./install.sh uninstall [options]
#
# Run ./install.sh --help for the full option list.

set -euo pipefail

# The installer also runs straight from `curl ... | bash`, where this file arrives on
# stdin (BASH_SOURCE is unset) and there is no checkout next to it; the provider files
# then come from the same branch.
SCRIPT_DIR=''
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
	SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fi

REPO_URL=${AGENT37_ORB_REPO:-https://github.com/XYenon/agent37-orb-provider}
REF=${AGENT37_ORB_REF:-main}
SOURCE_URL=${AGENT37_ORB_SOURCE_URL:-$REPO_URL/archive/refs/heads/$REF.tar.gz}
API_BASE=${AGENT37_API_BASE:-https://api.agent37.com}
API_BASE=${API_BASE%/}
AMP_INSTALL_URL='https://ampcode.com/install.sh'
OFFICIAL_IMAGE_REF=${AGENT37_OFFICIAL_IMAGE_REF:-us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest}
ARCH_IMAGE_REF=${AGENT37_ARCH_IMAGE_REF:-ghcr.io/xyenon/arch-orb:latest}

SERVICE=agent37-orb-provider.service
DISK_SERVICE=agent37-orb-provider-disk-grow.service
DISK_TIMER=agent37-orb-provider-disk-grow.timer
CLEANUP_SERVICE=agent37-orb-provider-cleanup.service
CLEANUP_TIMER=agent37-orb-provider-cleanup.timer
UNITS=("$SERVICE" "$DISK_SERVICE" "$DISK_TIMER" "$CLEANUP_SERVICE" "$CLEANUP_TIMER")
SCRIPTS=(common.sh dispatch.sh disk-grow.sh cleanup.sh)
ENV_EXAMPLE=''

USER_NAME=${USER:-$(id -un)}
HOME_DIR=${HOME:?HOME is not set}
TMP_STATE_DIR=${TMPDIR:-/tmp}/agent37-amp-orbs
# disk-grow.sh used this before it shared default_state_dir; uninstall still removes it.
TMP_DISK_STATE_DIR=${TMPDIR:-/tmp}/agent37-orb-provider

action=install
token=''
api_key=''
image=''
template=''
region=''
type=''
resources=''
resources_json='null'
write_template=1
# Set only when the user supplies a value (flag or prompt); the installer
# leaves values they did not choose out of config.json.
region_given=0
type_given=0
resources_given=0
disk_grow=1
disk_grow_given=0
archive_cleanup=1
archive_cleanup_given=0
cleanup_mode=''
m2m_client_id=''
m2m_client_secret=${AMP_M2M_CLIENT_SECRET:-}
unset AMP_M2M_CLIENT_SECRET
config_updated=0
update_images=1
update_images_given=0
created_template=''
install_amp=1
install_amp_given=0
non_interactive=0
assume_yes=0
keep_linger=0
keep_config=0
config_option_seen=0
linger_owned=0
TMP_DIR=''
HTTP_STATUS=''
HTTP_HEADERS=''
HTTP_BODY=''
HTTP_ERROR=''
PRIMARY_TEMPLATE_BODY=''
REGISTRY_ACCEPT='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
RESOLVED_DIGEST=''

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

cleanup() {
	[ -z "$TMP_DIR" ] || rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ensure_tmp_dir() {
	[ -n "$TMP_DIR" ] || TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agent37-orb-install.XXXXXX")
}

usage() {
	cat <<'EOF'
Usage:
  ./install.sh [install] [options]   Install, or upgrade an existing installation
  ./install.sh upgrade [options]     Alias for install
  ./install.sh uninstall [options]   Stop and remove the installation

Install options:
  --token TOKEN          Amp self-hosted orb provider token (aop_live_...)
  --api-key KEY          Agent37 workspace API key (sk_live_...)
  --image IMAGE          Amp orb image: official or arch (default: official)
  --region REGION        Agent37 region (default: us)
  --type TYPE            Default instance type: default, performance, or vm
  --resources SHAPE      Default CPU:MEMORY:DISK, e.g. 4:8:5
  --disk-grow            Grow orb disks automatically (default)
  --no-disk-grow         Do not grow orb disks automatically
  --cleanup              Reclaim archived sandboxes automatically (default)
  --no-cleanup           Do not reclaim archived sandboxes automatically
  --cleanup-mode MODE    Personal or workspace authentication (personal/workspace)
  --m2m-client-id ID     Workspace M2M client ID; set AMP_M2M_CLIENT_SECRET in the environment
  --update-images        Update amp-orb and amp-orb-arch templates to the latest digest (default)
  --no-update-images     Do not update Agent37 template images
  --no-install-amp       Do not install the Amp CLI when it is missing (default: install)
  --non-interactive      Do not prompt; fail if required values are missing

Uninstall options:
  -y, --yes              Do not ask for confirmation
  --keep-config          Keep config.json and env
  --keep-linger          Leave loginctl linger enabled

Examples:
  ./install.sh install
  ./install.sh install --token aop_live_... --api-key sk_live_... --non-interactive
  ./install.sh uninstall --yes
EOF
}

if [ $# -gt 0 ]; then
	case "$1" in
	install | upgrade)
		shift
		;;
	uninstall)
		action=uninstall
		shift
		;;
	-h | --help | help)
		usage
		exit 0
		;;
	--*) ;;
	*)
		die "unknown command: $1"
		;;
	esac
fi

# --api-key lands in api_key; the value is kept as given.
parse_config_option() {
	local name=${1#--}
	[ -n "$2" ] || die "--$name requires a nonempty value"
	if [ "$name" = cleanup-mode ] && [ "$2" != personal ] && [ "$2" != workspace ]; then
		die '--cleanup-mode must be personal or workspace'
	fi
	printf -v "${name//-/_}" '%s' "$2"
	case "$name" in
	region | type | resources) printf -v "${name}_given" 1 ;;
	esac
	config_option_seen=1
}

while [ $# -gt 0 ]; do
	case "$1" in
	--token | --api-key | --image | --region | --type | --resources | --cleanup-mode | --m2m-client-id)
		[ $# -ge 2 ] && [[ "$2" != --* ]] || die "$1 requires a value"
		parse_config_option "$1" "$2"
		shift 2
		;;
	--token=* | --api-key=* | --image=* | --region=* | --type=* | --resources=* | --cleanup-mode=* | --m2m-client-id=*)
		parse_config_option "${1%%=*}" "${1#*=}"
		shift
		;;
	--disk-grow | --no-disk-grow)
		disk_grow=1
		if [ "$1" = --no-disk-grow ]; then disk_grow=0; fi
		disk_grow_given=1
		config_option_seen=1
		shift
		;;
	--cleanup | --no-cleanup)
		archive_cleanup=1
		if [ "$1" = --no-cleanup ]; then archive_cleanup=0; fi
		archive_cleanup_given=1
		config_option_seen=1
		shift
		;;
	--update-images | --no-update-images)
		update_images=1
		if [ "$1" = --no-update-images ]; then update_images=0; fi
		update_images_given=1
		shift
		;;
	--no-install-amp)
		install_amp=0
		install_amp_given=1
		shift
		;;
	--non-interactive)
		non_interactive=1
		shift
		;;
	-y | --yes)
		assume_yes=1
		shift
		;;
	--keep-config)
		keep_config=1
		shift
		;;
	--keep-linger)
		keep_linger=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		die "unknown option: $1"
		;;
	esac
done

if [ "$action" = uninstall ]; then
	if [ "$config_option_seen" = 1 ] || [ "$install_amp_given" = 1 ] || [ "$update_images_given" = 1 ]; then
		die "uninstall does not accept install options"
	fi
else
	if [ "$assume_yes" = 1 ] || [ "$keep_config" = 1 ] || [ "$keep_linger" = 1 ]; then
		die "--yes, --keep-config, and --keep-linger are only valid with uninstall"
	fi
fi

resolve_paths() {
	local systemd_env='' config='' data='' runtime=''
	if command -v systemctl >/dev/null 2>&1; then
		systemd_env=$(systemctl --user show-environment 2>/dev/null || true)
	fi
	if [ -n "$systemd_env" ]; then
		config=$(sed -n 's/^XDG_CONFIG_HOME=//p' <<<"$systemd_env" | head -n 1)
		data=$(sed -n 's/^XDG_DATA_HOME=//p' <<<"$systemd_env" | head -n 1)
		runtime=$(sed -n 's/^XDG_RUNTIME_DIR=//p' <<<"$systemd_env" | head -n 1)
		XDG_CONFIG_HOME=$config
		XDG_DATA_HOME=$data
		XDG_RUNTIME_DIR=$runtime
	fi
	XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME_DIR/.config}
	XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME_DIR/.local/share}
	XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
	CONFIG_DIR=$XDG_CONFIG_HOME/agent37-orb-provider
	DATA_DIR=$XDG_DATA_HOME/agent37-orb-provider
	UNIT_DIR=$XDG_CONFIG_HOME/systemd/user
	CONFIG_FILE=$CONFIG_DIR/config.json
	ENV_FILE=$CONFIG_DIR/env
	STATE_FILE=$DATA_DIR/install-state
	RUNTIME_DIR=$XDG_RUNTIME_DIR/agent37-orb-provider
}

# Prompts read the terminal, so they also work when the script arrives on stdin.
has_terminal() {
	(exec </dev/tty) 2>/dev/null
}

fetch_source_files() {
	command -v curl >/dev/null 2>&1 || die "curl is required to download the provider files"
	command -v tar >/dev/null 2>&1 || die "tar is required to unpack the provider files"
	mkdir -p "$TMP_DIR/src"
	log "downloading the provider files from $SOURCE_URL"
	curl -fsSL "$SOURCE_URL" -o "$TMP_DIR/source.tar.gz" || die "cannot download $SOURCE_URL"
	tar -xzf "$TMP_DIR/source.tar.gz" -C "$TMP_DIR/src" --strip-components=1 ||
		die "cannot unpack the provider files"
	rm -f "$TMP_DIR/source.tar.gz"
	SCRIPT_DIR=$TMP_DIR/src
}

check_source_files() {
	local file
	if [ -z "$SCRIPT_DIR" ] || [ ! -f "$SCRIPT_DIR/env.example" ]; then
		fetch_source_files
	fi
	ENV_EXAMPLE=$SCRIPT_DIR/env.example
	for file in "${SCRIPTS[@]}" "${UNITS[@]}" env.example; do
		[ -f "$SCRIPT_DIR/$file" ] || die "missing $file next to install.sh"
	done
}

install_amp_cli() {
	if [ "$install_amp" = 1 ] && [ "$non_interactive" = 0 ] && has_terminal; then
		prompt_yes_no "Amp CLI was not found. Install it now? (y/n)" "Y" install_amp || true
	fi
	[ "$install_amp" = 1 ] || die "the Amp CLI was not found; install it at $HOME_DIR/.local/bin/amp first"
	log "installing the Amp CLI from $AMP_INSTALL_URL"
	if ! curl -fsSL "$AMP_INSTALL_URL" | bash; then
		die "could not install the Amp CLI; install it at $HOME_DIR/.local/bin/amp first"
	fi
	if [ ! -x "$HOME_DIR/.local/bin/amp" ]; then
		die "the Amp CLI installer did not create $HOME_DIR/.local/bin/amp"
	fi
	log "Amp CLI installed at $HOME_DIR/.local/bin/amp"
}

check_install_dependencies() {
	local cmd path
	command -v systemctl >/dev/null 2>&1 || die "systemctl is required"
	systemctl --user show-environment >/dev/null 2>&1 || die "systemd user manager is not available"
	for cmd in curl jq flock; do
		type -P "$cmd" >/dev/null || die "$cmd is required"
	done
	if [ ! -x "$HOME_DIR/.local/bin/amp" ]; then
		if path=$(type -P amp); then
			warn "amp is at $path, but the units expect $HOME_DIR/.local/bin/amp; symlink it or edit the units"
		else
			install_amp_cli
		fi
	fi
	if ! command -v loginctl >/dev/null 2>&1; then
		warn "loginctl is not available; linger will not be enabled or disabled"
	fi
}

prompt_secret() {
	local label=$1 var=$2 value=''
	while [ -z "$value" ]; do
		printf '%s [input hidden]: ' "$label" >&2
		IFS= read -r -s value </dev/tty || die "aborted"
		printf '\n' >&2
		[ -n "$value" ] || printf 'Value cannot be empty.\n' >&2
	done
	printf -v "$var" '%s' "$value"
}

prompt_value() {
	local label=$1 default=$2 var=$3 value=''
	if [ -n "$default" ]; then
		printf '%s [%s]: ' "$label" "$default" >&2
	else
		printf '%s: ' "$label" >&2
	fi
	IFS= read -r value </dev/tty || die "aborted"
	if [ -n "$value" ]; then
		printf -v "$var" '%s' "$value"
		return 0
	fi
	printf -v "$var" '%s' "$default"
	return 1
}

# Returns 0 when the user typed an answer, 1 when they accepted the default.
prompt_yes_no() {
	local label=$1 default=$2 var=$3 answer='' typed=0
	while :; do
		printf '%s [%s]: ' "$label" "$default" >&2
		IFS= read -r answer </dev/tty || die "aborted"
		if [ -n "$answer" ]; then
			typed=1
		else
			answer=$default
		fi
		case "$answer" in
		y | Y | yes | YES)
			printf -v "$var" 1
			;;
		n | N | no | NO)
			printf -v "$var" 0
			;;
		*)
			printf 'Please answer y or n.\n' >&2
			typed=0
			continue
			;;
		esac
		if [ "$typed" = 1 ]; then
			return 0
		fi
		return 1
	done
}

require_no_whitespace() { # <label> <value>
	case "$2" in
	*[[:space:]]*) die "the $1 must not contain whitespace" ;;
	esac
}

validate_instance_config() {
	case "$template" in
	*[!A-Za-z0-9._-]*) die "template contains invalid characters: $template" ;;
	esac
	case "$region" in
	*[!A-Za-z0-9-]*) die "region contains invalid characters: $region" ;;
	esac
	case "$image" in
	official | arch) ;;
	*) die "image must be official or arch: $image" ;;
	esac
	case "$type" in
	'' | default | performance | vm) ;;
	*) die "type must be default, performance, or vm: $type" ;;
	esac
	if [ "$resources_given" = 1 ]; then
		resources_json=$(jq -cn --arg value "$resources" '
			($value | split(":")) as $parts
			| if ($parts | length) == 3
				and all($parts[]; test("^[0-9]+$") and (tonumber >= 1))
			then {
				cpu: ($parts[0] | tonumber),
				memory: ($parts[1] | tonumber),
				disk: ($parts[2] | tonumber)
			}
			else error("resources must be CPU:MEMORY:DISK with positive integers")
			end
		' 2>/dev/null) || die "resources must be CPU:MEMORY:DISK with positive integers, e.g. 4:8:5"
	fi
}

urlencode() { jq -rn --arg value "$1" '$value | @uri'; }

template_error_detail() {
	local detail
	detail=$(jq -r '
		if (.error | type) == "object" then
			([.error.code, .error.message] | map(select(. != null)) | join(": "))
		elif (.error | type) == "string" then .error
		else empty end
	' <<<"$HTTP_BODY" 2>/dev/null || true)
	if [ -n "$detail" ]; then
		printf '%s' "$detail"
	elif [ -n "$HTTP_ERROR" ]; then
		printf '%s' "$HTTP_ERROR"
	else
		printf '%s' "$HTTP_BODY"
	fi
}

http_request() {
	local url=$1 out=$TMP_DIR/http.out hdr=$TMP_DIR/http.hdr err=$TMP_DIR/http.err
	shift
	: >"$hdr"
	: >"$out"
	: >"$err"
	HTTP_STATUS=$(curl -sS -D "$hdr" -o "$out" -w '%{http_code}' --connect-timeout 5 "$@" "$url" 2>"$err") ||
		HTTP_STATUS=000
	HTTP_HEADERS=$(tr -d '\r' <"$hdr" 2>/dev/null || true)
	HTTP_BODY=$(cat "$out" 2>/dev/null || true)
	HTTP_ERROR=$(cat "$err" 2>/dev/null || true)
}

template_api() {
	local method=$1 path=$2 data=${3-} timeout=${4:-30}
	local -a args=(-X "$method" -H "Authorization: Bearer $api_key" --max-time "$timeout")
	if [ -n "$data" ]; then
		args+=(-H 'Content-Type: application/json' --data "$data")
	fi
	http_request "$API_BASE$path" "${args[@]}"
}

has_sleep_entrypoint() {
	jq -e '.entrypoint == ["sleep","infinity"]' >/dev/null 2>&1 <<<"${1-$HTTP_BODY}"
}

create_template() {
	local ref=$OFFICIAL_IMAGE_REF body
	if [ "$image" = arch ]; then ref=$ARCH_IMAGE_REF; fi
	body=$(jq -cn --arg name "$template" --arg ref "$ref" --arg image "$image" \
		'{name: $name, image_ref: $ref} + (if $image == "official" then {entrypoint: ["sleep", "infinity"]} else {} end)')
	log "registering Agent37 template \"$template\" from $ref (this can take a few minutes)"
	template_api POST '/v1/templates' "$body" 300
	case "$HTTP_STATUS" in
	2[0-9][0-9])
		created_template=$template
		log "registered Agent37 template \"$template\""
		;;
	*) die "could not register Agent37 template \"$template\" (HTTP $HTTP_STATUS): $(template_error_detail)" ;;
	esac
}

image_ref_without_tag() {
	local ref=${1%%@*}
	if [[ "${ref##*/}" == *:* ]]; then printf '%s' "${ref%:*}"; else printf '%s' "$ref"; fi
}

image_ref_digest() {
	[[ "$1" == *@sha256:* ]] && printf '%s' "${1##*@}" || true
}

http_header_value() {
	awk -F: -v target="$2" '/^HTTP\//{v=""} tolower($1)==target{sub(/^[^:]*:[ \t]*/,""); sub(/[ \t]+$/,""); v=$0} END{if(v!="") print v}' <<<"$1"
}

resolve_remote_digest() {
	local ref=$1 input=${1%%@*} registry rest repo tag url challenge realm service scope token digest
	local -a args=(-L --max-time 30 -H "Accept: $REGISTRY_ACCEPT") token_args=(-L --max-time 30 -G -H 'Accept: application/json')
	RESOLVED_DIGEST=''
	[[ "$input" == */* ]] || die "invalid image reference: $ref"
	registry=${input%%/*}
	rest=${input#*/}
	if [[ "${rest##*/}" == *:* ]]; then
		repo=${rest%:*}
		tag=${rest##*:}
	else
		repo=$rest
		tag=latest
	fi
	url="https://${registry}/v2/${repo}/manifests/$(urlencode "$tag")"
	http_request "$url" "${args[@]}"
	if [ "$HTTP_STATUS" = 401 ]; then
		challenge=$(http_header_value "$HTTP_HEADERS" www-authenticate)
		if [[ "$challenge" =~ ^[Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+ ]]; then
			realm=$(sed -nE 's/.*[[:space:],]realm="([^"]*)".*/\1/p' <<<"$challenge" | head -n 1)
		fi
		if [ -z "${realm:-}" ]; then
			warn "could not obtain anonymous registry token for $ref; skipping image update"
			return 1
		fi
		service=$(sed -nE 's/.*[[:space:],]service="([^"]*)".*/\1/p' <<<"$challenge" | head -n 1)
		scope=$(sed -nE 's/.*[[:space:],]scope="([^"]*)".*/\1/p' <<<"$challenge" | head -n 1)
		[ -z "$service" ] || token_args+=(--data-urlencode "service=$service")
		[ -z "$scope" ] || token_args+=(--data-urlencode "scope=$scope")
		http_request "$realm" "${token_args[@]}"
		case "$HTTP_STATUS" in
		2[0-9][0-9]) ;;
		401 | 403)
			warn "could not obtain anonymous registry token for $ref; skipping image update"
			return 1
			;;
		*) die "could not fetch registry token from $realm (HTTP $HTTP_STATUS): ${HTTP_ERROR:-$HTTP_STATUS}" ;;
		esac
		token=$(jq -r '.token // .access_token // empty' <<<"$HTTP_BODY" 2>/dev/null || true)
		if [ -z "$token" ]; then
			warn "could not obtain anonymous registry token for $ref; skipping image update"
			return 1
		fi
		http_request "$url" "${args[@]}" -H "Authorization: Bearer $token"
	fi
	case "$HTTP_STATUS" in
	2[0-9][0-9]) ;;
	401 | 403)
		warn "registry denied anonymous access to $ref (HTTP $HTTP_STATUS); skipping image update"
		return 1
		;;
	*) die "could not resolve remote digest for $ref (HTTP $HTTP_STATUS): ${HTTP_ERROR:-$HTTP_STATUS}" ;;
	esac
	digest=$(http_header_value "$HTTP_HEADERS" docker-content-digest)
	[[ "$digest" =~ ^sha256:[0-9a-fA-F]{64}$ ]] || die "registry returned invalid digest for $ref: ${digest:-<empty>}"
	RESOLVED_DIGEST=${digest,,}
}

update_template_image() {
	local name=$1 target_ref=$2 path="/v1/templates/$1" template_body current_ref target_base new_ref digest body
	local needs_image=0 needs_entrypoint=0
	if [ "$name" = "$created_template" ]; then
		log "Agent37 template \"$name\" was just created; skipping redundant image update"
		return 0
	fi
	if [ "$name" = "$template" ] && [ -n "$PRIMARY_TEMPLATE_BODY" ]; then
		template_body=$PRIMARY_TEMPLATE_BODY
	else
		template_api GET "$path"
		case "$HTTP_STATUS" in
		2[0-9][0-9]) template_body=$HTTP_BODY ;;
		404)
			log "Agent37 template \"$name\" is not registered; skipping image update"
			return 0
			;;
		*) die "could not check Agent37 template \"$name\" (HTTP $HTTP_STATUS): $(template_error_detail)" ;;
		esac
	fi
	current_ref=$(jq -r '.image_ref // empty' <<<"$template_body" 2>/dev/null || true)
	target_base=$(image_ref_without_tag "$target_ref")
	digest=$(image_ref_digest "$target_ref")
	if [ -n "$digest" ]; then
		new_ref=$target_ref
	else
		resolve_remote_digest "$target_ref" || return 0
		digest=$RESOLVED_DIGEST
		new_ref="${target_base}@${digest}"
	fi
	if [ "$(image_ref_without_tag "$current_ref")" != "$target_base" ] || [ "$(image_ref_digest "$current_ref")" != "$digest" ]; then
		needs_image=1
	fi
	if [ "$name" = amp-orb ] && ! has_sleep_entrypoint "$template_body"; then
		needs_entrypoint=1
	fi
	if [ "$needs_image" = 0 ] && [ "$needs_entrypoint" = 0 ]; then
		log "Agent37 template \"$name\" is already up to date ($new_ref)"
		return 0
	fi
	body=$(jq -cn --arg ref "$new_ref" --arg name "$name" --argjson img "$needs_image" --argjson ent "$needs_entrypoint" '
		(if $img == 1 then {image_ref: $ref} else {} end)
		+ (if $ent == 1 or ($name == "amp-orb" and $img == 1) then {entrypoint: ["sleep", "infinity"]} else {} end)
	')
	if [ "$needs_image" = 1 ]; then
		log "updating Agent37 template \"$name\" to $new_ref (this can take a few minutes)"
	else
		log "updating Agent37 template \"$name\" entrypoint to sleep infinity"
	fi
	template_api PATCH "$path" "$body" 300
	case "$HTTP_STATUS" in
	2[0-9][0-9]) log "updated Agent37 template \"$name\"" ;;
	*) die "could not update Agent37 template \"$name\" (HTTP $HTTP_STATUS): $(template_error_detail)" ;;
	esac
}

update_template_images() {
	update_template_image amp-orb "$OFFICIAL_IMAGE_REF"
	update_template_image amp-orb-arch "$ARCH_IMAGE_REF"
}

# Follow EnvironmentFile quoting and continuations without evaluating values.
env_value_present() {
	[ -r "$ENV_FILE" ] || return 1
	awk -v name="$1" '
		!state {
			sub(/^[ \t\r]+/, "")
			if ($0 ~ /^[#;]/) state = "comment"
			else {
				eq = index($0, "=")
				if (!eq) next
				key = substr($0, 1, eq - 1)
				sub(/[ \t\r]+$/, "", key)
				$0 = substr($0, eq + 1)
				state = "leading"
				nonempty = 0
			}
		}
		{
			line = $0 "\n"
			for (i = 1; i <= length(line); i++) {
				c = substr(line, i, 1)
				if (state == "comment") {
					if (c == "\\") i++
					else if (c == "\n") state = ""
				} else if (state == "quoted") {
					if (c == quote) state = "leading"
					else if (quote == "\"" && c == "\\") {
						if (substr(line, ++i, 1) != "\n") nonempty = 1
					} else nonempty = 1
				} else if (c == "\n") {
					if (key == name) found = nonempty
					state = ""
				} else if (state == "leading" && (c == "\047" || c == "\"")) {
					quote = c
					state = "quoted"
				} else if (c == "\\") {
					state = "value"
					if (substr(line, ++i, 1) != "\n") nonempty = 1
				} else if (c !~ /[ \t\r]/) {
					state = "value"
					nonempty = 1
				}
			}
		}
		END { exit !found }
	' "$ENV_FILE"
}

load_existing_config() {
	local interactive=$1
	local -a saved
	mapfile -t saved < <(jq -r '[.agent37_api_key, .template, .region, .type,
		(.resources | if . == null then null else tojson end), .disk_grow.enabled,
		.cleanup.enabled, .cleanup.mode, .cleanup.m2m_client_id]
		| .[] | if . == null then "" else . end' "$CONFIG_FILE")
	[ "${#saved[@]}" = 9 ] || die "cannot read configuration from $CONFIG_FILE"
	api_key=${api_key:-${saved[0]}}
	if [ -z "$image" ]; then
		template=${saved[1]}
		if [ "$interactive" = 0 ]; then write_template=0; fi
		case "$template" in
		amp-orb-arch) image=arch ;;
		?*) image=official ;;
		esac
	fi
	region=${region:-${saved[2]}}
	type=${type:-${saved[3]}}
	resources=${resources:-${saved[4]}}
	disk_configured=${saved[5]}
	cleanup_configured=${saved[6]}
	if [ "$archive_cleanup_given" = 0 ] && [ "$cleanup_configured" = false ]; then archive_cleanup=0; fi
	saved_cleanup_mode=${saved[7]}
	cleanup_mode=${cleanup_mode:-$saved_cleanup_mode}
	m2m_client_id=${m2m_client_id:-${saved[8]}}
}

check_template() {
	local path problem=''
	PRIMARY_TEMPLATE_BODY=''
	path="/v1/templates/$(urlencode "$template")"
	template_api GET "$path"
	case "$HTTP_STATUS" in
	2[0-9][0-9]) ;;
	404) problem=missing ;;
	*) die "could not check Agent37 template \"$template\" (HTTP $HTTP_STATUS): $(template_error_detail)" ;;
	esac
	if [ -z "$problem" ] && [ "$image" = official ] && ! has_sleep_entrypoint; then
		problem=entrypoint
	fi
	if [ -z "$problem" ]; then
		PRIMARY_TEMPLATE_BODY=$HTTP_BODY
		if [ "$image" = official ]; then
			log "Agent37 template \"$template\" is registered with entrypoint sleep infinity"
		else
			log "Agent37 template \"$template\" is registered"
		fi
		return 0
	fi
	if [ "$problem" = missing ]; then
		create_template
	else
		log "patching Agent37 template \"$template\" entrypoint to sleep infinity"
		template_api PATCH "$path" '{"entrypoint":["sleep","infinity"]}' 30
		case "$HTTP_STATUS" in
		2[0-9][0-9]) log "patched Agent37 template \"$template\"" ;;
		*) die "could not patch Agent37 template \"$template\" (HTTP $HTTP_STATUS): $(template_error_detail)" ;;
		esac
		template_api GET "$path"
		case "$HTTP_STATUS" in
		2[0-9][0-9]) ;;
		*) die "Agent37 template \"$template\" was patched, but its entrypoint still looks wrong" ;;
		esac
		has_sleep_entrypoint ||
			die "Agent37 template \"$template\" was patched, but its entrypoint still looks wrong"
		PRIMARY_TEMPLATE_BODY=$HTTP_BODY
		log "Agent37 template \"$template\" entrypoint is now sleep infinity"
	fi
}

gather_cleanup_config() {
	local interactive=$1 saved_cleanup_mode=$2 m2m_supplied=$3 amp_cli accounts
	while [ "$interactive" = 1 ] && [ -z "$cleanup_mode" ]; do
		prompt_value "Amp provider mode (personal/workspace)" "" cleanup_mode || true
		case "$cleanup_mode" in
		personal | workspace) ;;
		*)
			printf 'Please enter personal or workspace.\n' >&2
			cleanup_mode=''
			;;
		esac
	done
	if [ "$m2m_supplied" = 1 ] && [ "$cleanup_mode" != workspace ]; then
		die 'M2M credentials require --cleanup-mode workspace'
	fi
	if [ "$cleanup_mode" = workspace ]; then
		local missing_secret=0
		if [ -z "$m2m_client_secret" ] && { [ ! -f "$CONFIG_FILE" ] || ! env_value_present AMP_M2M_CLIENT_SECRET; }; then
			missing_secret=1
		fi
		if [ "$interactive" = 1 ] && { [ -z "$m2m_client_id" ] || [ "$missing_secret" = 1 ]; }; then
			log 'Use an Amp workspace M2M client with the amp.api:threads.meta:read scope.'
			while [ -z "$m2m_client_id" ]; do
				prompt_value 'Amp M2M client ID' '' m2m_client_id || printf 'Value cannot be empty.\n' >&2
			done
			if [ "$missing_secret" = 1 ]; then
				prompt_secret 'Amp M2M client secret' m2m_client_secret
			fi
		fi
		if [ -z "$m2m_client_id" ] || { [ "$missing_secret" = 1 ] && [ -z "$m2m_client_secret" ]; }; then
			die 'workspace cleanup requires --m2m-client-id and AMP_M2M_CLIENT_SECRET'
		fi
		require_no_whitespace 'Amp M2M client ID' "$m2m_client_id"
		return
	fi
	[ "$cleanup_mode" = personal ] && [ "$saved_cleanup_mode" != personal ] || return 0
	amp_cli=$HOME_DIR/.local/bin/amp
	if [ ! -x "$amp_cli" ]; then
		amp_cli=$(type -P amp) || die 'the Amp CLI was not found'
	fi
	local amp_base=https://ampcode.com
	if [ -f "$CONFIG_FILE" ]; then
		amp_base=$(jq -r '.cleanup.amp_base // "https://ampcode.com"' "$CONFIG_FILE") ||
			die "cannot read the Amp origin from $CONFIG_FILE"
	fi
	local -a amp_account=(env -u AMP_API_KEY "XDG_CONFIG_HOME=$XDG_CONFIG_HOME" "XDG_DATA_HOME=$XDG_DATA_HOME"
		"AMP_URL=${amp_base%/}" "$amp_cli")
	local -a search=("${amp_account[@]}" threads search 'author:me' --limit 1 --json)
	accounts=$("${amp_account[@]}" account list --json </dev/null) || die 'cannot check saved Amp accounts'
	jq -e '(.accounts | type) == "array"' <<<"$accounts" >/dev/null || die 'invalid Amp account list'
	if ! jq -e '.accounts | length > 0' <<<"$accounts" >/dev/null ||
		! "${search[@]}" </dev/null >/dev/null 2>&1; then
		[ "$interactive" = 1 ] || die 'run amp login as the provider user before installing with --cleanup-mode personal'
		log 'Sign in to the Amp account that owns the personal provider.'
		"${amp_account[@]}" login </dev/tty >/dev/tty 2>&1 || die 'Amp login failed'
		"${search[@]}" </dev/null >/dev/null ||
			die 'the Amp account could not search threads after login'
	fi
}

gather_config() {
	local interactive=$1 existing=$2 missing='' disk_configured='' cleanup_configured='' saved_cleanup_mode=''
	local cleanup_auth_given=0 m2m_supplied=0
	if [ -n "$m2m_client_id$m2m_client_secret" ]; then m2m_supplied=1; fi
	if [ -n "$cleanup_mode" ] || [ "$m2m_supplied" = 1 ]; then cleanup_auth_given=1; fi
	if [ "$existing" = 1 ]; then load_existing_config "$interactive"; fi
	if [ -z "$token" ] && { [ "$existing" = 0 ] || ! env_value_present AMP_ORB_PROVIDER_TOKEN; }; then
		if [ "$interactive" = 1 ]; then
			prompt_secret "Amp provider token (aop_live_...)" token
		else
			missing="$missing Amp provider token"
		fi
	fi
	if [ -z "$api_key" ]; then
		if [ "$interactive" = 1 ]; then
			prompt_secret "Agent37 API key (sk_live_...)" api_key
		else
			missing="$missing Agent37 API key"
		fi
	fi
	if [ -n "$missing" ]; then
		die "missing required configuration:$missing; pass --token/--api-key or run interactively"
	fi
	gather_instance_config "$interactive" "$existing" "$disk_configured"
	if [ -n "$token" ]; then require_no_whitespace 'Amp provider token' "$token"; fi
	require_no_whitespace 'Agent37 API key' "$api_key"
	validate_instance_config
	if [ "$interactive" = 1 ] && [ "$archive_cleanup_given" = 0 ] && [ -z "$cleanup_configured" ]; then
		prompt_yes_no 'Reclaim archived sandboxes automatically? (y/n)' Y archive_cleanup || true
		archive_cleanup_given=1
	fi
	if [ "$archive_cleanup" = 0 ]; then
		[ "$cleanup_auth_given" = 0 ] || die 'cleanup must be enabled to configure its authentication'
	elif [ "$interactive" = 1 ] || [ "$archive_cleanup_given" = 1 ] || [ "$cleanup_auth_given" = 1 ]; then
		gather_cleanup_config "$interactive" "$saved_cleanup_mode" "$m2m_supplied"
		return
	fi
	cleanup_mode=''
}

gather_instance_config() {
	local interactive=$1 save_defaults=$2 disk_configured=$3
	if [ -z "$template" ]; then
		if [ -z "$image" ] && [ "$interactive" = 1 ]; then
			prompt_value "Amp orb image (official/arch)" "official" image || true
		fi
		image=${image:-official}
		case "$image" in
		arch) template=amp-orb-arch ;;
		*) template=amp-orb ;;
		esac
	fi
	if [ -z "$region" ] && [ "$region_given" = 0 ]; then
		if [ "$interactive" = 1 ]; then
			if prompt_value "Agent37 region" "us" region || [ "$save_defaults" = 1 ]; then
				region_given=1
			fi
		else
			region=us
		fi
	fi
	if [ -z "$type" ] && [ "$type_given" = 0 ] && [ "$interactive" = 1 ]; then
		if prompt_value "Default instance type (default/performance/vm)" "default" type || [ "$save_defaults" = 1 ]; then
			type_given=1
		fi
	fi
	if [ -z "$resources" ] && [ "$resources_given" = 0 ] && [ "$interactive" = 1 ]; then
		if prompt_value "Default resources CPU:MEMORY:DISK (e.g. 4:8:5)" "2:4:2" resources || [ "$save_defaults" = 1 ]; then
			resources_given=1
		fi
	fi
	if [ "$disk_grow_given" = 0 ] && [ -z "$disk_configured" ] && [ "$interactive" = 1 ]; then
		if prompt_yes_no "Grow orb disks automatically? (y/n)" "Y" disk_grow || [ "$save_defaults" = 1 ]; then
			disk_grow_given=1
		fi
	fi
}

write_env() {
	local upgrading=$1 tmp=$TMP_DIR/env
	if [ "$upgrading" = 1 ] && [ -z "$token" ] &&
		{ [ "$cleanup_mode" != workspace ] || [ -z "$m2m_client_secret" ]; }; then
		return 0
	fi
	if [ "$upgrading" = 1 ] && [ -f "$ENV_FILE" ]; then
		cat "$ENV_FILE" >"$tmp"
		if [ -n "$(tail -c 1 "$ENV_FILE")" ]; then printf '\n' >>"$tmp"; fi
		if [ -n "$token" ]; then printf 'AMP_ORB_PROVIDER_TOKEN=%s\n' "$token" >>"$tmp"; fi
	else
		awk -v token="$token" '
			/^AMP_ORB_PROVIDER_TOKEN=/ { print "AMP_ORB_PROVIDER_TOKEN=" token; next }
			{ print }
		' "$ENV_EXAMPLE" >"$tmp"
		grep -Fqx "AMP_ORB_PROVIDER_TOKEN=$token" "$tmp" ||
			die "env.example has no AMP_ORB_PROVIDER_TOKEN line"
	fi
	if [ "$cleanup_mode" = workspace ] && [ -n "$m2m_client_secret" ]; then
		# Escape double-quoted systemd EnvironmentFile values.
		local quoted_secret=${m2m_client_secret//\\/\\\\}
		quoted_secret=${quoted_secret//\"/\\\"}
		quoted_secret=${quoted_secret//\$/\\\$}
		quoted_secret=${quoted_secret//\`/\\\`}
		printf 'AMP_M2M_CLIENT_SECRET="%s"\n' "$quoted_secret" >>"$tmp"
	fi
	install -d -m 700 "$CONFIG_DIR"
	install -m 600 "$tmp" "$ENV_FILE"
	config_updated=1
	rm -f "$tmp"
}

write_config() {
	local tmp=$TMP_DIR/config.json
	# Write only the values the user supplied and let the services fill defaults.
	jq -s \
		--arg api_key "$api_key" \
		--arg template "$template" \
		--argjson write_template "$write_template" \
		--arg region "$region" \
		--arg type "$type" \
		--argjson resources "$resources_json" \
		--argjson region_given "$region_given" \
		--argjson type_given "$type_given" \
		--argjson resources_given "$resources_given" \
		--argjson disk_grow "$disk_grow" \
		--argjson archive_cleanup "$archive_cleanup" \
		--argjson archive_cleanup_given "$archive_cleanup_given" \
		--arg cleanup_mode "$cleanup_mode" \
		--arg m2m_client_id "$m2m_client_id" \
		--argjson disk_grow_given "$disk_grow_given" '
			(.[0] // {}) as $existing
			| ($existing + {agent37_api_key: $api_key}
			   + (if $write_template == 1 then {template: $template} else {} end)
			   + (if $region_given == 1 then {region: $region} else {} end)
			   + (if $type_given == 1 then {type: $type} else {} end)
			   + (if $resources_given == 1 then {resources: $resources} else {} end))
			* (if $disk_grow_given == 1 then {disk_grow: {enabled: ($disk_grow == 1)}} else {} end)
			* (if $archive_cleanup_given == 1 then {cleanup: {enabled: ($archive_cleanup == 1)}} else {} end)
			* (if $cleanup_mode == "workspace" then {cleanup: {mode: $cleanup_mode, m2m_client_id: $m2m_client_id}}
			   elif $cleanup_mode == "personal" then {cleanup: {mode: $cleanup_mode}} else {} end)
		' "$@" </dev/null >"$tmp" ||
		die "cannot build config.json"
	if [ "$#" = 0 ] || ! cmp -s <(jq -cS . "$CONFIG_FILE") <(jq -cS . "$tmp"); then
		install -d -m 700 "$CONFIG_DIR"
		install -m 600 "$tmp" "$CONFIG_FILE"
		config_updated=1
	fi
	rm -f "$tmp"
}

install_files() {
	local file
	install -d -m 755 "$DATA_DIR"
	for file in "${SCRIPTS[@]}"; do
		install -m 755 "$SCRIPT_DIR/$file" "$DATA_DIR/$file"
	done
	mkdir -p "$UNIT_DIR"
	for file in "${UNITS[@]}"; do
		install -m 644 "$SCRIPT_DIR/$file" "$UNIT_DIR/$file"
	done
}

linger_enabled() {
	[ "$(loginctl show-user "$USER_NAME" -p Linger --value 2>/dev/null || true)" = yes ]
}

# The timer is enabled only when config.json leaves disk autogrow on, so
# --no-disk-grow does not leave a timer that runs every minute just to exit.
disk_grow_enabled() {
	local value
	value=$(jq -r '.disk_grow.enabled | if . == null then true else . end' "$CONFIG_FILE" 2>/dev/null) ||
		return 1
	[ "$value" != false ]
}

ensure_linger() {
	if ! command -v loginctl >/dev/null 2>&1; then
		warn "loginctl is not available; linger was not enabled"
		linger_owned=0
		return 0
	fi
	if linger_enabled; then
		log "linger is already enabled for $USER_NAME"
		linger_owned=0
		return 0
	fi
	if loginctl enable-linger "$USER_NAME" >/dev/null 2>&1; then
		log "enabled linger for $USER_NAME"
		linger_owned=1
	else
		warn "could not enable linger for $USER_NAME; the provider will stop when you log out"
		linger_owned=0
	fi
}

write_state() {
	local owned=$1
	printf '# Managed by install.sh; removed by uninstall.\nlinger_enabled_by_installer=%s\n' "$owned" >"$STATE_FILE"
	chmod 644 "$STATE_FILE"
}

read_state_linger() {
	if [ -r "$STATE_FILE" ]; then
		sed -n 's/^linger_enabled_by_installer=//p' "$STATE_FILE" | head -n 1
	fi
}

configure_cleanup_timer() {
	local disabled
	disabled=$(jq -r '.cleanup.enabled == false' "$CONFIG_FILE")
	if [ "$disabled" = true ]; then
		systemctl --user disable --now "$CLEANUP_TIMER"
		systemctl --user stop "$CLEANUP_SERVICE"
		log 'archived sandbox cleanup is disabled'
	else
		systemctl --user enable --now "$CLEANUP_TIMER"
	fi
}

sync_units() {
	local mode=$1
	systemctl --user daemon-reload
	if [ "$mode" = enable ]; then
		systemctl --user enable --now "$SERVICE"
	else
		systemctl --user try-restart "$SERVICE" 2>/dev/null || warn "could not restart $SERVICE"
	fi
	configure_cleanup_timer
	if disk_grow_enabled; then
		if [ "$mode" = enable ]; then
			systemctl --user enable --now "$DISK_TIMER"
		else
			systemctl --user enable "$DISK_TIMER" 2>/dev/null || warn "could not enable $DISK_TIMER"
			systemctl --user restart "$DISK_TIMER" 2>/dev/null || warn "could not restart $DISK_TIMER"
		fi
	elif [ "$mode" = enable ]; then
		systemctl --user disable --now "$DISK_TIMER" 2>/dev/null || true
	else
		systemctl --user disable --now "$DISK_TIMER" 2>/dev/null || warn "could not disable $DISK_TIMER"
	fi
	if [ "$mode" = enable ] && ! systemctl --user is-active --quiet "$SERVICE"; then
		warn "the provider service is not active; check: systemctl --user status $SERVICE"
	fi
}

do_install() {
	local existing=0 provider_unit_before=0 interactive=0
	ensure_tmp_dir
	check_source_files
	check_install_dependencies
	resolve_paths
	if [ -f "$CONFIG_FILE" ]; then existing=1; fi
	if [ -f "$UNIT_DIR/$SERVICE" ]; then provider_unit_before=1; fi
	if [ "$non_interactive" = 0 ] && has_terminal; then interactive=1; fi
	gather_config "$interactive" "$existing"
	check_template
	if [ "$update_images" = 1 ]; then
		update_template_images
	fi
	if [ "$existing" = 1 ]; then
		log "existing installation found; updating files"
	else
		log "installing Agent37 orb provider"
	fi
	write_env "$existing"
	if [ "$existing" = 0 ]; then
		write_config
	elif [ "$interactive" = 1 ] || [ "$config_option_seen" = 1 ]; then
		write_config "$CONFIG_FILE"
	fi
	install_files
	if [ "$existing" = 0 ] || [ ! -f "$STATE_FILE" ]; then
		local linger_owned=0
		if [ "$existing" = 0 ] || [ "$provider_unit_before" = 0 ]; then
			ensure_linger
		fi
		write_state "$linger_owned"
	fi
	if [ "$provider_unit_before" = 0 ]; then
		sync_units enable
	else
		sync_units restart
	fi
	log "scripts installed in $DATA_DIR"
	log "configuration in $CONFIG_DIR"
	if [ "$existing" = 1 ]; then
		if [ "$config_updated" = 1 ]; then
			log "saved configuration changes"
		else
			log "configuration left unchanged"
		fi
	else
		log "Agent37 template \"$template\" is ready"
	fi
	log "check: systemctl --user status $SERVICE"
}

do_uninstall() {
	local any=0 answer='' linger=0 unit
	resolve_paths
	if [ -d "$CONFIG_DIR" ] ||
		[ -e "$DATA_DIR" ] || [ -e "$RUNTIME_DIR" ] ||
		[ -e "$TMP_STATE_DIR" ] || [ -e "$TMP_DISK_STATE_DIR" ] ||
		[ -e "$UNIT_DIR/default.target.wants/$SERVICE" ] ||
		[ -e "$UNIT_DIR/timers.target.wants/$DISK_TIMER" ] ||
		[ -e "$UNIT_DIR/timers.target.wants/$CLEANUP_TIMER" ]; then
		any=1
	fi
	for unit in "${UNITS[@]}"; do
		if [ -e "$UNIT_DIR/$unit" ]; then
			any=1
		fi
	done
	if [ "$any" = 0 ]; then
		log "Agent37 orb provider is not installed; nothing to remove"
		return 0
	fi
	if [ "$assume_yes" = 0 ]; then
		if [ ! -t 0 ]; then
			die "refusing to uninstall without --yes when stdin is not a TTY"
		fi
		printf 'This will stop the provider and remove its units, scripts, configuration, and runtime files.\n' >&2
		printf 'Continue? [y/N] ' >&2
		IFS= read -r answer || die "aborted"
		case "$answer" in
		y | Y | yes | YES) ;;
		*)
			log "aborted"
			return 0
			;;
		esac
	fi
	linger=$(read_state_linger)
	[ "$linger" = 1 ] || linger=0
	if command -v systemctl >/dev/null 2>&1; then
		systemctl --user disable --now "$SERVICE" "$DISK_TIMER" "$CLEANUP_TIMER" 2>/dev/null || true
		systemctl --user stop "$DISK_SERVICE" "$CLEANUP_SERVICE" 2>/dev/null || true
		systemctl --user reset-failed "${UNITS[@]}" 2>/dev/null || true
	else
		warn "systemctl is not available; skipping service shutdown"
	fi
	for unit in "${UNITS[@]}"; do rm -f "$UNIT_DIR/$unit"; done
	rm -f "$UNIT_DIR/default.target.wants/$SERVICE" \
		"$UNIT_DIR/timers.target.wants/$DISK_TIMER" "$UNIT_DIR/timers.target.wants/$CLEANUP_TIMER"
	if command -v systemctl >/dev/null 2>&1; then
		systemctl --user daemon-reload 2>/dev/null || warn "could not reload the systemd user manager"
	fi
	rmdir "$UNIT_DIR/default.target.wants" "$UNIT_DIR/timers.target.wants" 2>/dev/null || true
	rmdir "$UNIT_DIR" 2>/dev/null || true
	rmdir "$(dirname "$UNIT_DIR")" 2>/dev/null || true
	rm -f "$STATE_FILE"
	for file in "${SCRIPTS[@]}"; do
		rm -f "$DATA_DIR/$file"
	done
	if [ "$keep_config" = 0 ]; then
		rm -f "$CONFIG_FILE" "$ENV_FILE"
	fi
	rm -rf "$RUNTIME_DIR" "$TMP_STATE_DIR" "$TMP_DISK_STATE_DIR"
	if [ -d "$DATA_DIR" ]; then
		rmdir "$DATA_DIR" 2>/dev/null || warn "left $DATA_DIR because it contains other files"
	fi
	if [ "$keep_config" = 0 ] && [ -d "$CONFIG_DIR" ]; then
		rmdir "$CONFIG_DIR" 2>/dev/null || warn "left $CONFIG_DIR because it contains other files"
	fi
	if [ "$linger" = 1 ] && [ "$keep_linger" = 0 ]; then
		if command -v loginctl >/dev/null 2>&1; then
			if loginctl disable-linger "$USER_NAME" >/dev/null 2>&1; then
				log "disabled linger for $USER_NAME"
			else
				warn "could not disable linger for $USER_NAME"
			fi
		else
			warn "loginctl is not available; linger was left enabled"
		fi
	elif [ "$linger" = 1 ]; then
		log "linger left enabled for $USER_NAME"
	else
		log "linger left unchanged"
	fi
	if [ "$keep_config" = 1 ]; then
		log "configuration kept in $CONFIG_DIR"
	elif [ -d "$CONFIG_DIR" ]; then
		log "configuration files removed; other files remain in $CONFIG_DIR"
	else
		log "configuration removed"
	fi
	log "local installation files removed"
	log "the Amp provider record and Agent37 instances are not deleted; remove them separately if needed"
}

case "$action" in
install) do_install ;;
uninstall) do_uninstall ;;
esac
