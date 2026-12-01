#!/usr/bin/env bash
# Insert an SDN switch (Open vSwitch) and a firewall VNF into the PlantWatch application
# segment (pw-r2 <-> pw-api). IPs, MACs and the pw-r2 nftables policy are preserved.
set -euo pipefail
BR=pw-sdn; R2NS=pw-r2; R2IF=r2-app; R2IP=10.14.2.1/24
APINS=pw-api; APIIP=10.14.2.10; VNFNS=pw-vnf; PLANTNS=pw-plant
HERE="$(cd "$(dirname "$0")" && pwd)"
EV="${EV:-$HERE/../evidence/G_sdn_nfv}"; mkdir -p "$EV"
die(){ echo "ERROR: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run with sudo"
for c in ovs-vsctl ovs-ofctl nft ethtool iperf3 curl; do command -v $c >/dev/null || die "missing $c"; done
ip netns list | grep -qw $R2NS || die "PlantWatch lab is not running (sudo make up)"
if ip netns list | grep -qw $VNFNS; then die "already up (sudo bash sdn/sdn_down.sh first)"; fi
ip -n $R2NS link show $R2IF >/dev/null 2>&1 || die "$R2IF not in $R2NS; interfaces: $(ip -n $R2NS -o link | awk -F': ' '{print $2}' | tr '\n' ' ')"

# --- Open vSwitch: kernel datapath if the module exists, else userspace (WSL2) ---
CTL=/usr/share/openvswitch/scripts/ovs-ctl
pgrep -x ovsdb-server >/dev/null || $CTL --no-ovs-vswitchd start --system-id=random
pgrep -x ovs-vswitchd >/dev/null || $CTL --no-ovsdb-server start --system-id=random >/dev/null 2>&1 \
  || ovs-vswitchd --pidfile --detach --log-file
sleep 1; ovs-vsctl --timeout=10 show >/dev/null || die "Open vSwitch did not start"
if modprobe openvswitch 2>/dev/null; then DP=system; else DP=netdev; fi

# --- record what we are about to rewire ---
APIIF=$(ip -n $APINS -o -4 addr show | awk -v a="$APIIP/" 'index($4,a)==1{print $2; exit}')
[[ -n $APIIF ]] || die "no interface with $APIIP in $APINS"
mac(){ ip -n "$1" -o link show "$2" | sed -n 's/.*link\/ether \([0-9a-f:]*\).*/\1/p'; }
R2MAC=$(mac $R2NS $R2IF); APIMAC=$(mac $APINS "$APIIF")
ip -n $APINS route show | grep -v 'proto kernel' > /run/pw-sdn.api_routes || true
ip netns exec $R2NS nft list ruleset > /run/pw-sdn.r2.nft
printf '%s\n' BR=$BR R2NS=$R2NS R2IF=$R2IF R2IP=$R2IP R2MAC=$R2MAC APINS=$APINS \
  APIIF=$APIIF APIIP=$APIIP APIMAC=$APIMAC VNFNS=$VNFNS DP=$DP > /run/pw-sdn.state

# --- the SDN switch: fail_mode=secure => no forwarding unless the controller installs flows ---
ovs-vsctl --may-exist add-br $BR -- set bridge $BR datapath_type=$DP fail_mode=secure protocols=OpenFlow13
ovs-ofctl -O OpenFlow13 del-flows $BR

plug(){ # ns ifname mac ofport switch-side-name
  local ns=$1 ifn=$2 mac=$3 port=$4 sw=$5 tmp="pwt$4"
  ip link add "$tmp" type veth peer name "$sw"
  ip link set "$tmp" netns "$ns"; ip -n "$ns" link set "$tmp" name "$ifn"
  [[ -n $mac ]] && ip -n "$ns" link set "$ifn" address "$mac"
  ip -n "$ns" link set "$ifn" up; ip link set "$sw" up
  ovs-vsctl add-port $BR "$sw" -- set Interface "$sw" ofport_request=$port
  if [[ $DP == netdev ]]; then   # userspace datapath needs full checksums on veth
    ethtool -K "$sw" tx off >/dev/null 2>&1 || true
    ip netns exec "$ns" ethtool -K "$ifn" tx off >/dev/null 2>&1 || true
  fi
}

# --- rewire r2 <-> API through the switch (port 1 = r2, port 2 = API) ---
ip -n $R2NS link del $R2IF
plug $R2NS $R2IF "$R2MAC" 1 s1-r2
ip -n $R2NS addr add $R2IP dev $R2IF
plug $APINS "$APIIF" "$APIMAC" 2 s1-api
ip -n $APINS addr add $APIIP/24 dev "$APIIF"
while read -r rt; do [[ -n $rt ]] && ip -n $APINS route replace $rt 2>/dev/null || true; done < /run/pw-sdn.api_routes
{ echo 'flush ruleset'; cat /run/pw-sdn.r2.nft; } | ip netns exec $R2NS nft -f -

# --- the VNF: L3 bump-in-the-wire firewall (port 3 = in, port 4 = out). vnf-in wears the
# API's MAC, vnf-out wears r2's MAC, and proxy ARP answers for the far side, so r2 and the
# API see no MAC/IP change whether the controller steers through the VNF or bypasses it.
ip netns add $VNFNS; ip -n $VNFNS link set lo up
plug $VNFNS vnf-in  "$APIMAC" 3 s1-vin
plug $VNFNS vnf-out "$R2MAC"  4 s1-vout
V="ip netns exec $VNFNS"
$V sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
for i in vnf-in vnf-out; do
  $V sysctl -qw net.ipv4.conf.$i.proxy_arp=1 net.ipv4.conf.$i.rp_filter=0 \
               net.ipv4.conf.$i.send_redirects=0 net.ipv4.neigh.$i.proxy_delay=0
done
ip -n $VNFNS addr add 10.14.2.253/32 dev vnf-in
ip -n $VNFNS addr add 10.14.2.254/32 dev vnf-out
ip -n $VNFNS route add 10.14.2.1/32 dev vnf-in
ip -n $VNFNS route add 10.14.2.10/32 dev vnf-out
for n in 10.14.0.0/30 10.14.1.0/24 10.14.3.0/24 10.14.4.0/24; do
  ip -n $VNFNS route add $n via 10.14.2.1 dev vnf-in onlink
done
$V sysctl -qw net.ipv6.conf.all.disable_ipv6=1 || true
$V nft -f "$HERE/vnf_firewall.nft"

# --- start in bypass so the lab works before the controller connects ---
ovs-ofctl -O OpenFlow13 replace-flows $BR - <<'EOF'
priority=0,actions=drop
cookie=0x5df0,priority=100,in_port=1,actions=output:2
cookie=0x5df0,priority=100,in_port=2,actions=output:1
EOF
sleep 1
ovs-vsctl show > "$EV/ovs_show.txt"; ovs-ofctl -O OpenFlow13 dump-ports-desc $BR > "$EV/ports_desc.txt"
if ip netns exec $PLANTNS ping -c 3 -W 1 -q $APIIP >/dev/null; then echo "OK: plant reaches API through $BR (datapath=$DP)"
else echo "WARN: plant cannot reach API yet - check 'ovs-ofctl -O OpenFlow13 dump-flows $BR'"; fi
echo "Next: sudo python3 sdn/pw_sdnctl.py"
