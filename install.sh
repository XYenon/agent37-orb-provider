#!/usr/bin/env bash
# Install, upgrade, or uninstall the Agent37 orb provider.
#
# Usage:
#   ./install.sh [install] [options]
#   ./install.sh upgrade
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
UNITS=("$SERVICE" "$DISK_SERVICE" "$DISK_TIMER")
SCRIPTS=(common.sh dispatch.sh disk-grow.sh)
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
# Set only when the user supplies a value (flag or prompt); the installer
# leaves values they did not choose out of config.json.
region_given=0
type_given=0
resources_given=0
disk_grow=1
disk_grow_given=0
install_amp=1
install_amp_given=0
non_interactive=0
assume_yes=0
keep_linger=0
keep_config=0
config_option_seen=0
linger_owned=0
tmp_env=''
tmp_config=''
tmp_source=''
tmp_api_out=''
tmp_api_err=''
TEMPLATE_STATUS=''
TEMPLATE_BODY=''
TEMPLATE_ERROR=''

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

cleanup() {
	rm -f "${tmp_env:-}" "${tmp_config:-}" "${tmp_api_out:-}" "${tmp_api_err:-}"
	[ -z "$tmp_source" ] || rm -rf "$tmp_source"
}
trap cleanup EXIT

usage() {
	cat <<'EOF'
Usage:
  ./install.sh [install] [options]   Install, or upgrade an existing installation
  ./install.sh upgrade               Update files without changing configuration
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
  --no-install-amp       Do not install the Amp CLI when it is missing (default: install)
  --non-interactive      Do not prompt; fail if required values are missing

Uninstall options:
  -y, --yes              Do not ask for confirmation
  --keep-config          Keep config.json and env
  --keep-linger          Leave loginctl linger enabled

Examples:
  ./install.sh install
  ./install.sh install --token aop_live_... --api-key sk_live_... --non-interactive
  ./install.sh upgrade
  ./install.sh uninstall --yes
EOF
}

if [ $# -gt 0 ]; then
	case "$1" in
	install | upgrade | uninstall)
		action=$1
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
	printf -v "${name//-/_}" '%s' "$2"
	if [ -n "$2" ]; then
		case "$name" in
		region | type | resources) printf -v "${name}_given" 1 ;;
		esac
	fi
	config_option_seen=1
}

while [ $# -gt 0 ]; do
	case "$1" in
	--token | --api-key | --image | --region | --type | --resources)
		[ $# -ge 2 ] || die "$1 requires a value"
		parse_config_option "$1" "$2"
		shift 2
		;;
	--token=* | --api-key=* | --image=* | --region=* | --type=* | --resources=*)
		parse_config_option "${1%%=*}" "${1#*=}"
		shift
		;;
	--disk-grow)
		disk_grow=1
		disk_grow_given=1
		config_option_seen=1
		shift
		;;
	--no-disk-grow)
		disk_grow=0
		disk_grow_given=1
		config_option_seen=1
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
	if [ "$config_option_seen" = 1 ] || [ "$install_amp_given" = 1 ]; then
		die "uninstall does not accept install options"
	fi
else
	if [ "$assume_yes" = 1 ] || [ "$keep_config" = 1 ] || [ "$keep_linger" = 1 ]; then
		die "--yes, --keep-config, and --keep-linger are only valid with uninstall"
	fi
fi

if [ "$action" = upgrade ] && [ "$config_option_seen" = 1 ]; then
	die "upgrade only updates files; edit config.json and env to change configuration"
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
		XDG_CONFIG_HOME=${config:-$HOME_DIR/.config}
		XDG_DATA_HOME=${data:-$HOME_DIR/.local/share}
		XDG_RUNTIME_DIR=${runtime:-/run/user/$(id -u)}
	else
		XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME_DIR/.config}
		XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME_DIR/.local/share}
		XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
	fi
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
	tmp_source=$(mktemp -d "${TMPDIR:-/tmp}/agent37-orb-src.XXXXXX")
	log "downloading the provider files from $SOURCE_URL"
	curl -fsSL "$SOURCE_URL" -o "$tmp_source/source.tar.gz" || die "cannot download $SOURCE_URL"
	tar -xzf "$tmp_source/source.tar.gz" -C "$tmp_source" --strip-components=1 ||
		die "cannot unpack the provider files"
	rm -f "$tmp_source/source.tar.gz"
	SCRIPT_DIR=$tmp_source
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
		printf '%s [none]: ' "$label" >&2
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

