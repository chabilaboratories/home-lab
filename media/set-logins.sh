#!/bin/bash
# Set one login in the five apps, then try it once in each.
set +x
set +a
set -Eeuo pipefail
cd "$(dirname "$0")"

fail() { echo "set-logins.sh: $1" >&2; exit 1; }
[[ -f .env ]] || fail 'Run bash setup.sh first.'
qb=$(sudo docker compose ps -q --status running qbittorrent)
[[ -n $qb ]] || fail 'Press Resume in the dashboard first.'
source .env
unset password again
echo 'This replaces the current logins for qBittorrent, Radarr, Sonarr, Prowlarr and Bazarr.'
echo 'Use at least three characters for the name. Start with a lower-case letter. Use only a-z, 0-9, - and _.'
echo 'Bazarr reserves true, false, null and undefined.'
echo 'Use at least 12 characters for the password, including one that is not whitespace.'
while :; do
    printf 'New user name: ' >&2
    IFS= read -r user || exit 1
    user=${user%$'\r'}
    if (( ${#user} < 3 )); then
        echo 'The name needs at least three characters.' >&2
    elif ! LC_ALL=C grep -q '^[a-z]' <<< "$user"; then
        echo 'Start the name with a lower-case letter from a to z.' >&2
    elif ! LC_ALL=C grep -Eq '^[a-z0-9_-]+$' <<< "$user"; then
        echo 'Only a-z, 0-9, - and _ are allowed in the name.' >&2
    elif [[ $user == true || $user == false || $user == null || $user == undefined ]]; then
        echo 'Bazarr treats this name as a setting. Choose another name.' >&2
    else
        break
    fi
done

while :; do
    printf 'New password: ' >&2
    IFS= read -rs password || exit 1
    echo >&2
    password=${password%$'\r'}
    if (( ${#password} < 12 )); then
        echo 'Use at least 12 characters for the password.' >&2
    elif [[ ! $password =~ [^[:space:]] ]]; then
        echo 'The password cannot be all spaces.' >&2
    else
        printf 'Type it again: ' >&2
        IFS= read -rs again || exit 1
        echo >&2
        [[ $password == "${again%$'\r'}" ]] && break
        echo 'The passwords do not match.' >&2
    fi
done
unset again

address=$(ip -4 -j addr show to "$PRIVATE_NETWORK" | jq -er 'first(.[].addr_info[]?.local)')
[[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail 'Cannot find the private address.'
bazarr=$(python3 -c 'import yaml
print(yaml.safe_load(open("config/bazarr/config/config.yaml"))["auth"]["apikey"])' 2>/dev/null) ||
    fail 'Cannot read the Bazarr key.'
[[ -n $bazarr && $bazarr != None ]] || fail 'Bazarr has no key yet.'

# Only builtins see the password as an argument. Do not export it, put it
# in a here-string (Bash can use a file), or let curl read a .curlrc.
request() { curl -q --noproxy '*' -s -m 30 "$@"; }
api() {
    request -K <(printf 'header = "X-Api-Key: %s"\n' "$1") "${@:2}"
}

set_host() {
    local app=$1 key=$2 url=http://127.0.0.1:$3/config/host config code
    config=$(api "$key" -f "$url") || fail "Cannot read $app settings."
    code=$(
        { printf '%s\n' "$password"; printf '%s' "$config"; } |
            python3 -c 'import json, sys
password = sys.stdin.readline().rstrip("\n")
host = json.load(sys.stdin)
if host["id"] != 1:
    sys.exit(1)
host.update(authenticationMethod="forms", authenticationRequired="enabled",
            username=sys.argv[1], password=password, passwordConfirmation=password)
json.dump(host, sys.stdout)' "$user" 2>/dev/null |
            api "$key" -X PUT -H 'Content-Type: application/json' --data-binary @- \
                -o /dev/null -w '%{http_code}' "$url/1"
    ) || fail "Could not save the login in $app."
    [[ $code == 2?? ]] || fail "$app refused the login settings."
}

# Form values can contain spaces, ampersands and quotes.
form() {
    printf '%s' "$password" | python3 -c 'import sys, urllib.parse
prefix = sys.argv[2]
fields = {prefix+"username": sys.argv[1], prefix+"password": sys.stdin.read()}
if prefix:
    fields[prefix+"type"] = "form"
sys.stdout.write(urllib.parse.urlencode(fields))' "$user" "${1-}" 2>/dev/null
}

# qBittorrent always asks for a password. Set it first so an interrupted
# first install still has a missing login that check-logins.sh can detect.
# Only the loopback client inside the VPN can set preferences without a
# password. Wait for a new salted hash, even on a repeat run.
saved_hash() { sed -n 's/^Password_PBKDF2=//p' config/qbittorrent/qBittorrent/qBittorrent.conf; }
old=$(saved_hash)
code=$(printf '%s' "$password" | python3 -c 'import json, sys
json.dump(dict(web_ui_username=sys.argv[1], web_ui_password=sys.stdin.read()), sys.stdout)' "$user" 2>/dev/null |
    sudo docker exec -i "$qb" curl -q --noproxy '*' -s -m 30 -o /dev/null -w '%{http_code}' \
        --data-urlencode json@- http://127.0.0.1:8080/api/v2/app/setPreferences) ||
    fail 'Cannot set the qBittorrent login.'
[[ $code == 200 || $code == 204 ]] || fail 'qBittorrent refused the login settings.'
for _ in {1..20}; do
    saved=$(saved_hash)
    if [[ -n $saved && $saved != "$old" ]]; then break; fi
    sleep 1
done
[[ -n $saved && $saved != "$old" ]] || fail 'qBittorrent did not save the password.'
unset saved old

set_host Radarr "$RADARR_KEY" 7878/api/v3
set_host Sonarr "$SONARR_KEY" 8989/api/v3
set_host Prowlarr "$PROWLARR_KEY" 9696/api/v1
code=$(form settings-auth- | api "$bazarr" --data-binary @- -o /dev/null \
    -w '%{http_code}' http://127.0.0.1:6767/api/system/settings) || fail 'Cannot reach Bazarr.'
[[ $code == 204 ]] || fail 'Bazarr refused the login settings.'

# No API key, cookies, retries or redirect following. qBittorrent bans a
# client after five failures and trusts loopback without checking a password.
verify() {
    local app=$1 url=http://$address:$2 expected=$3 result
    result=$(form | request --data-binary @- -o /dev/null -w '%{http_code} %{redirect_url}' "$url") ||
        fail "Cannot reach $app to check the login."
    [[ $result == "$expected" || ( $app == qBittorrent && $result == '204 ' ) ]] ||
        fail "$app did not accept the new login."
    echo "Signed in to $app."
}
for app in Radarr:7878 Sonarr:8989 Prowlarr:9696; do
    port=${app#*:}
    verify "${app%:*}" "$port/login" "302 http://$address:$port/"
done
verify Bazarr '6767/api/system/account?action=login' '204 '
code=$(request -o /dev/null -w '%{http_code}' "http://$address:8080/api/v2/app/version")
[[ $code == 403 ]] || fail 'Cannot prove the qBittorrent password from this address.'
verify qBittorrent 8080/api/v2/auth/login '200 '
unset password
./check-logins.sh
