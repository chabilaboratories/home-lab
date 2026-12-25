#!/bin/bash
# Lets the app be reached only over the private network inside the PC. setup.sh installs
# this, and Docker runs it before it starts anything.
#
#   firewall.sh CARD ADDRESS
#
# Publishing the port on the private address is not enough. Linux takes packets for any of
# its addresses on any card, so a device at home could send them to the VM's home card. It
# would skip Tailscale, and could then claim to be anyone.
set -euo pipefail

card=$1
address=$2

# In one step, so that a second run never leaves the port open for a moment.
iptables-restore -w --noflush << RULES
*raw
:BOOKS - [0:0]
-A BOOKS -i $card -j RETURN
-A BOOKS -i lo -j RETURN
-A BOOKS -j DROP
COMMIT
RULES
# Docker changes where these packets go, so stop them before that.
rule=(PREROUTING -p tcp -d "$address" --dport 8083 -j BOOKS)
iptables -w -t raw -C "${rule[@]}" 2> /dev/null || iptables -w -t raw -I "${rule[@]}"
