#!/bin/sh
set -eu
umask 077

ARCHIVE="${1:-}"
[ -n "$ARCHIVE" ] || { echo 'Missing plugin backup archive path' >&2; exit 2; }
R="${MYUPDATE_RUNTIME_DIR:-/tmp/myupdate}"
mkdir -p "$R"
LIST="$R/plugin-keep-files.list"
TMP="$R/plugin-keep-files.tmp"
: > "$LIST"
: > "$TMP"

# Keep MyUpdate's own repository/token and schedule state so the plugin
# remains usable, then add only the user-selected paths. No other old
# system configuration is included in this selective archive.
for path in /etc/config/myupdate /etc/myupdate/token /etc/myupdate/last-auto-upgrade-date; do
	if [ -f "$path" ]; then printf '%s\\n' "${path#/}" >> "$TMP"; fi
done
KEEP_PATHS="$(uci -q get myupdate.main.custom_keep_paths 2>/dev/null || true)"
while IFS= read -r path; do
	[ -n "$path" ] || continue
	case "$path" in
		/*) ;;
		*) echo "Invalid custom preservation path: $path" >&2; exit 1 ;;
	esac
	case "$path" in
		/|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/tmp|/tmp/*|/rom|/rom/*|/overlay|/overlay/*)
			echo "Refusing unsafe custom preservation path: $path" >&2
			exit 1
			;;
		*'/../'*|*/..|*'/./'*|*/.|*//*|*[!A-Za-z0-9_./@+-]*)
			echo "Invalid custom preservation path: $path" >&2
			exit 1
			;;
	esac
	if [ -L "$path" ]; then
		echo "Refusing symlinked custom preservation path: $path" >&2
		exit 1
	elif [ -f "$path" ] || [ -d "$path" ]; then
		RESOLVED="$(readlink -f "$path" 2>/dev/null || true)"
		[ "$RESOLVED" = "$path" ] || { echo "Refusing non-canonical custom preservation path: $path" >&2; exit 1; }
		printf '%s\n' "${path#/}" >> "$TMP"
	elif [ -e "$path" ]; then
		echo "Refusing special custom preservation path: $path" >&2
		exit 1
	else
		echo "Skipping missing custom preservation path: $path" >&2
	fi
done <<EOF_PATHS
$(printf '%s\n' "$KEEP_PATHS" | tr ' ' '\n')
EOF_PATHS

sort -u "$TMP" > "$LIST"
# -f makes sysupgrade restore exactly this archive instead of its normal
# configuration backup. Only explicitly selected MyUpdate paths are included.
if [ -s "$LIST" ]; then
	tar -czf "$ARCHIVE" -C / -T "$LIST"
	[ -s "$ARCHIVE" ] || { echo 'Failed to create plugin preservation archive' >&2; exit 1; }
else
	: > "$ARCHIVE"
fi
chmod 600 "$ARCHIVE" "$LIST" "$TMP"
rm -f "$TMP"
