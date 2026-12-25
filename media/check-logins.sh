#!/bin/bash
# Checks that nobody can open the media apps without a login, and that the apps send
# visitors from Tailscale to an https:// login page. Seerr is not here, because it
# always needs a sign-in.
set -uo pipefail
cd "$(dirname "$0")" || exit 2
source ./stack.sh || exit 2

failed=0

pass() { echo "pass  $1"; }
missing() { echo "FAIL  $1 has no login. Run ./set-logins.sh"; failed=1; }
unknown() {
    echo "FAIL  could not check $1"
    if (( failed == 0 )); then failed=2; fi
}

# Through the private network, like the dashboard. At localhost, qBittorrent needs
# no password.
network=$(sed -n 's/^PRIVATE_NETWORK=//p' .env) || exit 2
if [[ -z $network ]] || ! address=$(ip -4 -j addr show to "$network" 2> /dev/null |
    jq -er 'first(.[].addr_info[]?.local) // empty') || [[ -z $address ]]; then
    echo 'check-logins.sh: no private network. Run bash setup.sh first' >&2
    exit 2
fi

# Prints nothing if the answer did not arrive in full.
get() {
    local answer
    answer=$(curl -q --noproxy '*' -s -m 10 "$@") && echo "$answer"
}

# Tailscale takes HTTPS only, and says so in this header. An app that ignores it sends
# visitors to a login page at http://, which fails.
for app in Radarr:7878 Sonarr:8989 Prowlarr:9696; do
    url=http://$address:${app#*:}/
    app=${app%:*}
    case $(get -o /dev/null -w '%{http_code} %{redirect_url}' -H 'X-Forwarded-Proto: https' "$url") in
        '302 https://'*/login*) pass "$app needs a login, at an https:// address for Tailscale" ;;
        '302 http://'*/login*) echo "WARN  $app needs a login, but Tailscale refuses its http:// address. Run bash setup.sh" ;;
        200*) missing "$app" ;;
        *) unknown "$app" ;;
    esac
done

# With basic authentication, Bazarr refuses the page itself.
case $(get -w '\n%{http_code}' "http://$address:6767/" | grep -oE '"authType": *[^,}]*|^401$') in
    401 | *'"form"' | *'"oidc"') pass 'Bazarr needs a login' ;;
    *null | *'""') missing Bazarr ;;
    *) unknown Bazarr ;;
esac

case $(get -o /dev/null -w '%{http_code}' "http://$address:8080/api/v2/app/version") in
    403) pass 'qBittorrent needs a login' ;;
    200) missing qBittorrent ;;
    *)
        if read_downloads && [[ $downloads == created || $downloads == exited ]]; then
            echo 'skip  qBittorrent is paused'
        else
            unknown qBittorrent
        fi
        ;;
esac

exit "$failed"
