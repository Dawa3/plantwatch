#!/usr/bin/env python3
"""Print the Experiment 1 vs 2 comparison table (markdown) from evidence/G_sdn_nfv/*/summary.json."""
import json, pathlib, sys
ev = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else 'evidence/G_sdn_nfv')
S = {l: json.loads((ev / l / 'summary.json').read_text())
     for l in ('baseline', 'sdn_bypass', 'sdn_nfv') if (ev / l / 'summary.json').exists()}
rows = [('Ping RTT avg (ms)', lambda s: s['rtt_avg_ms']), ('Ping RTT mdev (ms)', lambda s: s['rtt_mdev_ms']),
        ('Ping loss (%)', lambda s: s['ping_loss_pct']), ('TCP throughput (Mbit/s)', lambda s: s['tcp_mbps']),
        ('TCP retransmits', lambda s: s['tcp_retrans']),
        ('Read keep-alive p50 (ms)', lambda s: s['read_keepalive']['p50_ms']),
        ('Read keep-alive p95 (ms)', lambda s: s['read_keepalive']['p95_ms']),
        ('Read new TCP+TLS p50 (ms)', lambda s: s['read_new_tls']['p50_ms']),
        ('Read new TCP+TLS p95 (ms)', lambda s: s['read_new_tls']['p95_ms']),
        ('Requests OK', lambda s: f"{s['read_keepalive']['ok'] + s['read_new_tls']['ok']}/"
                                  f"{s['read_keepalive']['sent'] + s['read_new_tls']['sent']}")]
cols, has = list(S), {'baseline', 'sdn_nfv'} <= S.keys()
print('| Measurement | ' + ' | '.join(cols) + (' | SDN+NFV vs baseline |' if has else ' |'))
print('|' + '---|' * (len(cols) + 1 + has))
for name, f in rows:
    vals = []
    for c in cols:
        try: vals.append(f(S[c]))
        except (KeyError, TypeError): vals.append(None)
    line = f'| {name} | ' + ' | '.join('—' if v is None else str(v) for v in vals) + ' |'
    if has:
        b, n = vals[cols.index('baseline')], vals[cols.index('sdn_nfv')]
        num = isinstance(b, (int, float)) and isinstance(n, (int, float)) and b
        line += f' {(n - b) / b * 100:+.1f}% |' if num else ' — |'
    print(line)
for l in ('sdn_bypass', 'sdn_nfv'):
    if l in S and 'vnf_packets_delta' in S[l]:
        print(f'\nVNF counters during {l} (packets):', S[l]['vnf_packets_delta'])
