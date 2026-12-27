#!/bin/sh
# Container health check. /v1/health only proves that the REST API process
# answers, so JSON-RPC modes also ask signal-cli for its account list.
API=http://127.0.0.1:8080
ENV_FILE=${SIGNAL_ADDON_ENV:-/run/signal-addon/options.env}
STAMP=${SIGNAL_ADDON_STAMP:-/run/signal-addon/signal-cli-ok}

curl --fail --silent --max-time 5 --output /dev/null "$API/v1/health" || exit 1

# options.sh writes this file at startup.
# shellcheck source=/dev/null
. "$ENV_FILE" || exit 1
case "$MODE" in
json-rpc | json-rpc-native) ;;
*) exit 0 ;; # Other modes start signal-cli per request; probing is expensive.
esac

# The API logs every account request, so wait five minutes after a success.
# A failure leaves the stamp alone and is therefore retried on the next check.
if [ -n "$(find "$STAMP" -mmin -5 2>/dev/null)" ]; then
	exit 0
fi

# Any HTTP response shows that signal-cli replied. Without --fail, an account
# error does not restart the add-on.
if ! curl --silent --max-time 10 --output /dev/null "$API/v1/accounts"; then
	echo "signal-cli did not answer the REST API within 10 seconds"
	exit 1
fi
touch "$STAMP"
