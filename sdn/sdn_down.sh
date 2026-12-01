#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
source /run/pw-sdn.state
pkill -f pw_sdnctl.py 2>/dev/null || true
ip netns exec $R2NS nft list ruleset > /tmp/pw_r2.nft
ovs-vsctl --if-exists del-br $BR
for i in s1-r2 s1-api s1-vin s1-vout; do ip link del "$i" 2>/dev/null || true; done
ip netns del $VNFNS 2>/dev/null || true
ip link add pwt1 type veth peer name pwt2
ip link set pwt1 netns $R2NS;  ip -n $R2NS link set pwt1 name $R2IF;  ip -n $R2NS link set $R2IF address $R2MAC
ip link set pwt2 netns $APINS; ip -n $APINS link set pwt2 name $APIIF; ip -n $APINS link set $APIIF address $APIMAC
ip -n $R2NS link set $R2IF up; ip -n $APINS link set $APIIF up
ip -n $R2NS addr add $R2IP dev $R2IF; ip -n $APINS addr add $APIIP/24 dev $APIIF
while read -r rt; do [[ -n $rt ]] && ip -n $APINS route replace $rt 2>/dev/null || true; done < /run/pw-sdn.api_routes
{ echo 'flush ruleset'; cat /tmp/pw_r2.nft; } | ip netns exec $R2NS nft -f -
ip netns exec pw-plant ping -c 3 -W 1 -q $APIIP >/dev/null && echo "OK: original direct link restored"
