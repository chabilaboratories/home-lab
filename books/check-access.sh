#!/bin/bash
# Tries requests that must not get into the library: from a pretend device at home, under
# other host names, and changes that name another website as their origin. The pretend device
# has a network card of its own, which goes away at the end.
set -euo pipefail
cd "$(dirname "$0")"

address=$(sed -n 's/^PRIVATE_ADDRESS=//p' .env)
owner=$(< config/.owner)
url=http://$address:8083/api/v1/auth/me
failed=0

result() {
    printf '%s  %s\n' "$1" "$2"
    [[ $1 == pass ]] || failed=1
}
device() { sudo ip netns exec books-check "$@"; }
remove() {
    sudo ip link del books-check 2> /dev/null || true
    sudo ip netns del books-check 2> /dev/null || true
}
reply=$(mktemp)
trap 'remove; rm -f "$reply"' EXIT
remove

sudo ip netns add books-check
sudo ip link add books-check type veth peer name eth0 netns books-check
sudo ip addr add 198.18.0.1/30 dev books-check
sudo ip link set books-check up
device ip addr add 198.18.0.2/30 dev eth0
device ip link set eth0 up
device ip route add default via 198.18.0.1

# Asks as the owner, the way a browser on the PC can. Prints the answer's status, or why
# there was none.
answer() {
    curl --noproxy '*' -s -m 10 -o "$reply" -w '%{http_code}' -H "Tailscale-User-Login: $owner" "$@" || printf ' error %s' "$?"
}
expect() {
    local wanted=$1 what=$2 status
    shift 2
    status=$(answer "$@")
    if [[ $status == "$wanted" ]]; then result pass "$what"; else result FAIL "$what: $status"; fi
}
# This only makes the app count its duplicates again.
change=http://$address:8083/duplicates/invalidate-cache

# Without these, no answer would prove nothing.
expect 200 'the owner gets in' "$url"
jq -e --arg owner "$owner" '.name == $owner' "$reply" > /dev/null || result FAIL 'the app knows the owner'
expect 200 'the owner can change something' -X POST -H 'Host: my-pc.example.ts.net:8083' -H 'Origin: https://my-pc.example.ts.net:8083' "$change"
if device ping -c 1 -W 5 "$address" > /dev/null; then result pass 'the pretend device reaches the VM'; else result FAIL 'the pretend device reaches the VM'; fi

for name in '' admin "$owner"; do
    # The firewall drops the packets, so curl must run out of time (28) without a connection.
    status=$(device curl --noproxy '*' -s -m 5 -o /dev/null -w '%{num_connects}' ${name:+-H "Tailscale-User-Login: $name"} "$url" || printf ' error %s' "$?")
    if [[ $status == '0 error 28' ]]; then result pass "no answer for ${name:-no name}"; else result FAIL "no answer for ${name:-no name}: $status"; fi
done

for name in website.example website.example:8083 "$address.website.example" ts.net a.ts.net.website.example; do
    expect 403 "refused under the name $name" -H "Host: $name" "$url"
done
for origin in https://website.example "https://$address.website.example" null; do
    expect 403 "no change from $origin" -X POST -H "Origin: $origin" "$change"
done
exit "$failed"
