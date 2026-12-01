#!/usr/bin/env python3
"""PlantWatch SDN controller: logically centralized control for the pw-sdn switch.

Southbound : OpenFlow 1.3 to Open vSwitch (flow tables pushed with ovs-ofctl replace-flows)
Northbound : REST/JSON on 127.0.0.1:8181
Policy     : steer the application segment through the firewall VNF, quarantine sources,
             and fail open (bypass) or fail secure (drop) when the VNF fails.
Run from the repo root:  sudo python3 sdn/pw_sdnctl.py [--fail open|secure]
"""
import argparse, ipaddress, json, os, re, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BR, OF = 'pw-sdn', ['-O', 'OpenFlow13']
P_R2, P_API, P_VIN, P_VOUT = 1, 2, 3, 4          # must match sdn_up.sh
VNF_NS = 'pw-vnf'
POLICY, QUAR = 'cookie=0x5df0,', 'cookie=0x5df1,'


def run(*cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


class Controller:
    def __init__(self, fail_mode, log_path):
        self.lock = threading.RLock()
        self.mode, self.fail_mode = 'steer', fail_mode
        self.quarantine = set()
        self.vnf_ok, self.effective, self.installs = None, None, 0
        self.log_path = log_path
        os.makedirs(os.path.dirname(log_path) or '.', exist_ok=True)

    def log(self, event, **kw):
        rec = {'ts': round(time.time(), 3), 'iso': time.strftime('%Y-%m-%dT%H:%M:%S'), 'event': event, **kw}
        line = json.dumps(rec)
        print(line, flush=True)
        with open(self.log_path, 'a') as f:
            f.write(line + '\n')

    def compute(self):
        eff = self.mode
        if self.mode == 'steer' and not self.vnf_ok:
            eff = 'bypass' if self.fail_mode == 'open' else 'blocked'
        flows = ['priority=0,actions=drop']                       # table-miss: default deny
        if eff == 'steer':      # r2 -> VNF -> API and API -> VNF -> r2
            flows += [f'{POLICY}priority=100,in_port={P_R2},actions=output:{P_VIN}',
                      f'{POLICY}priority=100,in_port={P_VOUT},actions=output:{P_API}',
                      f'{POLICY}priority=100,in_port={P_API},actions=output:{P_VOUT}',
                      f'{POLICY}priority=100,in_port={P_VIN},actions=output:{P_R2}']
        elif eff == 'bypass':   # r2 <-> API directly, VNF skipped
            flows += [f'{POLICY}priority=100,in_port={P_R2},actions=output:{P_API}',
                      f'{POLICY}priority=100,in_port={P_API},actions=output:{P_R2}']
        for ip in sorted(self.quarantine):                         # beats every forwarding rule
            flows.append(f'{QUAR}priority=200,ip,in_port={P_R2},nw_src={ip},actions=drop')
        return eff, flows

    def apply(self, reason):
        with self.lock:
            eff, flows = self.compute()
            t0 = time.perf_counter()
            r = run('ovs-ofctl', *OF, 'replace-flows', BR, '-', input='\n'.join(flows) + '\n')
            ms = round((time.perf_counter() - t0) * 1000, 1)
            if r.returncode:
                self.log('install_failed', reason=reason, error=r.stderr.strip())
                return False
            self.effective = eff
            self.installs += 1
            self.log('policy_installed', reason=reason, mode=self.mode, effective=eff,
                     quarantine=sorted(self.quarantine), flows=len(flows), install_ms=ms)
            return True

    def vnf_health(self):
        ports, cur = {}, None
        for line in run('ovs-ofctl', *OF, 'dump-ports-desc', BR).stdout.splitlines():
            m = re.match(r'\s*(\w+)\(([^)]+)\):', line)
            if m:
                cur = m.group(1)
                ports[cur] = ''
            elif cur and line.strip().startswith(('config:', 'state:')):
                ports[cur] += line
        bad = [p for p in (P_VIN, P_VOUT)
               if str(p) not in ports or 'LINK_DOWN' in ports[str(p)] or 'PORT_DOWN' in ports[str(p)]]
        fwd = run('ip', 'netns', 'exec', VNF_NS, 'sysctl', '-n', 'net.ipv4.ip_forward').stdout.strip() == '1'
        return (not bad and fwd), {'down_ports': bad, 'vnf_forwarding': fwd}

    def monitor(self, interval):
        while True:
            ok, detail = self.vnf_health()
            with self.lock:
                if ok != self.vnf_ok:
                    first, self.vnf_ok = self.vnf_ok is None, ok
                    self.log('vnf_up' if ok else 'vnf_down', **detail)
                    self.apply('startup' if first else ('vnf_recovered' if ok else 'vnf_failed'))
            time.sleep(interval)

    def state(self):
        return {'mode': self.mode, 'effective': self.effective, 'vnf_ok': self.vnf_ok,
                'fail_mode': self.fail_mode, 'quarantine': sorted(self.quarantine), 'installs': self.installs}


def handler(ctl):
    class H(BaseHTTPRequestHandler):
        def reply(self, code, obj):
            body = (json.dumps(obj, indent=2) + '\n').encode()
            self.send_response(code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path == '/policy':
                return self.reply(200, ctl.state())
            if self.path == '/flows':
                return self.reply(200, {'flows': run('ovs-ofctl', *OF, 'dump-flows', BR).stdout.splitlines()})
            self.reply(404, {'error': 'GET /policy or /flows'})

        def change(self, method):
            parts = self.path.strip('/').split('/')
            if len(parts) != 2:
                return self.reply(400, {'error': 'bad path'})
            kind, val = parts
            with ctl.lock:
                if method == 'PUT' and kind == 'mode' and val in ('steer', 'bypass'):
                    ctl.mode = val
                elif method == 'PUT' and kind == 'fail' and val in ('open', 'secure'):
                    ctl.fail_mode = val
                elif kind == 'quarantine':
                    try:
                        ipaddress.IPv4Address(val)
                    except ValueError:
                        return self.reply(400, {'error': 'bad IPv4 address'})
                    (ctl.quarantine.add if method == 'PUT' else ctl.quarantine.discard)(val)
                else:
                    return self.reply(400, {'error': 'unknown request'})
                ctl.log('api_request', method=method, path=self.path)
                ok = ctl.apply(f'api {method} {self.path}')
            self.reply(200 if ok else 500, ctl.state())

        def do_PUT(self):
            self.change('PUT')

        def do_DELETE(self):
            self.change('DELETE')
    return H


def main():
    ap = argparse.ArgumentParser(description='PlantWatch SDN controller')
    ap.add_argument('--fail', choices=['open', 'secure'], default='open')
    ap.add_argument('--interval', type=float, default=0.1, help='VNF health poll period (s)')
    ap.add_argument('--port', type=int, default=8181)
    ap.add_argument('--log', default='evidence/G_sdn_nfv/controller.log')
    a = ap.parse_args()
    if os.geteuid():
        raise SystemExit('run with sudo')
    if run('ovs-vsctl', 'br-exists', BR).returncode:
        raise SystemExit(f'bridge {BR} missing: run sdn/sdn_up.sh first')
    ctl = Controller(a.fail, a.log)
    ctl.log('controller_start', fail_mode=a.fail, interval_s=a.interval, rest=f'127.0.0.1:{a.port}')
    threading.Thread(target=ctl.monitor, args=(a.interval,), daemon=True).start()
    try:
        ThreadingHTTPServer(('127.0.0.1', a.port), handler(ctl)).serve_forever()
    except KeyboardInterrupt:
        ctl.log('controller_stop')


if __name__ == '__main__':
    main()
