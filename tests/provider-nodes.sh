#!/usr/bin/env bash
set -euo pipefail

# Fake controller only: never contact the user's core or change proxy settings.
ROOT="${PROVIDER_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

root = Path(sys.argv[1])
requests = []
provider_status = 200
providers = {"providers": {"subscription": {"proxies": [
    {"name": "专线-香港1", "type": "AnyTLS", "history": [{"delay": 42}]}
]}}}

class Controller(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        requests.append(self.path)
        payload = {
            "/version": {"version": "test"},
            "/configs": {"mode": "rule"},
            "/proxies": {"proxies": {"Select": {
                "type": "Selector", "all": ["专线-香港1"], "now": "专线-香港1"
            }}},
            "/providers/proxies": providers,
        }.get(self.path)
        status = provider_status if self.path == "/providers/proxies" else 200
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(payload).encode())

server = ThreadingHTTPServer(("127.0.0.1", 0), Controller)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
try:
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        config = tmp / "config" / "omarchy-mihomo"
        config.mkdir(parents=True)
        (config / "config").write_text(f"endpoint = 127.0.0.1:{server.server_port}\n")
        fake = tmp / "fake"
        fake.mkdir()
        for command in ("gsettings", "pgrep"):
            (fake / command).write_text("#!/bin/sh\nexit 1\n")
            (fake / command).chmod(0o700)
        env = dict(os.environ, XDG_CONFIG_HOME=str(tmp / "config"),
                   XDG_STATE_HOME=str(tmp / "state"),
                   PATH=str(fake) + os.pathsep + os.environ["PATH"])

        def bundle(command):
            requests.clear()
            result = subprocess.run([str(root / "bin/mihomo-ctl"), command],
                                    env=env, text=True, capture_output=True,
                                    check=True, timeout=15)
            return json.loads(result.stdout)

        data = bundle("core")
        assert data.get("providersProxies") == providers, "provider nodes missing from core bundle"
        assert set(requests) == {"/version", "/configs", "/proxies", "/providers/proxies"}

        data = bundle("status")
        assert "providersProxies" not in data
        assert set(requests) == {"/version", "/configs"}, requests

        for provider_status in (404, 503):
            data = bundle("core")
            assert data["providersProxies"] is None, data
            assert data["version"]["version"] == "test"
            assert "Select" in data["proxies"]["proxies"]
finally:
    server.shutdown()
    server.server_close()
    thread.join()
print("provider bundle tests: PASS")
PY

node - "$ROOT" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync(process.argv[2] + '/Service.qml', 'utf8');
// Execute the shipped service methods rather than a separate merge algorithm.
const methods = ['encode', 'setIfChanged', 'sameStringList', 'isGroupName',
  'proxyFor', 'nodesOf', 'delayOf', 'applyCore', 'ctlArgv', 'runNextTest', 'selectNode',
  'applySysproxy', 'maybeRefreshSysproxyPort', 'markDisconnected', 'setCaptureMode',
  'setSysproxy', 'setTun', 'applyTunEnabled', 'requestTunPreflight', 'applyTunPreflight',
  'applyConfigInfo', 'applyDnsInfo', 'applyManagedRuntimeInfo', 'syncManagedConfigInfo'];
const ctx = {
  proxies: {}, proxyProviderNames: {}, groupNames: [], delays: {},
  lastProxiesStamp: '', ready: true, testQueue: [], runner: '/test/mihomo-ctl',
  testProc: {running: false}, testTimeout: 5000, testUrl: 'https://example.com/test',
  skipNodeType: {Selector: true, URLTest: true, Direct: true, Reject: true},
  t: (...args) => args.join(' '),
  lastMixedPort: -1, activeProfile: '', setupRunner: '/test/mihomo-setup',
  managerInstalled: false, managerRunner: '/test/mihomo-manager',
  managerRuntimeInfoProc: {running: false, command: []},
  dnsEnabled: false, dnsListen: '', dnsMode: '', dnsFakeIp: '',
  configPath: '', configSize: 0, configMtime: 0, configLoading: false,
  tunPreflightProc: {}, tunBusy: false,
  tunWritePending: false, tunPreflightLoading: false, sysproxyWritePending: false,
  get systemProxyPort() { return this.mixedPort; },
  enqueue: (args, note, kind) => { ctx.lastAction = args; ctx.lastKind = kind; },
};
ctx.root = ctx;
vm.createContext(ctx);
for (const name of methods) {
  const method = source.match(new RegExp('^  function ' + name + '\\([^]*?^  }', 'm'));
  assert.ok(method, `missing service method ${name}`);
  vm.runInContext(method[0], ctx);
}

