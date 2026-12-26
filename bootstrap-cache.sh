#!/bin/sh
# Relocate cache and runtime directories from the container's operating-system
# layer onto the mounted persistent disk and leave symlinks behind.
#
# Runs inside the orb before `amp orb bootstrap` starts on every spawn, and
# from the baked image entrypoint on every boot. Agent37 persists the whole disk
# across restarts, resizes, and host moves, but an instance update resets the
# operating-system layer outside mount_path, so the boot and spawn runs restore
# the symlinks after an update.
#
# Usage: bootstrap-cache.sh MOUNT_PATH [PATH...]
#
# Relative paths are relative to $HOME; absolute paths such as /tmp and /nix
# use passwordless sudo when their parent directory is not writable. Merge
# missing files into the mounted copy, except for /tmp which starts empty.
# Leave existing symlinks alone.

set -u

mount=${1:-}
[ -n "$mount" ] || exit 0
shift

if [ -z "${HOME:-}" ]; then
	printf 'cache relocation skipped: HOME is not set\n' >&2
	exit 0
fi

if [ ! -d "$mount" ]; then
	printf 'cache relocation skipped: mount path %s does not exist\n' "$mount" >&2
	exit 0
fi

root=$mount/.orb-cache
if ! mkdir -p "$root"; then
	printf 'cache relocation skipped: cannot create %s\n' "$root" >&2
	exit 0
fi

# The boot entrypoint and the spawn hook can run this at the same time.
if command -v flock >/dev/null 2>&1; then
	exec 9>"$root/.lock" || exit 0
	if ! flock -w 60 9; then
		printf 'cache relocation skipped: lock timeout\n' >&2
		exit 0
	fi
fi

privileged_run() {
	if [ "$needs_sudo" = 0 ]; then
		"$@"
	elif command -v sudo >/dev/null 2>&1; then
		sudo -n "$@"
	else
		return 1
	fi
}

is_mount_point() {
	if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$1"; then
		return 0
	fi
	mp_dev=$(stat -c %d "$1" 2>/dev/null) || return 1
	mp_parent_dev=$(stat -c %d "$2" 2>/dev/null) || return 1
	[ "$mp_dev" != "$mp_parent_dev" ]
}

remove_copy() {
	if [ "$needs_sudo" = 1 ]; then
		privileged_run rm -rf "$1"
		return
	fi
	# Go modules can contain read-only directories. Do not chmod files, which
	# may share an inode with the mounted copy or an installed package.
	find "$1" -type d ! -writable -exec chmod u+w {} + 2>/dev/null
	rm -rf "$1"
}

remove_trash_bg() {
	if [ "$needs_sudo" = 1 ]; then
		if command -v sudo >/dev/null 2>&1; then
			nohup sudo -n rm -rf "$1" </dev/null >/dev/null 2>&1 &
		fi
	else
		(
			trap '' HUP
			remove_copy "$1"
		) </dev/null >/dev/null 2>&1 &
	fi
}

link_cache_dir() {
	path=$1
	case "$path" in
	'' | . | .. | ./* | ../* | */./* | */../* | */. | */.. | */ | *//*)
		printf 'cache relocation skipped: invalid path %s\n' "$path" >&2
		return 0
		;;
	esac
	case "$path" in
	/*) src=$path ;;
	*) src=$HOME/$path ;;
	esac
	parent=$(dirname "$src")
	needs_sudo=0
	if [ "${path#/}" != "$path" ] && [ ! -w "$parent" ] && [ "$(id -u)" -ne 0 ]; then
		needs_sudo=1
	fi
	dest=$root/${path#/}
	if [ "$path" = .agent37 ]; then
		dest=$mount/.agent37
	fi
	[ ! -L "$src" ] || return 0
	resolved=$(readlink -m "$src" 2>/dev/null) || return 0
	# A parent directory may already be linked into the mount, for example when
	# both .cache and .cache/go-build are configured.
	case "$resolved" in
	"$root" | "$root"/* | "$mount/.agent37" | "$mount/.agent37"/*)
		return 0
		;;
	esac
	if [ -d "$src" ] && is_mount_point "$src" "$parent"; then
		printf 'cache relocation skipped for %s: %s is a mount point\n' "$path" "$src" >&2
		return 0
	fi

	if [ ! -d "$parent" ] && ! privileged_run mkdir -p "$parent"; then
		printf 'cache relocation skipped for %s: cannot create %s\n' "$path" "$parent" >&2
		return 0
	fi

	if [ -L "$dest" ] || ! mkdir -p "$dest"; then
		printf 'cache relocation skipped for %s: cannot create %s\n' "$path" "$dest" >&2
		return 0
	fi

	if [ -d "$src" ]; then
		# Build the merged tree privately. Hard links keep mounted files intact
		# without copying their data. Keep the old tree until the link succeeds.
		stage=$(mktemp -d "$root/.copy.XXXXXXXX") || return 0
		if [ "$path" = /tmp ]; then
			mkdir -m 1777 "$stage/new" || {
				rmdir "$stage"
				return 0
			}
		elif ! privileged_run cp -al "$dest" "$stage/new" ||
			! privileged_run cp -an "$src/." "$stage/new/"; then
			remove_copy "$stage"
			printf 'cache relocation skipped for %s: cannot copy %s to %s\n' "$path" "$src" "$dest" >&2
			return 0
		fi
		trash=$src.orb-cache-old.$$
		if ! privileged_run mv -T "$src" "$trash" 2>/dev/null; then
			remove_copy "$stage"
			printf 'cache relocation skipped for %s: cannot move %s\n' "$path" "$src" >&2
			return 0
		fi
		if ! privileged_run mv -T "$dest" "$stage/old" ||
			! privileged_run mv -T "$stage/new" "$dest" ||
			! privileged_run ln -sT "$dest" "$src"; then
			privileged_run mv -T "$trash" "$src" || return 0
			if [ -d "$stage/old" ]; then
				if [ -d "$dest" ]; then
					privileged_run mv -T "$dest" "$stage/new" || return 0
				fi
				privileged_run mv -T "$stage/old" "$dest" || return 0
			fi
			remove_copy "$stage"
			printf 'cache relocation skipped for %s: cannot link %s\n' "$path" "$src" >&2
			return 0
		fi
		remove_trash_bg "$stage"
		remove_trash_bg "$trash"
	elif [ -e "$src" ]; then
		printf 'cache relocation skipped for %s: %s is not a directory\n' "$path" "$src" >&2
		return 0
	elif ! privileged_run ln -sT "$dest" "$src"; then
		printf 'cache relocation failed for %s\n' "$path" >&2
		return 0
	fi
	if [ "$path" = /tmp ]; then
		chmod 1777 "$dest" 2>/dev/null || true
	fi
	printf 'cache relocated: %s -> %s\n' "$src" "$dest"
}

for path in "$@"; do
	link_cache_dir "$path"
done
