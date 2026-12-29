#!/usr/bin/env bash
set -euo pipefail

CONFIG_PATH=${SIGNAL_ADDON_OPTIONS_JSON:-/data/options.json}
CONFIG_DIR=${SIGNAL_ADDON_CONFIG_DIR:-/config}

# The upstream image runs as signal-api (UID/GID 1000). Supervisor mounts the
# add-on config directory with host ownership, so make the persisted Signal
# state writable before the rootless services start. Only touch entries that
# need it so large attachment stores do not slow every boot.
mkdir -p "$CONFIG_DIR"
find "$CONFIG_DIR" \( ! -uid 1000 -o ! -gid 1000 \) -exec chown -h 1000:1000 {} +

ENV_DIR=${SIGNAL_ADDON_ENV_DIR:-/run/signal-addon}
mkdir -p "$ENV_DIR"
# Make the health check probe signal-cli again after a restart.
rm -f "$ENV_DIR/signal-cli-ok"
ENV_FILE=$(mktemp "$ENV_DIR/options.env.XXXXXX")
trap 'rm -f "$ENV_FILE"' EXIT

write_env() {
	local key=$1 value=$2 escaped
	escaped=${value//\\/\\\\}
	escaped=${escaped//\'/\'\\\'\'}
	printf "export %s='%s'\n" "$key" "$escaped" >> "$ENV_FILE"
}

# Read a string option, falling back to a default when it is absent or empty.
option() {
	jq --raw-output --arg key "$1" --arg default "$2" \
		'if (.[$key] // "") == "" then $default else .[$key] | tostring end' "$CONFIG_PATH"
}

# Read a boolean option. Do not use jq's // here: it treats false as absent.
bool_option() {
	jq --raw-output --arg key "$1" --argjson default "$2" \
		'if .[$key] == null then $default else .[$key] end' "$CONFIG_PATH"
}

# Check one cron field against its range, following the upstream parser. Names
# are the optional month or weekday names, in order, starting at the minimum.
valid_cron_field() {
	local field=${1,,} min=$2 max=$3 names=${4:-} part range step low high i name
	local -a parts
	IFS=, read -ra parts <<< "$field"
	[ "${#parts[@]}" -gt 0 ] || return 1
	for part in "${parts[@]}"; do
		[ -n "$part" ] || continue # Upstream ignores stray commas.
		range=${part%%/*}
		if [ "$range" != "$part" ]; then
			step=${part#*/}
			[[ $step =~ ^0*[1-9][0-9]{0,8}$ ]] || return 1
		fi
		[[ $range = "*" || $range = "?" ]] && continue
		i=$min
		for name in $names; do
			[ "${range%%-*}" = "$name" ] && range="$i${range#"$name"}"
			[ "${range#*-}" = "$name" ] && range="${range%-*}-$i"
			i=$((i + 1))
		done
		[[ $range =~ ^([0-9]{1,9})(-([0-9]{1,9}))?$ ]] || return 1
		low=$((10#${BASH_REMATCH[1]}))
		high=$((10#${BASH_REMATCH[3]:-$low}))
		[ "$low" -ge "$min" ] && [ "$high" -le "$max" ] && [ "$low" -le "$high" ] || return 1
	done
}

valid_schedule() {
	local -a cron
	read -ra cron <<< "$1"
	[ "${#cron[@]}" -eq 5 ] &&
		valid_cron_field "${cron[0]}" 0 59 &&
		valid_cron_field "${cron[1]}" 0 23 &&
		valid_cron_field "${cron[2]}" 1 31 &&
		valid_cron_field "${cron[3]}" 1 12 "jan feb mar apr may jun jul aug sep oct nov dec" &&
		valid_cron_field "${cron[4]}" 0 6 "sun mon tue wed thu fri sat"
}

MODE=$(option mode normal)
write_env MODE "$MODE"

WEBUI_ENABLED=$(bool_option WEBUI_ENABLED true)
write_env WEBUI_ENABLED "$WEBUI_ENABLED"

write_env DEFAULT_SIGNAL_TEXT_MODE "$(option DEFAULT_SIGNAL_TEXT_MODE normal)"

LOG_LEVEL=$(option LOG_LEVEL info)
write_env LOG_LEVEL "$LOG_LEVEL"
write_env SIGNAL_CLI_CONFIG_DIR "${SIGNAL_CLI_CONFIG_DIR:-/config}"
write_env ATTACHMENT_RETENTION_DAYS "$(option ATTACHMENT_RETENTION_DAYS 0)"

if [ "$MODE" = "json-rpc" ] || [ "$MODE" = "json-rpc-native" ]; then
	write_env JSON_RPC_TRUST_NEW_IDENTITIES "$(option JSON_RPC_TRUST_NEW_IDENTITIES on-first-use)"
	write_env JSON_RPC_RECEIVE_MODE "$(option JSON_RPC_RECEIVE_MODE on-start)"
	for media in ATTACHMENTS STORIES AVATARS STICKERS; do
		write_env "JSON_RPC_IGNORE_$media" "$(bool_option "JSON_RPC_IGNORE_$media" false)"
	done

	RECEIVE_WEBHOOK_URL=$(option RECEIVE_WEBHOOK_URL "")
	if [ -n "$RECEIVE_WEBHOOK_URL" ]; then
		write_env RECEIVE_WEBHOOK_URL "$RECEIVE_WEBHOOK_URL"
	fi
else
	if [ "$(bool_option AUTO_RECEIVE false)" = "true" ]; then
		# Upstream exits on a schedule it cannot parse, which would keep the
		# REST API from starting.
		DEFAULT_SCHEDULE='0 22 * * *'
		SCHEDULE=$(option AUTO_RECEIVE_SCHEDULE "$DEFAULT_SCHEDULE")
		if ! valid_schedule "$SCHEDULE"; then
			echo "ERROR: AUTO_RECEIVE_SCHEDULE '$SCHEDULE' is not a valid cron schedule. Using '$DEFAULT_SCHEDULE' until you correct it." >&2
			SCHEDULE=$DEFAULT_SCHEDULE
		fi
		write_env AUTO_RECEIVE_SCHEDULE "$SCHEDULE"
	fi

	# Guard against a stale non-numeric option: the schema validates ints, but
	# test would abort this script under set -e and no services would start.
	SIGNAL_CLI_CMD_TIMEOUT=$(option SIGNAL_CLI_CMD_TIMEOUT "")
	case "$SIGNAL_CLI_CMD_TIMEOUT" in
		'') ;; # No option; the upstream default applies.
		0) echo "SIGNAL_CLI_CMD_TIMEOUT is 0. Using the upstream default." >&2 ;;
		*[!0-9]*)
			echo "ERROR: SIGNAL_CLI_CMD_TIMEOUT '$SIGNAL_CLI_CMD_TIMEOUT' is not a whole number of seconds. Using the upstream default until you correct it." >&2
			;;
		*) write_env SIGNAL_CLI_CMD_TIMEOUT "$SIGNAL_CLI_CMD_TIMEOUT" ;;
	esac
fi

chmod 0644 "$ENV_FILE"
mv "$ENV_FILE" "$ENV_DIR/options.env"

# Do not print the webhook URL; it may contain a Home Assistant webhook secret.
if [ "$LOG_LEVEL" = "debug" ]; then
	echo "Effective Signal add-on options:"
	sed -e 's/^/  /' -e "s/^\(  export RECEIVE_WEBHOOK_URL=\).*/\1'<redacted>'/" "$ENV_DIR/options.env"
fi
