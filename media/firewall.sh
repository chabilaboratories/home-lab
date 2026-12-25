#!/bin/bash
# Lets the media apps send nothing to the internet except the VPN connection.
#
# The vpn container has its own firewall. This one is separate, so a fault in that
# container, or an app that starts before it is ready, still cannot get out.
# setup.sh makes Docker run it every time, before any container starts.
set -euo pipefail

SUBNET=172.30.0.0/24               # Also in compose.yaml
SERVERS=/etc/media-vpn-servers     # NordVPN's addresses, written by setup.sh

# Only NordVPN's own servers are allowed. Without the list, nothing is. The new list
# replaces the old one in one step.
{
    echo 'create media-vpn-servers hash:ip'
    echo 'create media-vpn-new hash:ip'
    echo 'flush media-vpn-new'
    if [[ -f $SERVERS ]]; then sed 's/^/add media-vpn-new /' "$SERVERS"; fi
    echo 'swap media-vpn-new media-vpn-servers'
    echo 'destroy media-vpn-new'
} | ipset -exist restore

# The private ranges are for answers to devices that opened one of the apps. This
# replaces the rules in one step too, so there is never a moment without them.
iptables-restore -w --noflush << 'EOF'
*filter
:MEDIA-VPN - [0:0]
-A MEDIA-VPN -p udp --dport 51820 -m set --match-set media-vpn-servers dst -j RETURN
-A MEDIA-VPN -d 10.0.0.0/8 -m conntrack --ctstate ESTABLISHED --ctdir REPLY -j RETURN
-A MEDIA-VPN -d 172.16.0.0/12 -m conntrack --ctstate ESTABLISHED --ctdir REPLY -j RETURN
-A MEDIA-VPN -d 192.168.0.0/16 -m conntrack --ctstate ESTABLISHED --ctdir REPLY -j RETURN
-A MEDIA-VPN -d 100.64.0.0/10 -m conntrack --ctstate ESTABLISHED --ctdir REPLY -j RETURN
-A MEDIA-VPN -j REJECT
COMMIT
EOF

# Docker shares this chain with others, so add to it and leave the rest alone. This
# rule has to be first, because one before it could let the apps out.
iptables -w -N DOCKER-USER 2> /dev/null || true
if [[ $(iptables -w -S DOCKER-USER 1) != "-A DOCKER-USER -s $SUBNET ! -d $SUBNET -j MEDIA-VPN" ]]; then
    iptables -w -I DOCKER-USER 1 -s "$SUBNET" ! -d "$SUBNET" -j MEDIA-VPN
fi