validate_config() {
	[ -n "$token" ] || die "the Amp provider token is required"
	require_no_whitespace "Amp provider token" "$token"
	[ -n "$api_key" ] || die "the Agent37 API key is required"
	require_no_whitespace "Agent37 API key" "$api_key"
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
	' <<<"$TEMPLATE_BODY" 2>/dev/null || true)
	if [ -n "$detail" ]; then
		printf '%s' "$detail"
	elif [ -n "$TEMPLATE_ERROR" ]; then
		printf '%s' "$TEMPLATE_ERROR"
	else
		printf '%s' "$TEMPLATE_BODY"
	fi
}

template_api() {
	local method=$1 path=$2 data=${3-} timeout=${4:-30}
	local args
	tmp_api_out=$(mktemp "${TMPDIR:-/tmp}/agent37-orb-api.XXXXXX")
	tmp_api_err=$(mktemp "${TMPDIR:-/tmp}/agent37-orb-api-err.XXXXXX")
	args=(-sS -o "$tmp_api_out" -w '%{http_code}' -X "$method" "$API_BASE$path"
		-H "Authorization: Bearer $api_key" --connect-timeout 5 --max-time "$timeout")
	if [ -n "$data" ]; then
		args+=(-H 'Content-Type: application/json' --data "$data")
	fi
	TEMPLATE_STATUS=$(curl "${args[@]}" 2>"$tmp_api_err") || TEMPLATE_STATUS=000
	TEMPLATE_BODY=$(cat "$tmp_api_out" 2>/dev/null || true)
	TEMPLATE_ERROR=$(cat "$tmp_api_err" 2>/dev/null || true)
	rm -f "$tmp_api_out" "$tmp_api_err"
}

create_template() {
	local ref body
	case "$image" in
	arch) ref=$ARCH_IMAGE_REF ;;
	*) ref=$OFFICIAL_IMAGE_REF ;;
	esac
	if [ "$image" = official ]; then
		body=$(jq -cn --arg name "$template" --arg ref "$ref" \
			'{name: $name, image_ref: $ref, entrypoint: ["sleep", "infinity"]}')
	else
		body=$(jq -cn --arg name "$template" --arg ref "$ref" '{name: $name, image_ref: $ref}')
	fi
	log "registering Agent37 template \"$template\" from $ref (this can take a few minutes)"
	template_api POST '/v1/templates' "$body" 300
	case "$TEMPLATE_STATUS" in
	2[0-9][0-9]) log "registered Agent37 template \"$template\"" ;;
	*) die "could not register Agent37 template \"$template\" (HTTP $TEMPLATE_STATUS): $(template_error_detail)" ;;
	esac
}

patch_template_now() {
	local path
	path="/v1/templates/$(urlencode "$template")"
	log "patching Agent37 template \"$template\" entrypoint to sleep infinity"
	template_api PATCH "$path" '{"entrypoint":["sleep","infinity"]}' 30
	case "$TEMPLATE_STATUS" in
	2[0-9][0-9]) log "patched Agent37 template \"$template\"" ;;
	*) die "could not patch Agent37 template \"$template\" (HTTP $TEMPLATE_STATUS): $(template_error_detail)" ;;
	esac
}

load_existing_config() {
	api_key=$(jq -r '.agent37_api_key // ""' "$CONFIG_FILE" 2>/dev/null) ||
		die "cannot read configuration from $CONFIG_FILE"
	[ -n "$api_key" ] || die "agent37_api_key is missing from $CONFIG_FILE"
	template=$(jq -r '.template // "amp-orb"' "$CONFIG_FILE" 2>/dev/null) ||
		die "cannot read template from $CONFIG_FILE"
	case "$template" in
	amp-orb-arch) image=arch ;;
	*) image=official ;;
	esac
}

