#!/bin/sh
set -eu

KEEP_CONFIG="${1:-1}"
KEEP_PLUGIN="${2:-1}"
case "$KEEP_CONFIG:$KEEP_PLUGIN" in 0:0|0:1|1:0|1:1) ;; *) echo 'Invalid sysupgrade preservation options' >&2; exit 2;; esac
CONFIG=/etc/sysupgrade.conf
BEGIN='# BEGIN MYUPDATE MANAGED PRESERVATION'
END='# END MYUPDATE MANAGED PRESERVATION'
TMP="$(mktemp /tmp/myupdate-sysupgrade-conf.XXXXXX)"
trap 'rm -f "$TMP"' EXIT HUP INT TERM

[ ! -L "$CONFIG" ] || { echo "Refusing symlinked $CONFIG" >&2; exit 1; }
if [ -f "$CONFIG" ]; then
	sed "/^$BEGIN$/,/^$END$/d" "$CONFIG" > "$TMP"
else
	: > "$TMP"
fi

if [ "$KEEP_CONFIG" = 1 ]; then
	printf '\n%s\n' "$BEGIN" >> "$TMP"
	# Preserve MyUpdate's own settings only when the user chose to keep system
	# settings. Custom paths are independently controlled by KEEP_PLUGIN.
	for path in /etc/config/myupdate /etc/myupdate/token /etc/myupdate/last-auto-upgrade-date; do
		if [ -f "$path" ]; then printf '%s\n' "$path" >> "$TMP"; fi
	done
fi
KEEP_PATHS=''
if [ "$KEEP_PLUGIN" = 1 ]; then
	# `uci get` joins UCI list values with spaces. Spaces are forbidden by the
	# path validator, so split both that representation and legacy newline text.
	KEEP_PATHS="$(uci -q get myupdate.main.custom_keep_paths 2>/dev/null || true)"
fi
while IFS= read -r path; do
	[ -n "$path" ] || continue
	case "$path" in
		/*) ;;
		*) echo "Invalid custom sysupgrade path: $path" >&2; exit 1 ;;
	esac
	case "$path" in
		/|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/tmp|/tmp/*|/rom|/rom/*|/overlay|/overlay/*)
			echo "Refusing unsafe custom sysupgrade path: $path" >&2
			exit 1
			;;
		*'/../'*|*/..|*'/./'*|*/.|*//*|*[!A-Za-z0-9_./@+-]*)
			echo "Invalid custom sysupgrade path: $path" >&2
			exit 1
			;;
	esac
	if [ -L "$path" ]; then
		echo "Refusing symlinked custom sysupgrade path: $path" >&2
		exit 1
	elif [ -f "$path" ] || [ -d "$path" ]; then
		RESOLVED="$(readlink -f "$path" 2>/dev/null || true)"
		[ "$RESOLVED" = "$path" ] || { echo "Refusing non-canonical custom sysupgrade path: $path" >&2; exit 1; }
		printf '%s\n' "$path" >> "$TMP"
	elif [ -e "$path" ]; then
		echo "Refusing special custom sysupgrade path: $path" >&2
		exit 1
	else
		echo "Skipping missing custom sysupgrade path: $path" >&2
	fi
done <<EOF
$(printf '%s\n' "$KEEP_PATHS" | tr ' ' '\n')
EOF

if [ "$KEEP_CONFIG" = 1 ]; then
	printf '%s\n' "$END" >> "$TMP"
fi
chmod 600 "$TMP"
mv "$TMP" "$CONFIG"
trap - EXIT HUP INT TERM
