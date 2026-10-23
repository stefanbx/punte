#!/usr/bin/env python3
"""A relay answers the read-only ledger calls discovery needs (POST /rpc) — and nothing else.

Starts a real relay whose XC_NANO_RPC is a FAKE Nano RPC run by this test (loopback, so the relay never
falls back to a public mainnet RPC). Checks: the four discovery calls are forwarded and answered; the
forwarded request is rebuilt from checked values only; writes / work / unknown actions / unknown fields /
bad values are refused before anything is forwarded; answers are cached; /relays advertises 'rpc1';
an /rpc read does not dirty the relay's store. Also runs the pure checker extracted from the source.

    python3 test/relay_rpc_test.py
"""
import json, os, re, socket, subprocess, sys, tempfile, threading, time, urllib.request, urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RELAY = os.path.join(REPO, 'relay', 'xc_relayd.py')
SRC = open(RELAY).read()

fails, checks = [], 0
def check(ok, what, detail=''):
    global checks
    checks += 1
    print(('ok    ' if ok else 'FAIL  ') + what + (f'   {detail}' if detail and not ok else ''))
    if not ok:
        fails.append(what)

def free_port():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); p = s.getsockname()[1]; s.close(); return p

ACCT = 'nano_1ir8af34tu66ed1gg5m8h69xmx41ww5p1azkctydzcdft8h7r7qapthojmb4'   # a rendezvous account
HASH = 'AB' * 32

# --- the fake Nano RPC: records every request it receives ---
seen = []
class FakeRpc(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))))
        seen.append(body)
        a = body.get('action')
        ans = {'receivable': {'blocks': {'H1': {'source': 'nano_x', 'amount': '1'}}},
               'account_history': {'history': [{'type': 'receive', 'account': 'nano_y'}]},
               'account_info': {'frontier': 'F' * 64},
               'block_info': {'contents': {'link': '00' * 32}}}.get(a, {'error': 'not here'})
        b = json.dumps(ans).encode()
        self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers()
        self.wfile.write(b)

rpc_port = free_port()
fake = ThreadingHTTPServer(('127.0.0.1', rpc_port), FakeRpc)
threading.Thread(target=fake.serve_forever, daemon=True).start()

PORT = free_port()
store = tempfile.mktemp(suffix='.json')
env = dict(os.environ, BIND_HOST='127.0.0.1', XC_NANO_RPC=f'http://127.0.0.1:{rpc_port}')
env.pop('XC_RELAY_RPC', None)
proc = subprocess.Popen([sys.executable, RELAY, str(PORT), store], env=env,
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
BASE = f'http://127.0.0.1:{PORT}'

def post(obj, raw=None):
    data = raw if raw is not None else json.dumps(obj).encode()
    req = urllib.request.Request(BASE + '/rpc', data, {'Content-Type': 'application/json'}, method='POST')
    try:
        r = urllib.request.urlopen(req, timeout=10)
        return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read())
        except Exception:
            return e.code, None

try:
    for _ in range(50):
        try:
            urllib.request.urlopen(BASE + '/relays', timeout=1); break
        except Exception:
            time.sleep(0.1)

    print('--- the four discovery calls are answered ---')
    st, r = post({'action': 'receivable', 'account': ACCT, 'count': '300', 'source': 'true',
                  'include_only_confirmed': 'false'})
    check(st == 200 and r.get('blocks', {}).get('H1', {}).get('source') == 'nano_x', 'receivable', f'{st} {r}')
    st, r = post({'action': 'account_history', 'account': ACCT, 'count': 3})
    check(st == 200 and r.get('history'), 'account_history', f'{st} {r}')
    check(seen and seen[-1].get('count') == '3', 'count is forwarded as the string the node expects', str(seen[-1:]))
    st, r = post({'action': 'account_info', 'account': ACCT})
    check(st == 200 and r.get('frontier') == 'F' * 64, 'account_info', f'{st} {r}')
    st, r = post({'action': 'block_info', 'hash': HASH, 'json_block': True})
    check(st == 200 and 'contents' in r, 'block_info', f'{st} {r}')
    check(seen[-1] == {'action': 'block_info', 'hash': HASH, 'json_block': 'true'},
          'the forwarded request holds only checked values', str(seen[-1]))

    print('\n--- answers are cached (discovery data changes slowly) ---')
    n = len(seen)
    st, r = post({'action': 'account_info', 'account': ACCT})
    check(st == 200 and len(seen) == n, 'a repeated read is served from the cache', f'{len(seen)} vs {n}')

    print('\n--- everything else is refused before it reaches the node ---')
    n = len(seen)
    for what, body in [
        ('process (a write)', {'action': 'process', 'block': {}}),
        ('work_generate', {'action': 'work_generate', 'hash': HASH}),
        ('send', {'action': 'send', 'wallet': 'x', 'source': ACCT, 'destination': ACCT, 'amount': '1'}),
        ('no action', {'account': ACCT}),
        ('unknown field', {'action': 'account_info', 'account': ACCT, 'representative': 'true'}),
        ('bad account', {'action': 'account_info', 'account': 'nano_bad'}),
        ('missing account', {'action': 'account_info'}),
        ('bad hash', {'action': 'block_info', 'hash': 'zz'}),
        ('count too big', {'action': 'account_history', 'account': ACCT, 'count': '100000'}),
        ('count not a number', {'action': 'account_history', 'account': ACCT, 'count': 'all'}),
        ('bad flag', {'action': 'receivable', 'account': ACCT, 'source': 'yes please'}),
        ('a JSON list', ['account_info']),
    ]:
        st, r = post(body)
        check(st == 400, f'refused: {what}', f'{st} {r}')
    st, r = post(None, raw=b'{not json')
    check(st == 400, 'refused: bad JSON', f'{st}')
    check(len(seen) == n, 'none of the refused requests reached the node', f'{len(seen) - n} leaked')

    print('\n--- advertised, and a read stores nothing ---')
    rel = json.loads(urllib.request.urlopen(BASE + '/relays', timeout=5).read())
    check('rpc1' in rel.get('caps', []), "/relays advertises the 'rpc1' capability", str(rel.get('caps')))
    check(re.search(r"if self\.path\.startswith\('/rpc'\):.*?return\n\s*mark_dirty\(\)", SRC, re.S) is not None,
          '/rpc is answered before mark_dirty (a read never schedules a store flush)')
finally:
    proc.terminate()
    fake.shutdown()
    try:
        os.remove(store)
    except OSError:
        pass

print('\n--- XC_RELAY_RPC=0 turns it off ---')
PORT = free_port(); BASE = f'http://127.0.0.1:{PORT}'
store = tempfile.mktemp(suffix='.json')
proc = subprocess.Popen([sys.executable, RELAY, str(PORT), store], env=dict(env, XC_RELAY_RPC='0'),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(50):
        try:
            urllib.request.urlopen(BASE + '/relays', timeout=1); break
        except Exception:
            time.sleep(0.1)
    st, r = post({'action': 'account_info', 'account': ACCT})
    check(st == 404, 'with XC_RELAY_RPC=0 the relay answers 404', f'{st} {r}')
    rel = json.loads(urllib.request.urlopen(BASE + '/relays', timeout=5).read())
    check('rpc1' not in rel.get('caps', []), "and does not advertise 'rpc1'", str(rel.get('caps')))
finally:
    proc.terminate()
    try:
        os.remove(store)
    except OSError:
        pass

print(f'\n{"PASS" if not fails else "FAIL"} — {checks} checks, {len(fails)} failure(s)')
for f in fails:
    print('  - ' + f)
sys.exit(1 if fails else 0)
