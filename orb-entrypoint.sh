#!/bin/sh
# Entrypoint baked into Agent37 orb images built by agent37-orb-provider.
#
# Restores cache symlinks on the mounted disk, runs the boot hooks in
# ~/.agent37/hooks in the background, and keeps the container alive. The hooks
# directory is kept on the mounted disk so user hooks survive an instance update.

set -u

CACHE_ROOT=${AGENT37_ORB_CACHE_ROOT:-/usr/local/lib/agent37-orb-cache}
HOME=${HOME:-/home/user}
mount=${ORB_MOUNT_PATH:-/home/user/workspace}

log() {
	printf '%s [agent37-orb] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

# Migrate hook state under the same lock and rollback rules as caches.
cache_dirs=${ORB_CACHE_DIRS:-}
if [ -r "$mount/.orb-cache/cache_dirs" ]; then
	cache_dirs=$(cat "$mount/.orb-cache/cache_dirs")
fi
set --
if [ -z "${AGENT37_HOOKS_DIR:-}" ]; then
	set -- .agent37
fi
while IFS= read -r path; do
	if [ -n "$path" ]; then
		set -- "$@" "$path"
	fi
done <<EOF
$cache_dirs
EOF
if [ -d "$mount" ] && [ -f "$CACHE_ROOT/bootstrap-cache.sh" ]; then
	sh "$CACHE_ROOT/bootstrap-cache.sh" "$mount" "$@" || true
fi

hooks_dir=${AGENT37_HOOKS_DIR:-$HOME/.agent37/hooks}
mkdir -p "$hooks_dir" 2>/dev/null || true
for hook in post-image-update.sh post-restart.sh; do
	if [ ! -f "$hooks_dir/$hook" ] && [ -f "$CACHE_ROOT/hooks/$hook" ]; then
		cp "$CACHE_ROOT/hooks/$hook" "$hooks_dir/$hook" 2>/dev/null || true
		chmod 755 "$hooks_dir/$hook" 2>/dev/null || true
	fi
done

run_hooks() {
	image_ref=${AGENT37_RUNTIME_IMAGE_REF:-}
	last_ref_file=$hooks_dir/.last-image-ref
	if [ -n "$image_ref" ] && [ -f "$hooks_dir/post-image-update.sh" ] &&
		[ "$(cat "$last_ref_file" 2>/dev/null || true)" != "$image_ref" ]; then
		log "Running post-image-update hook."
		if timeout 900 bash "$hooks_dir/post-image-update.sh"; then
			printf '%s\n' "$image_ref" >"$last_ref_file" 2>/dev/null || true
		else
			log "post-image-update hook failed; it will run again on the next boot."
		fi
	fi
	if [ -f "$hooks_dir/post-restart.sh" ]; then
		log "Running post-restart hook."
		timeout 300 bash "$hooks_dir/post-restart.sh" || log "post-restart hook failed."
	fi
}

run_hooks &
sleep infinity &
sleep_pid=$!
trap 'kill "$sleep_pid" 2>/dev/null; exit 0' TERM INT
wait "$sleep_pid"
