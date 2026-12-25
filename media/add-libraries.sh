#!/bin/bash
# Run after signing in and claiming the server in Plex.
set +x
set +a
set -Eeuo pipefail
cd "$(dirname "$0")"
fail() { echo "add-libraries.sh: $1" >&2; exit 1; }
(( $# == 0 )) || [[ $# == 1 && $1 == --check ]] || fail 'Usage: ./add-libraries.sh [--check]'

base=http://127.0.0.1:32400
prefs='/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Preferences.xml'
request() { curl -q --noproxy '*' -fs -m 60 -H 'Accept: application/xml' "$@"; }

claimed=$(request "$base/identity" | python3 -c 'import sys, xml.etree.ElementTree as ET
print(ET.parse(sys.stdin).getroot().attrib["claimed"])' 2>/dev/null) ||
    fail 'Cannot read the Plex server identity.'
case $claimed in
    1|true) ;;
    0|false) fail 'This server has not been claimed. Sign in to Plex and claim it first.' ;;
    *) fail 'Cannot tell whether this server is claimed.' ;;
esac

# Keep the token in memory and send it only to this server. Do not follow
# redirects or let a curl configuration file record the header.
unset token
token=$(sudo python3 -c 'import sys, xml.etree.ElementTree as ET
print(ET.parse(sys.argv[1]).getroot().attrib["PlexOnlineToken"])' "$prefs" 2>/dev/null) ||
    fail 'Cannot read the Plex token. Sign in to Plex first.'
[[ $token =~ ^[A-Za-z0-9._~-]+$ ]] || fail 'Cannot use the Plex token. Sign in to Plex first.'
plex() {
    printf 'header = "X-Plex-Token: %s"\n' "$token" | request -K - "$@"
}
code=$(plex -o /dev/null -w '%{http_code}' "$base/myplex/account") || fail 'Plex refused the server token.'
[[ $code == 200 ]] || fail 'Plex did not confirm the account.'

# A library can have several locations and any name. A bad reply must
# never be mistaken for an empty library list.
folders() {
    plex "$base/library/sections/all" | python3 -c 'import posixpath, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.stdin).getroot()
sections = root.findall("Directory")
if root.tag != "MediaContainer" or int(root.attrib["size"]) != len(sections):
    sys.exit(1)
for section in sections:
    locations = section.findall("Location")
    if not locations:
        sys.exit(1)
    for location in locations:
        path = posixpath.normpath(location.attrib["path"])
        if "\n" not in path:
            print(path)' 2>/dev/null
}

in_plex() { grep -Fxq "$1" <<< "$paths"; }

add() {
    local name=$1 folder=$2 type=$3 agent=$4 scanner=$5 url
    if in_plex "$folder"; then
        echo "$name is already in Plex ($folder)."
        return
    fi
    # Plex documents this address with /all and "locations", which answers 404.
    url="$base/library/sections?name=${name// /%20}&type=$type&agent=tv.plex.agents.$agent"
    url+="&scanner=${scanner// /%20}&language=en-US&location=$folder"
    plex -X POST -o /dev/null "$url" || fail "Plex refused to add $name."
    paths=$(folders) || fail "Cannot check $name in Plex."
    in_plex "$folder" || fail "Plex did not add $folder."
    echo "Added $name ($folder)."
}

paths=$(folders) || fail 'Cannot read the Plex libraries.'
movies=/srv/media/movies
tv=/srv/media/tv
if [[ ${1-} == --check ]]; then
    in_plex "$movies" && in_plex "$tv" || fail 'Plex is missing one or both folders.'
    echo 'Both folders are in Plex.'
    exit 0
fi
add Movies "$movies" 1 movie 'Plex Movie'
add 'TV Shows' "$tv" 2 series 'Plex TV Series'