const name = '专线2.5x-香港1';
const core = {
  GLOBAL: {type: 'Selector', all: ['Select', 'Auto'], now: 'Select'},
  Select: {type: 'Selector', all: [name, 'shared'], now: name},
  Auto: {type: 'URLTest', all: [name], now: name},
  Hidden: {type: 'Selector', all: ['shared'], now: 'shared'},
  DIRECT: {type: 'Direct'},
  shared: {name: 'shared', type: 'Shadowsocks', history: [{delay: 10}]},
};
const providerName = '订阅 / test';
const providers = {
  [providerName]: {proxies: [
    {name, type: 'AnyTLS', history: [{delay: 42}]},
    {name: 'shared', type: 'AnyTLS', history: [{delay: 99}]},
    {name: 'Select', type: 'AnyTLS'},
    {name: 'DIRECT', type: 'AnyTLS'},
    {name: '__proto__', type: 'AnyTLS'},
    {name: 'constructor', type: 'AnyTLS'},
    null, {}, {name: 123},
  ]},
  duplicate: {proxies: [{name, type: 'AnyTLS', history: [{delay: 88}]}]},
  empty: {proxies: []}, malformed: {proxies: {}}, missing: null,
};
const data = {proxies: {proxies: core}, providersProxies: {providers}};
function apply(value) { ctx.applyCore(JSON.stringify(value)); }

apply(data);
assert.equal(ctx.proxyFor(name).type, 'AnyTLS');
assert.equal(ctx.delayOf(name), 42);
assert.equal(ctx.delayOf('shared'), 10); // Static node takes precedence.
assert.equal(ctx.proxyFor('Select').type, 'Selector');
assert.equal(ctx.proxyFor('DIRECT').type, 'Direct');
assert.equal(ctx.proxyFor('__proto__').type, 'AnyTLS');
assert.equal(ctx.proxyFor('constructor').type, 'AnyTLS');
assert.equal(ctx.nodeCount, 4); // Each provider name is counted once.
assert.equal(JSON.stringify(ctx.groupNames), JSON.stringify(['Select', 'Auto', 'Hidden']));
assert.ok(ctx.nodesOf('Select').every(node => ctx.proxyFor(node)));
assert.equal(ctx.proxyProviderNames[name], providerName);
assert.equal(ctx.proxyProviderNames.shared, undefined);

const groupList = ctx.groupNames;
const proxyMap = ctx.proxies;
apply(data);
assert.equal(ctx.proxies, proxyMap); // An unchanged poll preserves map identity.
assert.equal(ctx.groupNames, groupList);
providers[providerName].proxies[0].history.push({delay: 77});
apply(data);
assert.equal(ctx.delayOf(name), 77); // Same groups, newer node history.
assert.equal(ctx.groupNames, groupList); // No group-list rebuild.

const delayed = JSON.parse(JSON.stringify(data));
delayed.providersProxies = null;
apply(delayed);
assert.equal(ctx.proxyFor(name), null);
assert.equal(ctx.nodeCount, 1);
apply(data); // Provider recovery must work without a group change.
assert.equal(ctx.delayOf(name), 77);
assert.equal(ctx.nodeCount, 4);

function probe(node, group) {
  ctx.testProc.running = false;
  ctx.testQueue = [{name: node, group}];
  ctx.runNextTest();
  return ctx.testProc.command[ctx.testProc.command.length - 1];
}
assert.ok(probe(name, false).startsWith('/providers/proxies/'
  + encodeURIComponent(providerName) + '/' + encodeURIComponent(name) + '/healthcheck?'));
assert.ok(probe('shared', false).startsWith('/proxies/shared/delay?'));
assert.ok(probe('Select', true).startsWith('/group/Select/delay?'));
assert.equal(new URL(probe('Auto', true), 'http://localhost').searchParams.get('keep-fixed'), 'true');
assert.ok(!probe(name, false).includes('keep-fixed'));
ctx.selectNode('Select', 'shared');
assert.equal(ctx.proxyFor('Select').now, 'shared');
assert.equal(ctx.proxyFor('__proto__').type, 'AnyTLS');
apply(data); // A rejected switch returns the previous, identical poll response.
assert.equal(ctx.proxyFor('Select').now, name);
ctx.selectNode('Select', name);
assert.equal(ctx.lastAction[0], 'put');
assert.equal(ctx.lastAction[1], '/proxies/Select');
assert.equal(JSON.parse(ctx.lastAction[2]).name, name);

