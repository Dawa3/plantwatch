#!/usr/bin/env bash
# Same probe set for every condition: 50 pings, 5 s iperf3, N reads on one keep-alive TLS
# connection, 30 reads on new TCP+TLS connections. Raw output + summary.json per label.
set -uo pipefail
L=${1:?usage: pw_measure.sh baseline|sdn_bypass|sdn_nfv}; N=${N:-100}
EV="${EV:-evidence/G_sdn_nfv}/$L"; mkdir -p "$EV"
P="ip netns exec pw-plant"; A="ip netns exec pw-api"
API=10.14.2.10; URL="https://$API:8443/machines/${MACHINE:-M01}"
snap(){
  if ovs-vsctl br-exists pw-sdn 2>/dev/null; then
    ovs-ofctl -O OpenFlow13 dump-flows pw-sdn > "$EV/flows_$1.txt"
    ip netns exec pw-vnf nft list counters > "$EV/vnf_counters_$1.txt" 2>&1
    curl -s 127.0.0.1:8181/policy > "$EV/controller_policy_$1.json" || true
  fi
  ip netns exec pw-r2 nft list counters > "$EV/r2_counters_$1.txt" 2>&1 || true
}
snap before
echo "[$L] ping x50";  $P ping -c 50 -i 0.2 -q $API > "$EV/ping.txt"
echo "[$L] iperf3 5 s"
$A ss -ltn | grep -q ':5201 ' || $A iperf3 -s -D -p 5201
sleep 0.5; $P iperf3 -c $API -p 5201 -t 5 -J > "$EV/iperf3.json"
echo "[$L] $N keep-alive reads"
args=(); for i in $(seq "$N"); do args+=(-o /dev/null "$URL"); done
$P curl -sk --max-time 30 -w '%{http_code} %{time_total}\n' "${args[@]}" > "$EV/read_keepalive.txt"
echo "[$L] 30 new TCP+TLS reads"
for i in $(seq 30); do $P curl -sk --max-time 5 -o /dev/null -w '%{http_code} %{time_total}\n' "$URL"; done > "$EV/read_new_tls.txt"
snap after
python3 - "$EV" "$L" <<'PY'
import json, re, sys, pathlib, statistics as st
ev, label = pathlib.Path(sys.argv[1]), sys.argv[2]
out = {'label': label}
t = (ev / 'ping.txt').read_text()
m = re.search(r'([\d.]+)% packet loss', t); out['ping_loss_pct'] = float(m.group(1)) if m else None
m = re.search(r'= ([\d.]+)/([\d.]+)/([\d.]+)/([\d.]+) ms', t)
out['rtt_avg_ms'], out['rtt_mdev_ms'] = (float(m.group(2)), float(m.group(4))) if m else (None, None)
try:
    j = json.loads((ev / 'iperf3.json').read_text())
    out['tcp_mbps'] = round(j['end']['sum_received']['bits_per_second'] / 1e6, 1)
    out['tcp_retrans'] = j['end']['sum_sent'].get('retransmits')
except Exception:
    out['tcp_mbps'] = out['tcp_retrans'] = None
def lat(name):
    rows = [l.split() for l in (ev / name).read_text().splitlines() if l.strip()]
    ok = sorted(float(r[1]) * 1000 for r in rows if len(r) == 2 and r[0].startswith('2'))
    pct = lambda p: round(ok[min(len(ok) - 1, int(p * len(ok)))], 2) if ok else None
    return {'sent': len(rows), 'ok': len(ok), 'p50_ms': round(st.median(ok), 2) if ok else None,
            'p95_ms': pct(0.95), 'p99_ms': pct(0.99)}
out['read_keepalive'] = lat('read_keepalive.txt')
out['read_new_tls'] = lat('read_new_tls.txt')
def ctr(p):
    f = ev / p
    return {n: int(k) for n, k, _ in re.findall(r'counter (\S+) \{\s*packets (\d+) bytes (\d+)', f.read_text())} if f.exists() else None
b, a = ctr('vnf_counters_before.txt'), ctr('vnf_counters_after.txt')
if b and a:
    out['vnf_packets_delta'] = {k: a[k] - b.get(k, 0) for k in a}
(ev / 'summary.json').write_text(json.dumps(out, indent=2))
print(json.dumps(out, indent=2))
PY
