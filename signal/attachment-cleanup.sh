#!/bin/sh
# Delete downloaded attachments older than ATTACHMENT_RETENTION_DAYS, at startup
# and then daily. Pass --once for a single run.
DAYS=${ATTACHMENT_RETENTION_DAYS:-0}
DIR=${SIGNAL_CLI_CONFIG_DIR:-/config}/attachments

case "$DAYS" in
'' | *[!0-9]*)
	echo "ERROR: ATTACHMENT_RETENTION_DAYS must be a whole number. No attachments were deleted." >&2
	DAYS=0
	;;
esac

cleanup() {
	[ "$DAYS" -gt 0 ] && [ -d "$DIR" ] || return 0
	# find does not follow symlinks here. -printf runs only after a successful
	# delete, and prints sizes because file names do not belong in the log.
	find "$DIR" -type f -mmin "+$((DAYS * 1440))" -delete -printf '%s\n' |
		awk -v days="$DAYS" '{ bytes += $1 } END {
			if (NR) printf "Deleted %d attachment file(s) older than %d day(s), %.1f MB freed\n", NR, days, bytes / 1000000
		}'
}

cleanup
[ "${1:-}" = "--once" ] && exit 0
while sleep 86400; do
	cleanup
done
