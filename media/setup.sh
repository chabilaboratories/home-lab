#!/bin/bash
# Installs the media apps on the Plex VM and connects them to each other.
#   bash setup.sh [timezone]
set +x
set -Eeuo pipefail
trap 'echo "setup.sh: failed on line $LINENO" >&2' ERR
cd "$(dirname "$0")"
rm -f config/.setup-done config/.setup-held

MEDIA=/srv/media

mountpoint -q "$MEDIA" || { echo "setup.sh: $MEDIA is not mounted" >&2; exit 1; }

source ./stack.sh
if (( $# > 1 )); then echo 'Usage: bash setup.sh [timezone]' >&2; exit 1; fi
zone=${1-}
if (( $# )); then
    file=/usr/share/zoneinfo/$zone
    if [[ ! $zone =~ ^[a-zA-Z0-9_+-]+(/[a-zA-Z0-9_+-]+)*$ || ! -f $file || $(head -c 4 "$file") != TZif ]]; then
        echo 'setup.sh: unknown time zone. Use a name such as Europe/Berlin.' >&2
        exit 1
    fi
fi
chmod +x ./*.sh

# Writes standard input to a file as root, but only if it would change.
install_file() {
    local new
    new=$(mktemp)
    cat > "$new"
    sudo cmp -s "$new" "$1" || sudo install -D -m 0644 "$new" "$1"
    rm -f "$new"
}

echo 'Installing Docker'
packages=(jq python3-yaml curl ipset)
if ! docker compose version > /dev/null 2>&1; then
    sudo apt-get -o DPkg::Lock::Timeout=300 update -qq
    packages+=(docker.io docker-compose-v2)
fi
sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
    install -y -qq "${packages[@]}" > /dev/null

# Docker starts the apps by itself when the VM starts, so it sets up the firewall
# first, every time. If that fails, Docker does not start. Without the media disk,
# downloads would go to the system disk.
sudo install -m 0755 firewall.sh /usr/local/sbin/media-firewall
install_file /etc/systemd/system/docker.service.d/media.conf << EOF
[Unit]
RequiresMountsFor=$MEDIA

[Service]
ExecStartPre=/usr/local/sbin/media-firewall
EOF
sudo systemctl daemon-reload
sudo /usr/local/sbin/media-firewall

# Downloads share a disk with the library, so finished files can be linked into
# it instead of copied.
sudo install -d -o "$(id -u)" -g "$(id -g)" "$MEDIA/downloads" "$MEDIA/downloads/incomplete"
mkdir -p config/{seerr,radarr,sonarr,prowlarr,qbittorrent,bazarr}

# Only the private link to the PC has a static route. Trust its forwarded
# HTTPS header so the apps don't send Tailscale visitors to HTTP login pages.
device=$(ip -4 -j route show default proto static | jq -r '.[0].dev // empty')
[[ -n $device ]] || { echo 'setup.sh: the VM has no private network. See plex/README.md' >&2; exit 1; }
private_network=$(ip -4 -j route show dev "$device" proto kernel scope link | jq -er '.[0].dst')
update_env "PRIVATE_NETWORK=$private_network" ${zone:+"TZ=$zone"}
# jq and Python read the API keys from the environment. Command arguments
# would expose them to anyone who can list processes on the VM.
set -a
# shellcheck disable=SC1091
source .env
set +a

# Gluetun requires a key even for local setup. This placeholder lets the apps
# talk to each other but cannot connect to NordVPN.
if [[ ! -s $wireguard_key ]]; then
    placeholder=$(openssl rand -base64 32)
    touch config/.vpn-placeholder
    save_key "$placeholder"
fi

echo 'Downloading and starting the apps'
compose pull -q --policy missing

# The VPN program knows NordVPN's servers. Until the firewall has that list, it lets
# nothing out at all, so the first connection has to wait for this.
old_vpn=$(compose ps -q vpn)
compose up -d vpn
servers=$(mktemp)
for _ in {1..30}; do
    compose exec -T vpn cat /gluetun/servers.json < /dev/null 2> /dev/null \
        | jq -r '.nordvpn.servers[] | select(.vpn == "wireguard") | .ips[]' 2> /dev/null \
        | grep -E '^[0-9.]+$' | sort -u > "$servers" || true
    if [[ $(wc -l < "$servers") -gt 100 ]]; then break; fi
    sleep 1
done
[[ $(wc -l < "$servers") -gt 100 ]] || { echo "setup.sh: could not read NordVPN's server list" >&2; exit 1; }
install_file /etc/media-vpn-servers < "$servers"
rm -f "$servers"
sudo /usr/local/sbin/media-firewall

start_apps

wait_for() {
    local name=$1 url=$2
    for _ in {1..60}; do
        if curl -q --noproxy '*' -fs -o /dev/null -m 3 "$url"; then return; fi
        sleep 2
    done
    echo "setup.sh: $name did not start. See: sudo docker compose logs $name" >&2
    return 1
}

echo 'Connecting the apps'

# Both apps write their settings on shutdown. Read them again after stopping
# the app, and restart it only if its settings need to change.
configure_app() {
    local app=$1 url=$2
    wait_for "$app" "$url"
    if "${app}_config" check; then return; fi
    if [[ $app == qbittorrent ]]; then
        prepare_downloads stop
        if $paused; then qbittorrent_config write; return; fi
    fi
    if ! compose stop "$app" > /dev/null 2>&1; then
        # If Docker rejected the stop, the next stop could be a dashboard
        # Pause on this same run of the client.
        if [[ $app == qbittorrent ]] && read_downloads && [[ $downloads == running ]]; then
            rm -f "$resume"
        fi
        return 1
    fi
    "${app}_config" write
    compose up -d "$app" > /dev/null 2>&1
    if [[ $app == qbittorrent ]]; then rm -f "$resume"; fi
    wait_for "$app" "$url"
}

# The other apps reach qBittorrent at localhost without a password. Everyone else
# needs one. It may only use the VPN's network interface.
qbittorrent_config() {
    python3 - "$1" config/qbittorrent/qBittorrent/qBittorrent.conf << 'EOF'
import configparser
import os
import shutil
import sys
import tempfile

action, path = sys.argv[1:]
wanted = {
    "WebUI": {"LocalHostAuth": "false"},
    "BitTorrent": {
        r"Session\DefaultSavePath": "/data/downloads",
        r"Session\Interface": "tun0",
        r"Session\InterfaceName": "tun0",
        r"Session\TempPath": "/data/downloads/incomplete",
        r"Session\TempPathEnabled": "true",
    },
}
# Qt keys are case-sensitive. Percent signs and colons are literal.
config = configparser.ConfigParser(interpolation=None, delimiters=("=",), strict=False)
config.optionxform = str
with open(path, encoding="utf-8") as f:
    try:
        config.read_file(f)
    except configparser.Error:
        sys.exit("Cannot parse the qBittorrent settings.")
if action == "check":
    sys.exit(any(config.get(s, k, fallback=None) != v for s in wanted for k, v in wanted[s].items()))
config.read_dict(wanted)
with tempfile.TemporaryDirectory(dir=os.path.dirname(path)) as folder:
    new = os.path.join(folder, "new")
    with open(new, "w", encoding="utf-8") as f:
        config.write(f, space_around_delimiters=False)
    shutil.copymode(path, new)
    os.replace(new, path)
EOF
}
if $paused; then
    qbittorrent_config check || qbittorrent_config write
else
    configure_app qbittorrent http://localhost:8080
fi

radarr=http://localhost:7878
sonarr=http://localhost:8989
prowlarr=http://localhost:9696
wait_for radarr "$radarr/ping"
wait_for sonarr "$sonarr/ping"
wait_for prowlarr "$prowlarr/ping"

# Give curl the key through a pipe. Ignore .curlrc so it cannot log the header.
api() {
    curl -q --noproxy '*' -sS --fail -m 60 -X "$2" -H 'Content-Type: application/json' \
        -K <(printf 'header = "X-Api-Key: %s"\n' "$1") "${@:4}" "$3"
}

# Adds an item to an app, or updates the one with the same name. The app tests the
# connection first and refuses it if the test fails.
save() {
    local key=$1 url=$2 type=$3 name=$4 fields=$5 settings=$6
    local base id method body
    base=$(api "$key" GET "$url" | jq -c --arg n "$name" 'map(select(.name == $n))[0] // {}')
    # Saving a download client makes the app contact it. While paused, check
    # the saved connection without trying to start the client.
    if [[ $type == QBittorrent ]] && $paused; then
        jq -e --argjson wanted "$fields" '
            .implementation == "QBittorrent" and .enable == true and
            (.fields | map({key: .name, value}) | from_entries | . + $wanted == .)' \
            <<< "$base" > /dev/null && return
        echo 'setup.sh: resume downloads and run setup again to repair the qBittorrent connection.' >&2
        return 1
    fi
    id=$(jq -r '.id // empty' <<< "$base")
    if [[ -n $id ]]; then
        method=PUT
        url+=/$id
    else
        method=POST
        base=$(api "$key" GET "$url/schema" | jq -c --arg t "$type" 'map(select(.implementation == $t))[0]')
    fi
    body=$(FIELDS=$fields SETTINGS=$settings jq -c --arg n "$name" '
        (env.FIELDS | fromjson) as $f
        | .name = $n
        | .fields = [.fields[] | .name as $k | if $f | has($k) then .value = $f[$k] else . end]
        | del(.presets) + (env.SETTINGS | fromjson)' <<< "$base")
    api "$key" "$method" "$url" --data-binary @- <<< "$body" > /dev/null
}

add_folder() {
    local key=$1 url=$2 path=$3 current
    current=$(api "$key" GET "$url")
    if [[ $(jq --arg p "$path" 'any(.[]; .path == $p)' <<< "$current") == false ]]; then
        jq -nc --arg p "$path" '{path: $p}' | api "$key" POST "$url" --data-binary @- > /dev/null
    fi
}

add_folder "$RADARR_KEY" "$radarr/api/v3/rootfolder" /data/movies
add_folder "$SONARR_KEY" "$sonarr/api/v3/rootfolder" /data/tv

save "$RADARR_KEY" "$radarr/api/v3/downloadclient" QBittorrent qBittorrent \
    '{"host": "localhost", "port": 8080, "movieCategory": "radarr"}' '{"enable": true}'
save "$SONARR_KEY" "$sonarr/api/v3/downloadclient" QBittorrent qBittorrent \
    '{"host": "localhost", "port": 8080, "tvCategory": "sonarr"}' '{"enable": true}'

save "$PROWLARR_KEY" "$prowlarr/api/v1/applications" Radarr Radarr \
    "$(jq -nc --arg p "$prowlarr" --arg b "$radarr" '{prowlarrUrl: $p, baseUrl: $b, apiKey: env.RADARR_KEY}')" \
    '{"syncLevel": "fullSync"}'
save "$PROWLARR_KEY" "$prowlarr/api/v1/applications" Sonarr Sonarr \
    "$(jq -nc --arg p "$prowlarr" --arg b "$sonarr" '{prowlarrUrl: $p, baseUrl: $b, apiKey: env.SONARR_KEY}')" \
    '{"syncLevel": "fullSync"}'

bazarr_config() {
    python3 - "$1" config/bazarr/config/config.yaml << 'EOF'
import os
import sys

import yaml

action, path = sys.argv[1:]
wanted = {
    "general": {"use_radarr": True, "use_sonarr": True},
    "radarr": {"ip": "localhost", "port": 7878, "base_url": "/", "ssl": False, "apikey": os.environ["RADARR_KEY"]},
    "sonarr": {"ip": "localhost", "port": 8989, "base_url": "/", "ssl": False, "apikey": os.environ["SONARR_KEY"]},
}
with open(path, encoding="utf-8") as f:
    config = yaml.safe_load(f)
if action == "check":
    sys.exit(any(config[s].get(k) != v for s in wanted for k, v in wanted[s].items()))
for name, values in wanted.items():
    config[name].update(values)
with open(path, "w", encoding="utf-8") as f:
    yaml.safe_dump(config, f, sort_keys=False)
EOF
}
configure_app bazarr http://localhost:6767/api/system/ping

# Plex does not look for finished downloads until this is on.
plex='/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Preferences.xml'
plex_config() {
    sudo python3 - "$1" "$plex" << 'EOF'
import os
import shutil
import sys
import tempfile
import xml.etree.ElementTree as ET

action, path = sys.argv[1:]
tree = ET.parse(path)
settings = tree.getroot().attrib
if action == "check":
    sys.exit(settings.get("FSEventLibraryUpdatesEnabled") != "1")
settings["FSEventLibraryUpdatesEnabled"] = "1"
# The file also holds the sign-in, so replace it only once the new one is complete.
with tempfile.TemporaryDirectory(dir=os.path.dirname(path)) as folder:
    new = os.path.join(folder, "new")
    tree.write(new, "utf-8", xml_declaration=True)
    shutil.copymode(path, new)
    owner = os.stat(path)
    os.chown(new, owner.st_uid, owner.st_gid)
    os.replace(new, path)
EOF
}
sudo test -f "$plex" || { echo 'setup.sh: Plex has no settings yet. See plex/README.md' >&2; exit 1; }
if ! plex_config check; then
    sudo systemctl stop plexmediaserver
    # Whatever happens to its settings, Plex has to run again.
    plex_config write || true
fi
sudo systemctl start plexmediaserver
plex_config check || { echo 'setup.sh: could not make Plex look for new files' >&2; exit 1; }

# Seerr's status page looks for updates online, so it hangs without a VPN.
wait_for seerr http://localhost:5055/api/v1/settings/public

write_stamp config/.setup-done sha256sum *.sh compose.yaml
echo 'Done.'