check_template() {
	local path problem=''
	path="/v1/templates/$(urlencode "$template")"
	template_api GET "$path"
	case "$TEMPLATE_STATUS" in
	2[0-9][0-9]) ;;
	404) problem=missing ;;
	*) die "could not check Agent37 template \"$template\" (HTTP $TEMPLATE_STATUS): $(template_error_detail)" ;;
	esac
	if [ -z "$problem" ] && [ "$image" = official ]; then
		if ! jq -e '.entrypoint == ["sleep","infinity"]' >/dev/null 2>&1 <<<"$TEMPLATE_BODY"; then
			problem=entrypoint
		fi
	fi
	if [ -z "$problem" ]; then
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
		patch_template_now
		template_api GET "$path"
		case "$TEMPLATE_STATUS" in
		2[0-9][0-9]) ;;
		*) die "Agent37 template \"$template\" was patched, but its entrypoint still looks wrong" ;;
		esac
		jq -e '.entrypoint == ["sleep","infinity"]' >/dev/null 2>&1 <<<"$TEMPLATE_BODY" ||
			die "Agent37 template \"$template\" was patched, but its entrypoint still looks wrong"
		log "Agent37 template \"$template\" entrypoint is now sleep infinity"
	fi
}

gather_config() {
	local missing='' interactive=0
	if [ "$non_interactive" = 0 ] && has_terminal; then
		interactive=1
	fi
	if [ -z "$token" ]; then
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
	if [ -z "$image" ]; then
		if [ "$interactive" = 1 ]; then
			prompt_value "Amp orb image (official/arch)" "official" image || true
		else
			image=official
		fi
	fi
	case "$image" in
	arch) template=amp-orb-arch ;;
	*) template=amp-orb ;;
	esac
	if [ -z "$region" ]; then
		if [ "$interactive" = 1 ]; then
			if prompt_value "Agent37 region" "us" region; then
				region_given=1
			fi
		else
			region=us
		fi
	fi
	if [ -z "$type" ] && [ "$interactive" = 1 ]; then
		if prompt_value "Default instance type (default/performance/vm)" "default" type; then
			type_given=1
		fi
	fi
	if [ -z "$resources" ] && [ "$interactive" = 1 ]; then
		if prompt_value "Default resources CPU:MEMORY:DISK (e.g. 4:8:5)" "2:4:2" resources; then
			resources_given=1
		fi
	fi
	if [ "$disk_grow_given" = 0 ] && [ "$interactive" = 1 ]; then
		if prompt_yes_no "Grow orb disks automatically? (y/n)" "Y" disk_grow; then
			disk_grow_given=1
		fi
	fi
	validate_config
}

write_env() {
	local tmp
	tmp=$(mktemp "${TMPDIR:-/tmp}/agent37-orb-env.XXXXXX")
	tmp_env=$tmp
	awk -v token="$token" '
		/^AMP_ORB_PROVIDER_TOKEN=/ { print "AMP_ORB_PROVIDER_TOKEN=" token; next }
		{ print }
	' "$ENV_EXAMPLE" >"$tmp"
	grep -Fqx "AMP_ORB_PROVIDER_TOKEN=$token" "$tmp" ||
		die "env.example has no AMP_ORB_PROVIDER_TOKEN line"
	install -d -m 700 "$CONFIG_DIR"
	install -m 600 "$tmp" "$ENV_FILE"
	rm -f "$tmp"
	tmp_env=''
}

