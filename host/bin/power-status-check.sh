#!/bin/sh
# Posts a Discord alert at boot if the previous shutdown wasn't clean.
# Webhook comes from /etc/power-status.env (root:root 600), loaded by the
# EnvironmentFile= drop-in in power-status.service.d/webhook.conf.
MARKER=/var/lib/power-status/clean_shutdown
WEBHOOK_URL="${POWER_STATUS_WEBHOOK:-}"

mkdir -p /var/lib/power-status

if [ ! -f "$MARKER" ] && [ -n "$WEBHOOK_URL" ]; then
  BOOT_TIME=$(date -Iseconds)
  curl -s --retry 5 --retry-all-errors --max-time 20 -H "Content-Type: application/json" -A "Mozilla/5.0" \
    -d "{\"embeds\":[{\"title\":\"Unclean Shutdown Detected\",\"description\":\"The server just came back online after an unexpected power loss or crash — no clean-shutdown marker was found from the previous session.\",\"color\":16733525,\"fields\":[{\"name\":\"Boot Time\",\"value\":\"$BOOT_TIME\"}]}]}" \
    "$WEBHOOK_URL" > /dev/null
fi

rm -f "$MARKER"
