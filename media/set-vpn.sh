#!/bin/bash
# ./set-vpn.sh [country]
# A country argument keeps a working key. Interactive setup renews it.
set +x
set +a
set -Eeuo pipefail
cd "$(dirname "$0")"
source ./stack.sh

fail() { echo "set-vpn.sh: $1" >&2; exit 1; }
(( $# <= 1 )) || fail 'Usage: ./set-vpn.sh [country]. Quote names with spaces, e.g. ./set-vpn.sh "United Kingdom".'
[[ -f .env ]] || fail 'Run bash setup.sh first.'

# If this stops while it replaces the apps, only setup.sh brings them back, so its record
# must not say that it is done.
hold() { if [[ -e config/.setup-done ]]; then mv -f config/.setup-done config/.setup-held; fi; }
release() { if [[ -e config/.setup-held ]]; then mv -f config/.setup-held config/.setup-done; fi; }

old_vpn=$(compose ps -q vpn)
if [[ -z $old_vpn ]]; then
    hold
    # Attach the apps before asking anything. If the person stops here, setup could not
    # tell that the apps are still on the network of the old container.
    compose up -d vpn < /dev/null || fail 'Could not start the VPN container.'
    start_apps
    release
    old_vpn=$(compose ps -q vpn)
fi
[[ -n $old_vpn ]] || fail 'The VPN container is not running.'
# A new container writes its list a moment after it starts.
servers=
for _ in {1..30}; do
    if servers=$(compose exec -T vpn cat /gluetun/servers.json < /dev/null 2> /dev/null); then break; fi
    sleep 1
done
[[ -n $servers ]] || fail 'Could not read the NordVPN server list.'

if (( ! $# )); then
    saved=$(source .env; printf '%s' "${VPN_COUNTRY:-United States}")
fi
while :; do
    if (( $# )); then
        choice=$1
    else
        printf 'VPN country [Enter for %s]. Keep your token for the next prompt: ' "$saved" >&2
        IFS= read -r choice || exit 1
        choice=${choice%$'\r'}
        choice=${choice:-$saved}
    fi
    # Use the list's spelling, including accents. Never put unrecognised
    # input (possibly a pasted token) in a command argument or in .env.
    country=$(printf '%s\n%s\n' "$choice" "$servers" | python3 -c '
import json, sys
choice = sys.stdin.readline().rstrip("\n").casefold()
for server in json.load(sys.stdin)["nordvpn"]["servers"]:
    if server["vpn"] != "wireguard" or "P2P" not in server.get("categories", []):
        continue
    name = server["country"]
    if name.casefold() == choice and all(c.isalpha() or c in " .-’\x27\"" for c in name):
        print(name)
        break') || fail 'Could not read the NordVPN server list.'
    [[ -n $country ]] && break
    echo 'Country not found in the NordVPN WireGuard P2P list. Check the spelling.' >&2
    if (( $# )); then exit 1; fi
done

if (( $# )) && [[ -s $wireguard_key && ! -e config/.vpn-placeholder ]]; then
    echo 'Keeping the saved NordVPN key.'
else
    # An inherited variable stays exported even after set +a.
    unset token key
    printf 'NordVPN access token (paste it now, input is hidden): ' >&2
    IFS= read -rs token || exit 1
    echo
    token=${token%$'\r'}
    [[ $token =~ ^[[:alnum:]]+$ ]] || fail 'That does not look like an access token.'

    # Pass the token on stdin so it never appears in the process list.
    # Ignore .curlrc, which could log it. Only the WireGuard key goes to disk.
    key=$(printf 'user = "token:%s"\n' "$token" |
        curl -q -s --fail -m 30 -K - https://api.nordvpn.com/v1/users/services/credentials |
        jq -er .nordlynx_private_key 2> /dev/null) ||
        fail 'NordVPN did not accept the token.'
    unset token
    if [[ ! $key =~ ^[A-Za-z0-9+/]{43}=$ ]] || ! printf '%s' "$key" | base64 -d > /dev/null 2>&1; then
        fail 'NordVPN did not send a valid key. Nothing was changed.'
    fi
    save_key "$key"
    rm -f config/.vpn-placeholder
    unset key
fi

update_env "VPN_COUNTRY=\"${country//\"/\\\"}\""
echo 'Saved. Connecting'
hold
compose up -d --force-recreate vpn
start_apps
release
./check-vpn.sh
