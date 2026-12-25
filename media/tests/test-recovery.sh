#!/bin/bash
# Exercise the shared Compose step in every ordering, including interruptions
# after a start but before the script can remove its recovery marker.
set -Eeuo pipefail
cd "$(dirname "$0")"
source ../stack.sh
source stand-ins.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo "Failed at line $LINENO in ${order-} (${action-})" >&2' ERR
cd "$work"
mkdir -p config/qbittorrent
conf=config/qbittorrent/settings
echo 0 > generation
old_vpn=vpn

# Exit the interrupted subshell at the failed Compose command, even inside
# an if statement where Bash turns off errexit.
compose() { docker compose "$@" || exit 1; }
interrupt() {
    local stop_at=$1
    if (start_apps); then echo 'Expected an interruption' >&2; exit 1; fi
    if $want_running; then
        [[ -f $resume ]]
    else
        [[ ! -f $resume ]]
    fi
}

retry() {
    start_apps
    [[ ! -f $resume && ! -f extra ]]
    if $want_running; then
        [[ $(<state) == running ]]
    else
        [[ $(<state) != running && ! -s starts ]]
    fi
}

count=0
while read -r order; do
    start_client
    want_running=true
    remaining="$order retry"
    for action in $order retry; do
        remaining=${remaining#* }
        case $action in
            setup|vpn)
                if [[ $action == setup ]]; then old_vpn=vpn; else old_vpn=previous; fi
                # The dashboard can offer Pause only after the client starts.
                if [[ $remaining == 'pause '* ]]; then
                    interrupt started
                elif [[ $action == setup ]] && $want_running; then
                    start_apps
                    prepare_downloads stop
                    compose stop qbittorrent
                else
                    interrupt create
                fi ;;
            pause)
                [[ $(<state) == running ]]
                compose stop qbittorrent
                want_running=false
                : > starts ;;
            resume)
                compose start qbittorrent
                want_running=true ;;
            retry) retry ;;
        esac
        if ! $want_running; then [[ ! -s starts ]]; fi
    done
    (( ++count ))
done < <(python3 -c 'import itertools
for order in itertools.permutations("setup vpn pause resume retry".split()):
    print(*order)')
[[ $count == 120 ]]
echo "pass  $count orders of interrupted setup and VPN change, Pause, Resume and setup again"
