#!/bin/bash
# Connects Seerr to Plex, Radarr and Sonarr. Run it once, on the VM, after signing in
# to Seerr with your Plex account. It is safe to run again.
#
#   ./connect-seerr.sh [quality profile]
#                                 without one, keeps what Seerr has, or uses HD-1080p
#   ./connect-seerr.sh --check    changes nothing. Exits with 0 if Seerr is connected, 1 if
#                                 not, and 2 if it does not answer
set +x
set -Eeuo pipefail
trap 'echo "connect-seerr.sh: failed on line $LINENO" >&2' ERR
cd "$(dirname "$0")"
source ./stack.sh

PROFILE=${1-}
PLEX=172.30.0.1 # The VM itself, as the apps see it.

set -a
# shellcheck disable=SC1091
source .env
set +a
# Exported so that jq reads the keys from the environment. As arguments, they would
# show in the process list.
SEERR_KEY=$(jq -r '.main.apiKey // empty' config/seerr/settings.json)
export SEERR_KEY
[[ -n $SEERR_KEY ]] || { echo 'connect-seerr.sh: Seerr has not created its key yet' >&2; exit 1; }

# api KEY METHOD URL [CURL OPTIONS]
api() {
    curl -q --noproxy '*' -sS --fail -m 90 -X "$2" -H 'Content-Type: application/json' \
        -K <(printf 'header = "X-Api-Key: %s"\n' "$1") "${@:4}" "$3"
}
seerr=http://localhost:5055/api/v1

if [[ $PROFILE == --check ]]; then
    trap - ERR
    status=$(api "$SEERR_KEY" GET "$seerr/settings/public" | jq -r '"\(.initialized) \(.mediaServerType)"') || exit 2
    [[ $status == 'true 1' ]] || { echo 'Seerr is not set up with Plex yet.'; exit 1; }
    # A person may have connected them in another way. That is theirs to keep.
    for app in radarr sonarr; do
        list=$(api "$SEERR_KEY" GET "$seerr/settings/$app") || exit 2
        [[ $(jq length <<< "$list") -gt 0 ]] || { echo "Seerr is not connected to $app."; exit 1; }
    done
    echo 'Seerr is connected.'
    exit 0
fi

if ! api "$SEERR_KEY" GET "$seerr/auth/me" > /dev/null 2>&1; then
    echo 'connect-seerr.sh: sign in to Seerr with your Plex account first' >&2
    exit 1
fi

echo 'Plex'
initialized=$(api "$SEERR_KEY" GET "$seerr/settings/public" | jq -r '.initialized')
[[ $initialized == true || $initialized == false ]] || { echo 'connect-seerr.sh: could not read setup status' >&2; exit 1; }
jq -nc --arg ip "$PLEX" '{ip: $ip, port: 32400, useSsl: false}' \
    | api "$SEERR_KEY" POST "$seerr/settings/plex" --data-binary @- > /dev/null
libraries=$(api "$SEERR_KEY" POST "$seerr/settings/plex/library/sync")
[[ $(jq length <<< "$libraries") -gt 0 ]] || { echo 'connect-seerr.sh: Plex has no libraries yet' >&2; exit 1; }
# All of them the first time. After that, keep what was chosen in Seerr.
if [[ $initialized == false ]]; then
    ids=$(jq -r '.[] | select(.enabled != true) | .id' <<< "$libraries")
    for id in $ids; do
        api "$SEERR_KEY" PUT "$seerr/settings/plex/library/$id" --data '{"enabled": true}' > /dev/null
    done
fi
api "$SEERR_KEY" GET "$seerr/settings/plex/library" \
    | jq -r '.[] | "  \(.name): \(if .enabled then "on" else "off" end)"'

# connect NAME PORT KEY FOLDER FIRST-SETTINGS
connect() {
    local name=$1 port=$2 key=$3 folder=$4 first=$5 path=${1,,} wanted profile current id body
    echo "$name"
    # The entry in Seerr wins over the first settings, so that choices made there are
    # kept. Only the connection is set every time.
    current=$(api "$SEERR_KEY" GET "$seerr/settings/$path" \
        | jq -c --arg n "$name" 'map(select(.name == $n))[0] // {}')
    id=$(jq -r '.id // empty' <<< "$current")
    wanted=${PROFILE:-$(jq -r '.activeProfileName // "HD-1080p"' <<< "$current")}
    folder=$(jq -r --arg f "$folder" '.activeDirectory // $f' <<< "$current")
    profile=$(api "$key" GET "http://localhost:$port/api/v3/qualityprofile" \
        | jq -c --arg p "$wanted" 'map(select(.name == $p))[0] // empty')
    [[ -n $profile ]] || { echo "connect-seerr.sh: $name has no quality profile named $wanted" >&2; exit 1; }
    body=$(APP_KEY=$key CURRENT=$current jq -nc --arg n "$name" --argjson port "$port" --arg folder "$folder" \
        --argjson profile "$profile" --argjson first "$first" '
        {is4k: false, isDefault: true, syncEnabled: true, preventSearch: false} + $first +
        (env.CURRENT | fromjson | del(.id)) +
        {name: $n, hostname: "localhost", port: $port, apiKey: env.APP_KEY, useSsl: false, baseUrl: "",
         activeProfileId: $profile.id, activeProfileName: $profile.name, activeDirectory: $folder}')
    if [[ -n $id ]]; then
        api "$SEERR_KEY" PUT "$seerr/settings/$path/$id" --data-binary @- <<< "$body" > /dev/null
    else
        api "$SEERR_KEY" POST "$seerr/settings/$path" --data-binary @- <<< "$body" > /dev/null
    fi
    echo "  $wanted, saved to $folder"
}
connect Radarr 7878 "$RADARR_KEY" /data/movies '{"minimumAvailability": "released"}'
connect Sonarr 8989 "$SONARR_KEY" /data/tv '{"enableSeasonFolders": true}'

if [[ $initialized == false ]]; then
    api "$SEERR_KEY" POST "$seerr/settings/initialize" > /dev/null
fi
echo 'Done. Seerr is ready to use.'