write_config() {
	local tmp
	tmp=$(mktemp "${TMPDIR:-/tmp}/agent37-orb-config.XXXXXX")
	tmp_config=$tmp
	# Write only the values the user supplied; dispatch.sh and disk-grow.sh fill
	# every other field from their built-in defaults.
	jq -n \
		--arg api_key "$api_key" \
		--arg template "$template" \
		--arg region "$region" \
		--arg type "$type" \
		--argjson resources "$resources_json" \
		--argjson region_given "$region_given" \
		--argjson type_given "$type_given" \
		--argjson resources_given "$resources_given" \
		--argjson disk_grow "$disk_grow" \
		--argjson disk_grow_given "$disk_grow_given" '
			{agent37_api_key: $api_key, template: $template}
			+ (if $region_given == 1 then {region: $region} else {} end)
			+ (if $type_given == 1 then {type: $type} else {} end)
			+ (if $resources_given == 1 then {resources: $resources} else {} end)
			+ (if $disk_grow_given == 1 then {disk_grow: {enabled: ($disk_grow == 1)}} else {} end)
		' >"$tmp" ||
		die "cannot build config.json"
	install -d -m 700 "$CONFIG_DIR"
	install -m 600 "$tmp" "$CONFIG_FILE"
	rm -f "$tmp"
	tmp_config=''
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

units_installed() {
	local unit
	for unit in "${UNITS[@]}"; do
		[ -f "$UNIT_DIR/$unit" ] || return 1
	done
	return 0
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

enable_units() {
	systemctl --user daemon-reload
	systemctl --user enable --now "$SERVICE"
	if disk_grow_enabled; then
		systemctl --user enable --now "$DISK_TIMER"
	else
		systemctl --user disable --now "$DISK_TIMER" 2>/dev/null || true
	fi
	if ! systemctl --user is-active --quiet "$SERVICE"; then
		warn "the provider service is not active; check: systemctl --user status $SERVICE"
	fi
}

restart_units() {
	systemctl --user daemon-reload
	systemctl --user try-restart "$SERVICE" 2>/dev/null || warn "could not restart $SERVICE"
	if disk_grow_enabled; then
		systemctl --user enable "$DISK_TIMER" 2>/dev/null || warn "could not enable $DISK_TIMER"
		systemctl --user restart "$DISK_TIMER" 2>/dev/null || warn "could not restart $DISK_TIMER"
	else
		systemctl --user disable --now "$DISK_TIMER" 2>/dev/null || warn "could not disable $DISK_TIMER"
	fi
}

do_install() {
	local existing=0 units_before=0
	check_source_files
	check_install_dependencies
	resolve_paths
	if [ -f "$CONFIG_FILE" ] && [ -f "$ENV_FILE" ]; then
		existing=1
	elif [ -f "$CONFIG_FILE" ]; then
		die "$CONFIG_FILE exists but $ENV_FILE is missing; create env with AMP_ORB_PROVIDER_TOKEN"
	fi
	if [ "$action" = upgrade ] && [ "$existing" = 0 ]; then
		die "Agent37 orb provider is not installed; run ./install.sh install"
	fi
	if units_installed; then
		units_before=1
	fi
	if [ "$existing" = 1 ]; then
		if [ "$config_option_seen" = 1 ]; then
			warn "configuration options are ignored on upgrade; edit config.json and env to change configuration"
		fi
		log "existing installation found; updating files and leaving configuration unchanged"
		load_existing_config
		check_template
	else
		gather_config
		check_template
		log "installing Agent37 orb provider"
		write_env
		write_config
	fi
	install_files
	if [ "$existing" = 0 ]; then
		ensure_linger
		write_state "$linger_owned"
	elif [ ! -f "$STATE_FILE" ]; then
		if [ "$units_before" = 0 ]; then
			ensure_linger
			write_state "$linger_owned"
		else
			write_state 0
		fi
	fi
	if [ "$existing" = 0 ] || [ "$units_before" = 0 ]; then
		enable_units
	else
		restart_units
	fi
	log "scripts installed in $DATA_DIR"
	log "configuration in $CONFIG_DIR"
	if [ "$existing" = 1 ]; then
		log "configuration left unchanged"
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
		[ -e "$UNIT_DIR/timers.target.wants/$DISK_TIMER" ]; then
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
		systemctl --user disable --now "$SERVICE" "$DISK_TIMER" 2>/dev/null || true
		systemctl --user stop "$DISK_SERVICE" 2>/dev/null || true
		systemctl --user reset-failed "${UNITS[@]}" 2>/dev/null || true
	else
		warn "systemctl is not available; skipping service shutdown"
	fi
	rm -f "$UNIT_DIR/$SERVICE" "$UNIT_DIR/$DISK_SERVICE" "$UNIT_DIR/$DISK_TIMER"
	rm -f "$UNIT_DIR/default.target.wants/$SERVICE" \
		"$UNIT_DIR/timers.target.wants/$DISK_TIMER"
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
install | upgrade) do_install ;;
uninstall) do_uninstall ;;
esac
