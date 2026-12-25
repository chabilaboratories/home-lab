#!/bin/bash
# Prints the state of the VM as one line of JSON, for the dashboard.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
source ./stack.sh || exit 1

compose() { sudo docker compose "$@" 2> /dev/null; }

vpn_id=$(compose ps -q vpn)
vpn=$(sudo docker inspect -f '{{.State.Health.Status}}' "${vpn_id:-none}" 2> /dev/null)
read -r total free < <(df -BG --output=size,avail /srv/media | tail -n 1 | tr -d G)

# Docker restarts an app that crashes, so one that stays stopped was paused. If
# Docker does not answer, say nothing rather than guess.
paused=null
downloading=null
read_downloads 2>/dev/null || downloads=unknown
case $downloads in
    exited|created)
        paused=true
        downloading=0
        ;;
    running)
        paused=false
        downloading=$(compose exec -T vpn timeout 5 wget -qO- \
            'http://127.0.0.1:8080/api/v2/torrents/info?filter=downloading' | jq length 2> /dev/null)
        ;;
esac

# Devices with Plex open. A phone or browser using Tailscale shows up as the PC.
viewers=$(ss -Htn state established '( sport = :32400 )' | awk '{print $4}' \
    | sed -E 's/^\[?(::ffff:)?//; s/\]?:[0-9]+$//' | grep -vE '^(127\.|::1$)' | sort -u | wc -l)

jq -nc --arg vpn "${vpn:-unknown}" --argjson paused "$paused" \
    --argjson downloading "${downloading:-null}" --argjson viewers "${viewers:-0}" \
    --argjson total "${total:-0}" --argjson free "${free:-0}" \
    '{vpn: $vpn, paused: $paused, downloading: $downloading, viewers: $viewers, disk_total_gb: $total, disk_free_gb: $free}'
