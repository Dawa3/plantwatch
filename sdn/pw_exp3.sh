#!/usr/bin/env bash
#   A  SDN policy change : quarantine the plant client at the switch, then release it
#   B  NFV policy change : add the plant client to the VNF blocklist, then remove it
#   C  VNF failure       : unplug the VNF's inside port for 4 s while pinging every 50 ms;
#                          controller detects it and fails open (bypass) or secure (drop)
set -uo pipefail
FAIL=${1:-open}; EVR="${EV:-evidence/G_sdn_nfv}"; EV="$EVR/exp3"; mkdir -p "$EV"
CTL=http://127.0.0.1:8181; LOG="$EVR/controller.log"
P="ip netns exec pw-plant"; O="ip netns exec pw-ops"; V="ip netns exec pw-vnf"
API=10.14.2.10; H="https://$API:8443/health"; PLANT=10.14.1.10
probe(){ $1 curl -sk --max-time 2 -o /dev/null -w '%{http_code}' "$H"; }
ts(){ date +%s.%N; }
curl -sf $CTL/policy >/dev/null || { echo "controller not running: sudo python3 sdn/pw_sdnctl.py"; exit 1; }
curl -s -X PUT $CTL/mode/steer >/dev/null; curl -s -X PUT $CTL/fail/$FAIL >/dev/null

if [[ $FAIL == open ]]; then
{
echo "== A. SDN policy change: quarantine plant ($PLANT) at the switch =="
echo "before   plant=$(probe "$P") ops=$(probe "$O")"
echo "install  $(curl -s -o /dev/null -w '%{time_total}' -X PUT $CTL/quarantine/$PLANT) s (REST call incl. flow install)"
echo "during   plant=$(probe "$P") ops=$(probe "$O")"
ovs-ofctl -O OpenFlow13 dump-flows pw-sdn | grep 0x5df1
curl -s -X DELETE $CTL/quarantine/$PLANT >/dev/null
echo "released plant=$(probe "$P") ops=$(probe "$O")"
echo
echo "== B. NFV policy change: blocklist plant in the VNF =="
$V nft list counter inet pw_vnf c_blocklisted
$V nft add element inet pw_vnf blocklist "{ $PLANT }"
echo "during   plant=$(probe "$P") ops=$(probe "$O")"
$V nft list counter inet pw_vnf c_blocklisted
$V nft delete element inet pw_vnf blocklist "{ $PLANT }"
echo "released plant=$(probe "$P") ops=$(probe "$O")"
} 2>&1 | tee "$EV/AB_policy_change.txt"
fi

echo "== C. VNF failure, fail-$FAIL =="
PING="$EV/C_ping_$FAIL.txt"; EVT="$EV/C_events_$FAIL.txt"; HP="$EV/C_health_$FAIL.txt"; : > "$EVT"
$P ping -D -i 0.05 -c 240 $API > "$PING" & PING_PID=$!
( for i in $(seq 100); do echo "$(ts) $(probe "$P")"; sleep 0.1; done ) > "$HP" & HP_PID=$!
sleep 3; echo "$(ts) FAULT"  >> "$EVT"; ip link set s1-vin down
sleep 4; echo "$(ts) REPAIR" >> "$EVT"; ip link set s1-vin up
wait $PING_PID $HP_PID
python3 - "$PING" "$EVT" "$HP" "$LOG" "$FAIL" <<'PY' | tee "$EV/C_result_$FAIL.json"
import json, re, sys
ping, evt, hp, log, mode = sys.argv[1:6]
recv = {int(m.group(1)) for l in open(ping) if 'bytes from' in l for m in [re.search(r'icmp_seq=(\d+)', l)] if m}
sent, runs, cur = 240, [], []
for s in range(1, sent + 1):
    if s in recv:
        if cur: runs.append(cur); cur = []
    else:
        cur.append(s)
if cur: runs.append(cur)
E = {l.split()[1]: float(l.split()[0]) for l in open(evt) if l.strip()}
C = [json.loads(l) for l in open(log) if l.strip()]
after = lambda ev, t: next((c['ts'] for c in C if c['event'] == ev and c['ts'] >= t - 0.05), None)
down, up = after('vnf_down', E['FAULT']), after('vnf_up', E['REPAIR'])
Hs = [l.split() for l in open(hp) if l.strip()]
print(json.dumps({'fail_mode': mode, 'pings_sent': sent, 'pings_lost': sent - len(recv),
    'outages': [{'seq': f'{r[0]}-{r[-1]}', 'lost': len(r), 'approx_ms': len(r) * 50} for r in runs],
    'detect_fault_ms': round((down - E['FAULT']) * 1000) if down else None,
    'detect_repair_ms': round((up - E['REPAIR']) * 1000) if up else None,
    'health_probes': len(Hs), 'health_failed': sum(1 for h in Hs if h[-1] != '200')}, indent=2))
PY
curl -s -X PUT $CTL/fail/open >/dev/null
