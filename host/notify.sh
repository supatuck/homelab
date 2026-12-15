#!/usr/bin/env bash
# Publish one homelab alert to the self-hosted ntfy server.
#   usage: notify.sh "Title" "Message" [priority]
# priority: 1-5 or min|low|default|high|urgent (default: default).
# Reads NTFY_URL, NTFY_TOPIC and NTFY_TOKEN from ~/.config/homelab/ntfy.env
# of the calling user (override with NTFY_ENV=/path). The token is never in
# this repo.
# Always exits 0, so a down ntfy server can never break the calling job.

title=${1:-Homelab}
message=${2:-"(no message)"}
priority=${3:-default}
envfile=${NTFY_ENV:-$HOME/.config/homelab/ntfy.env}

[ -r "$envfile" ] || { echo "notify.sh: cannot read $envfile" >&2; exit 0; }
# Parse KEY=VALUE lines instead of sourcing, so the file can't run code.
NTFY_URL=$(sed -n 's/^NTFY_URL=//p' "$envfile" | head -n1)
NTFY_TOPIC=$(sed -n 's/^NTFY_TOPIC=//p' "$envfile" | head -n1)
NTFY_TOKEN=$(sed -n 's/^NTFY_TOKEN=//p' "$envfile" | head -n1)
[ -n "$NTFY_URL" ] && [ -n "$NTFY_TOPIC" ] && [ -n "$NTFY_TOKEN" ] || {
    echo "notify.sh: NTFY_URL/NTFY_TOPIC/NTFY_TOKEN missing in $envfile" >&2; exit 0; }

# Token goes in via a curl config on stdin, so it never shows in `ps`.
printf 'header = "Authorization: Bearer %s"\n' "$NTFY_TOKEN" |
    curl -fsS -m 20 -o /dev/null -K - \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: computer" \
        --data-binary "$message" "$NTFY_URL/$NTFY_TOPIC" ||
    echo "notify.sh: publish to $NTFY_URL/$NTFY_TOPIC failed" >&2
exit 0