apply({proxies: {proxies: core}}); // Older cores and static-only configurations.
assert.equal(ctx.delayOf('shared'), 10);
assert.equal(ctx.proxyFor(name), null);
assert.equal(ctx.proxyProviderNames[name], undefined);
assert.equal(ctx.nodeCount, 1);
console.log('provider service tests: PASS');

const desktop = {enabled: true, wanted: true, port: 7890, host: '127.0.0.1'};
const settings = {'mixed-port': 7890, tun: {enable: false, stack: 'gVisor', 'auto-route': false}};
ctx.lastAction = null;
apply({configs: settings, sysproxy: desktop});
ctx.setCaptureMode('invalid');
assert.equal(ctx.lastAction, null);
ctx.setCaptureMode('tun');
assert.equal(ctx.tunPreflightProc.command.at(-1), 'gVisor');
ctx.setTun(false);
const ready = JSON.stringify({checks: [{id: 'tunCapability', status: 'ok'}]});
ctx.applyTunPreflight(ready); // A delayed response must respect cancellation.
assert.equal(ctx.lastAction, null);
ctx.setTun(true);
ctx.applyTunPreflight(ready);
assert.equal(ctx.lastKind, 'tun-on');
assert.deepEqual(JSON.parse(ctx.lastAction[2]), {tun: {enable: true}});
assert.equal(ctx.tunEnabled, false); // Only controller readback can confirm this.
ctx.tunWritePending = false;

ctx.lastAction = null;
apply({configs: null, sysproxy: desktop});
assert.equal(ctx.lastAction, null); // Missing configs must not turn the proxy off.
settings['mixed-port'] = 7891;
apply({configs: settings, sysproxy: desktop});
assert.deepEqual(Array.from(ctx.lastAction), ['sysproxy', 'on', '127.0.0.1', '7891']);
ctx.sysproxyWritePending = false;
ctx.lastAction = null;
apply({configs: settings, sysproxy: desktop});
assert.equal(ctx.lastAction, null); // A rejected port change must not loop.
apply({error: 'offline', sysproxy: desktop});
assert.equal(ctx.connected, false);
ctx.setCaptureMode('off');
assert.deepEqual(Array.from(ctx.lastAction), ['sysproxy', 'off']);
ctx.sysproxyWritePending = false;
ctx.lastAction = null;
apply({error: 'offline', sysproxy: {enabled: false, wanted: true}});
ctx.setCaptureMode('off');
assert.equal(ctx.lastKind, 'sysproxy-off');
assert.deepEqual(Array.from(ctx.lastAction), ['sysproxy', 'off']);
console.log('capture service tests: PASS');

ctx.activeProfile = 'managed';
ctx.managerInstalled = true;
ctx.dnsEnabled = false;
ctx.applyConfigInfo(JSON.stringify({
  path: '/tmp/raw.yaml', size: 12, mtime: 1,
  dnsEnable: false, dnsListen: '', dnsMode: '', dnsFakeIp: '',
}));
assert.equal(ctx.dnsEnabled, false);
assert.equal(ctx.managerRuntimeInfoProc.running, true);
assert.deepEqual(Array.from(ctx.managerRuntimeInfoProc.command),
  ['/usr/bin/bash', '/test/mihomo-manager', 'profile', 'runtime', 'managed']);
ctx.applyManagedRuntimeInfo({
  ok: true, path: '/tmp/runtime.yaml', size: 34, mtime: 2,
  dnsEnable: true, dnsListen: '127.0.0.1:1053', dnsMode: 'fake-ip', dnsFakeIp: '198.18.0.1/16',
});
assert.equal(ctx.configPath, '/tmp/runtime.yaml');
assert.equal(ctx.dnsEnabled, true);
assert.equal(ctx.dnsMode, 'fake-ip');
assert.equal(ctx.dnsListen, '127.0.0.1:1053');
assert.equal(ctx.dnsFakeIp, '198.18.0.1/16');
ctx.activeProfile = '';
ctx.applyConfigInfo(JSON.stringify({
  path: '/tmp/raw.yaml', size: 12, mtime: 1,
  dnsEnable: true, dnsListen: '127.0.0.1:1053', dnsMode: 'redir-host', dnsFakeIp: '',
}));
assert.equal(ctx.configPath, '/tmp/raw.yaml');
assert.equal(ctx.dnsEnabled, true);
assert.equal(ctx.dnsMode, 'redir-host');
console.log('managed DNS overview tests: PASS');
JS
