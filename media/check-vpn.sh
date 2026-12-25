#!/bin/bash
# Checks that the media apps can only reach the internet through NordVPN.
#
#   ./check-vpn.sh           check the locks and compare addresses
#   ./check-vpn.sh --drop    also break the VPN and check that nothing gets out
set -uo pipefail
cd "$(dirname "$0")" || exit 1
source ./stack.sh || exit 1
tested=config/.vpn-tested
if [[ ${1:-} == --drop ]]; then rm -f "$tested" || exit 1; fi

APPS=(seerr radarr sonarr prowlarr qbittorrent bazarr)
IMAGE=$(sudo docker compose config --images vpn)
failed=0

pass() { echo "pass  $1"; }
fail() { echo "FAIL  $1"; failed=1; rm -f "$tested" || exit 1; }

# wget's own time limit does not cover a connection that never opens.
in_vpn() { sudo docker compose exec -T vpn timeout 10 "$@" 2> /dev/null; }
is_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# Each running process, because the settings can look right after a restart while
# an app is still attached to the old network.
network_of() {
    local id pid
    id=$(sudo docker compose ps -q --status running "$1") || return 1
    [[ -n $id ]] || { echo stopped; return; }
    pid=$(sudo docker inspect -f '{{.State.Pid}}' "$id") && sudo readlink "/proc/$pid/ns/net"
}
vpn_network=$(network_of vpn) || vpn_network=
[[ $vpn_network != stopped ]] || vpn_network=
shared=0
for app in "${APPS[@]}"; do
    if ! network=$(network_of "$app"); then
        fail "could not check $app's network. Run it again"
    elif [[ $network == stopped ]]; then
        echo "skip  $app is not running"
    elif [[ -n $vpn_network && $network == "$vpn_network" ]]; then
        shared=$((shared + 1))
    else
        fail "$app is not on the VPN's network. Run: sudo docker compose up -d --force-recreate"
    fi
done
[[ $shared -gt 0 ]] && pass "$shared running apps have no network of their own"

# A container on the same network without the VPN stands in for an app that starts
# too early, or a VPN container that lets something through.
probe() { sudo docker run --rm --network media_media --entrypoint sh "$IMAGE" -c "$1" 2> /dev/null; }
refused() { sudo iptables -w -nvxL MEDIA-VPN 2> /dev/null | awk '$3 == "REJECT" { print $1 }'; }
outside=$(probe '
    (timeout 5 nc -w 3 1.1.1.1 443 < /dev/null && echo out) &
    (timeout 5 nslookup example.com 1.1.1.1 > /dev/null && echo out) &
    wait
    echo tested')
if [[ $outside == *out* ]]; then
    fail 'the VM firewall let something out without the VPN'
elif [[ $outside != tested ]]; then
    fail 'could not test the VM firewall'
else
    pass 'the VM firewall blocks web and DNS traffic outside the VPN'
fi
# The VPN's own port is open to NordVPN's servers only. 1.1.1.1 is not one of them.
before=$(refused)
probe 'echo test | timeout 2 nc -u -w 1 1.1.1.1 51820' > /dev/null
if [[ -n $before && $(refused) -gt $before ]]; then
    pass "the VPN's port is open to NordVPN's servers only"
else
    fail "the VPN's port is open to other servers, or could not be tested"
fi
if [[ $(sudo docker network inspect media_media -f '{{.EnableIPv6}}' 2> /dev/null) == false ]]; then
    pass 'the apps have no IPv6'
else
    fail "the apps' network has IPv6, which the firewall does not cover"
fi

home=$(curl -q -4 -sf -m 8 https://api.ipify.org) || home=
away=
for _ in {1..15}; do
    away=$(in_vpn wget -qO- -T 6 https://api.ipify.org) && is_ipv4 "$away" && break
    away=
    sleep 3
done
if ! is_ipv4 "$home"; then
    fail 'could not look up the home address to compare with'
elif [[ -z $away ]]; then
    fail 'the apps cannot reach the internet: the VPN is not connected'
elif [[ $home == "$away" ]]; then
    fail 'the apps use the home address'
else
    pass 'the apps use a different address from home'
fi
# Prints what gets through. By number and by name, because a broken lookup alone would
# look like a block. The name is new each time, so that a remembered answer does not
# count. It does not exist, and DNS servers say so in one of two ways. Both run at
# once, because the VPN program soon notices a broken connection and repairs it.
reach='
    (timeout 5 nc -w 3 1.1.1.1 443 < /dev/null && echo web) &
    (timeout 5 nslookup "$1" | grep -qE "NXDOMAIN|^Non-authoritative answer" && echo DNS) &
    wait'
break_vpn='ip link set tun0 down && echo broken'
still_broken='if [ -z "$(ip link show tun0 up)" ]; then echo still broken; fi'
new_name() { echo "check$RANDOM$RANDOM.example.com"; }

if [[ ${1:-} == --drop ]]; then
    working=$(in_vpn sh -c "$reach" sh "$(new_name)")
    if [[ $working != *web* || $working != *DNS* ]]; then
        fail 'the drop test needs a working VPN first'
        exit 1
    fi
    result=$(in_vpn sh -c "$break_vpn; $reach; $still_broken" sh "$(new_name)")
    if [[ $result == *web* || $result == *DNS* ]]; then
        fail 'something got out while the VPN was down'
    elif [[ $result != broken*'still broken' ]]; then
        fail 'the VPN did not stay down, so the test proves nothing. Run it again'
    else
        pass 'web and DNS traffic were blocked while the VPN was down'
    fi
    # Nothing is restarted here, so paused downloads stay paused.
    back=
    give_up=$((SECONDS + 120))
    while [[ $SECONDS -lt $give_up ]]; do
        back=$(in_vpn wget -qO- -T 6 https://api.ipify.org) && is_ipv4 "$back" && break
        back=
        sleep 3
    done
    if [[ -n $back && $back != "$home" ]]; then
        pass 'the VPN repaired itself'
    else
        fail 'the VPN did not come back. Run: sudo docker compose up -d --force-recreate'
    fi
fi

# Each command that in_vpn runs leaves a helper in the VPN container, which ends up to a
# second later. If they stay behind, they fill the container in about a day and its
# health check fails. One that just ended is not a problem, so look more than once.
cleared=
pid=$(sudo docker inspect -f '{{.State.Pid}}' "$(sudo docker compose ps -q vpn)" 2> /dev/null)
if in_vpn true; then
    for _ in {1..5}; do
        sleep 2
        # Nothing is left behind in a container that is gone, either.
        if ps -eo pid=,ppid=,stat= | awk -v vpn="$pid" '
            $1 == vpn && $3 !~ /^Z/ { running = 1 }
            $2 == vpn && $3 ~ /^Z/ { left = 1 }
            END { exit !running || left }'; then
            cleared=yes
            break
        fi
    done
fi
if [[ -n $cleared ]]; then
    pass 'the VPN container clears finished commands away'
else
    fail 'finished commands stay in the VPN container and will fill it, or could not be checked'
fi

if [[ ${1:-} == --drop && $failed == 0 ]]; then
    write_stamp "$tested" sha256sum compose.yaml firewall.sh check-vpn.sh || exit 1
fi
exit "$failed"
