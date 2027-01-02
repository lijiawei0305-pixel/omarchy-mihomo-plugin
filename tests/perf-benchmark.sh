#!/usr/bin/env bash
# Reproducible helper/QML microbenchmarks for the Mihomo panel.
# Prints a JSON report. Timing is informational; this script does not fail CI
# on latency. Functional rpc coverage lives in tests/ctl-rpc.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import json, os, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

root = Path(sys.argv[1])
ctl = root / "bin" / "mihomo-ctl"
setup = root / "bin" / "mihomo-setup"
manager = root / "bin" / "mihomo-manager"
port = 19190
repeats = 10

FAKE = r'''
import json, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ["FAKE_PORT"])
NODES, RULES, CONNS, GROUPS = 400, 4000, 400, 24
nodes = [f"node-{i:04d}" for i in range(NODES)]
groups = [f"Group-{i:02d}" for i in range(GROUPS)]
proxies = {"GLOBAL": {"type": "Selector", "all": groups + ["DIRECT"], "now": groups[0]},
           "DIRECT": {"type": "Direct"}, "REJECT": {"type": "Reject"}}
for i, name in enumerate(nodes):
    proxies[name] = {"name": name, "type": "Shadowsocks",
                     "history": [{"time": "2026-12-30T00:00:00Z", "delay": 40 + (i % 80)}]}
for i, g in enumerate(groups):
    members = nodes[i::GROUPS]
    proxies[g] = {"type": "Selector" if i % 3 == 0 else "URLTest",
                  "all": members, "now": members[0] if members else "DIRECT"}
rules = [{"type": "DOMAIN-SUFFIX" if i % 2 == 0 else "DOMAIN",
          "payload": f"host-{i:04d}.example.com", "proxy": groups[i % GROUPS]}
         for i in range(RULES)]
connections = []
for i in range(CONNS):
    connections.append({
        "id": f"conn-{i:04d}",
        "metadata": {"host": f"svc-{i:04d}.example.com", "destinationIP": f"1.2.3.{i%250}",
                     "destinationPort": "443", "process": f"app-{i%20}", "network": "tcp", "type": "HTTPS"},
        "upload": 1000+i, "download": 4000+i*3, "start": f"2026-12-30T12:{i%60:02d}:00Z",
        "chains": [nodes[i%NODES], groups[i%GROUPS]], "rule": "DOMAIN-SUFFIX", "rulePayload": "example.com"})
payloads = {
    "/version": {"meta": True, "version": "1.19.36"},
    "/configs": {
        "mode": "rule", "mixed-port": 7890, "allow-lan": False, "ipv6": False,
        "log-level": "info", "unified-delay": True, "find-process-mode": "off",
        "sniffing": True, "geodata-mode": False, "geo-auto-update": False,
        "socks-port": 0, "redir-port": 0, "tproxy-port": 0, "port": 0,
        "tun": {"enable": False, "stack": "mips", "device": "", "auto-route": False,
                "auto-detect-interface": False, "strict-route": False, "dns-hijack": []},
    },
    "/proxies": {"proxies": proxies},
    "/providers/proxies": {"providers": {}},
    "/providers/rules": {"providers": {}},
    "/rules": {"rules": rules},
    "/connections": {"downloadTotal": 123456, "uploadTotal": 23456, "connections": connections, "memory": 0},
}
encoded = {k: json.dumps(v, separators=(",", ":")).encode() for k, v in payloads.items()}

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path in ("/traffic", "/memory"):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            line = b'{"up":1,"down":2}\n' if path == "/traffic" else b'{"inuse":33554432}\n'
            try:
                while True:
                    self.wfile.write(f"{len(line):X}\r\n".encode() + line + b"\r\n")
                    self.wfile.flush()
                    time.sleep(1)
            except Exception:
                return
        body = encoded.get(path)
        if body is None:
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)

ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
'''

def median_ms(samples):
    return round(statistics.median(samples) * 1000, 3)

def p95_ms(samples):
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, int(round(0.95 * (len(ordered) - 1))))
    return round(ordered[idx] * 1000, 3)

def rss_kb(pid):
    try:
        with open(f"/proc/{pid}/status") as fh:
            for line in fh:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
    except OSError:
        return None
    return None

def time_cmd(args, env, n=repeats):
    for _ in range(2):
        subprocess.run(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    samples = []
    last = None
    for _ in range(n):
        start = time.perf_counter()
        last = subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        samples.append(time.perf_counter() - start)
    return {"median_ms": median_ms(samples), "p95_ms": p95_ms(samples),
            "ok": last.returncode == 0, "stdout_bytes": len(last.stdout or b"")}

def count_execs(args, env):
    strace = shutil.which("strace")
    if not strace:
        return {"available": False}
    log = tempfile.mktemp(prefix="strace-")
    try:
        subprocess.run([strace, "-f", "-e", "trace=execve", "-o", log, *args],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        text = Path(log).read_text(errors="replace")
    finally:
        Path(log).unlink(missing_ok=True)
    counts, total = {}, 0
    for line in text.splitlines():
        if "execve(" not in line:
            continue
        total += 1
        path = line.split("execve(", 1)[1].split(",", 1)[0].strip().strip('"')
        name = os.path.basename(path)
        counts[name] = counts.get(name, 0) + 1
    return {"available": True, "total_execve": total, "by_binary": counts}

work = Path(tempfile.mkdtemp(prefix="mihomo-perf-"))
(work / "config" / "omarchy-mihomo").mkdir(parents=True)
(work / "state").mkdir(); (work / "run").mkdir(); (work / "home").mkdir()
(work / "config" / "omarchy-mihomo" / "config").write_text(f"endpoint = 127.0.0.1:{port}\n")
env = os.environ.copy()
env.update(XDG_CONFIG_HOME=str(work/"config"), XDG_STATE_HOME=str(work/"state"),
           XDG_RUNTIME_DIR=str(work/"run"), HOME=str(work/"home"), PATH="/usr/bin:/bin")
fake = work / "fake.py"
fake.write_text(FAKE)
server = subprocess.Popen([sys.executable, str(fake)], env={**os.environ, "FAKE_PORT": str(port)},
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(50):
        probe = subprocess.run(["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}",
                                f"http://127.0.0.1:{port}/version"], capture_output=True, text=True)
        if probe.stdout.strip() == "200":
            break
        time.sleep(0.05)
    else:
        raise SystemExit("fake controller did not start")

    report = {
        "dataset": {"nodes": 400, "groups": 24, "rules": 4000, "connections": 400},
        "ctl": {},
        "rpc": {},
        "http": {},
        "execs": {},
        "open_sequence": {},
        "js": {},
        "qml": {},
    }
    for name, args in {
        "status": [str(ctl), "status"],
        "core": [str(ctl), "core"],
        "get_version": [str(ctl), "get", "/version"],
        "get_rules": [str(ctl), "get", "/rules"],
        "get_connections": [str(ctl), "get", "/connections"],
        "endpoint": [str(ctl), "endpoint"],
    }.items():
        report["ctl"][name] = time_cmd(args, env)
        report["execs"][name] = count_execs(args, env)

    for name, path in {"version": "/version", "rules": "/rules", "connections": "/connections",
                       "proxies": "/proxies"}.items():
        report["http"][name] = time_cmd(["curl", "-sS", "--noproxy", "*", f"http://127.0.0.1:{port}{path}"], env)

    rpc = subprocess.Popen([str(ctl), "rpc"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    ready = rpc.stdout.readline()
    rpc_ok = ready.startswith("event\tready")
    if not rpc_ok:
        rpc.kill()
        rpc.wait(timeout=2)
        rpc = None

    def rpc_call(cmd):
        rpc.stdin.write(cmd + "\n")
        rpc.stdin.flush()
        return rpc.stdout.readline()

    def rpc_bench(cmd, n=repeats):
        for i in range(2):
            rpc_call(f"w{i}\t{cmd}")
        samples = []
        last = ""
        for i in range(n):
            start = time.perf_counter()
            last = rpc_call(f"{i}\t{cmd}")
            samples.append(time.perf_counter() - start)
        return {"median_ms": median_ms(samples), "p95_ms": p95_ms(samples),
                "ok": "\tok\t" in last, "stdout_bytes": len(last)}

    if rpc_ok:
        report["rpc"]["status"] = rpc_bench("status")
        report["rpc"]["core"] = rpc_bench("core")
        report["rpc"]["get_version"] = rpc_bench("get\t/version")
        report["rpc"]["get_rules"] = rpc_bench("get\t/rules")
        report["rpc"]["get_connections"] = rpc_bench("get\t/connections")
    else:
        report["rpc"]["available"] = False

    serial = []
    for _ in range(repeats):
        start = time.perf_counter()
        subprocess.run([str(setup), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run([str(manager), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run([str(ctl), "core"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        serial.append(time.perf_counter() - start)
    report["open_sequence"]["legacy_serial_helpers_ms"] = {
        "median_ms": median_ms(serial), "p95_ms": p95_ms(serial)
    }

    parallel = []
    for _ in range(repeats):
        start = time.perf_counter()
        procs = [
            subprocess.Popen([str(setup), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL),
            subprocess.Popen([str(manager), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL),
            subprocess.Popen([str(ctl), "core"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL),
        ]
        for proc in procs:
            proc.wait()
        parallel.append(time.perf_counter() - start)
    report["open_sequence"]["parallel_helpers_ms"] = {
        "median_ms": median_ms(parallel), "p95_ms": p95_ms(parallel)
    }

    if rpc_ok:
        rpc_open = []
        for i in range(repeats):
            start = time.perf_counter()
            subprocess.run([str(setup), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run([str(manager), "status"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            rpc_call(f"o{i}\tcore")
            rpc_open.append(time.perf_counter() - start)
        report["open_sequence"]["rpc_serial_helpers_ms"] = {
            "median_ms": median_ms(rpc_open), "p95_ms": p95_ms(rpc_open)
        }
    report["open_sequence"]["setup_status"] = time_cmd([str(setup), "status"], env)

    core_raw = subprocess.check_output([str(ctl), "core"], env=env)
    rules_raw = subprocess.check_output([str(ctl), "get", "/rules"], env=env)
    conn_raw = subprocess.check_output([str(ctl), "get", "/connections"], env=env)
    (work/"core.json").write_bytes(core_raw)
    (work/"rules.json").write_bytes(rules_raw)
    (work/"conns.json").write_bytes(conn_raw)
    js = work/"bench.js"
    js.write_text(r'''
const fs = require("fs");
const core = fs.readFileSync(process.argv[2], "utf8");
const rules = fs.readFileSync(process.argv[3], "utf8");
const conns = fs.readFileSync(process.argv[4], "utf8");
function bench(fn, n) {
  for (let i = 0; i < 3; i++) fn();
  const samples = [];
  for (let i = 0; i < n; i++) {
    const t = process.hrtime.bigint();
    fn();
    samples.push(Number(process.hrtime.bigint() - t) / 1e6);
  }
  samples.sort((a,b)=>a-b);
  return {median_ms: samples[Math.floor(samples.length/2)]};
}
process.stdout.write(JSON.stringify({
  parse_core: bench(() => JSON.parse(core), 20),
  parse_rules: bench(() => JSON.parse(rules), 20),
  parse_connections: bench(() => JSON.parse(conns), 20),
  rules_bytes: rules.length,
  core_bytes: core.length,
  connections_bytes: conns.length
}));
''')
    report["js"] = json.loads(subprocess.check_output(
        ["node", str(js), str(work/"core.json"), str(work/"rules.json"), str(work/"conns.json")], text=True))

    qml = shutil.which("qml6") or "/usr/lib/qt6/bin/qml"
    if Path(qml).exists():
        qml_src = r'''
import QtQuick
import QtQuick.Window
Window {
  width: 640; height: 480; visible: true
  property int itemCount: 3000
  property string mode: "%MODE%"
  property var rows: { var out=[]; for (var i=0;i<itemCount;i++) out.push({index:i, payload:"host-"+i}); return out }
  Flickable { anchors.fill: parent; visible: mode==="repeater"; contentHeight: col.height; clip: true
    Column { id: col; width: parent.width
      Repeater { model: mode==="repeater" ? rows : []
        delegate: Rectangle { required property var modelData; width: col.width; height: 38
          Text { text: modelData.payload } } } } }
  ListView { anchors.fill: parent; visible: mode==="listview"; clip: true; reuseItems: true
    model: mode==="listview" ? rows : []
    delegate: Rectangle { required property var modelData; width: ListView.view.width; height: 38
      Text { text: modelData.payload } } }
  Timer { interval: 1; running: true; onTriggered: Qt.quit() }
}
'''
        qml_env = env.copy()
        qml_env["QT_QPA_PLATFORM"] = "offscreen"
        for mode in ("repeater", "listview"):
            samples = []
            for _ in range(4):
                path = work / f"{mode}.qml"
                path.write_text(qml_src.replace("%MODE%", mode))
                start = time.perf_counter()
                subprocess.run([qml, str(path)], env=qml_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                samples.append(time.perf_counter() - start)
            report["qml"][mode] = {"median_ms": median_ms(samples), "items": 3000}

    memory = {}
    stream = subprocess.Popen([str(ctl), "stream", "/traffic"], env=env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(0.4)
    memory["traffic_stream_rss_kb"] = rss_kb(stream.pid)
    stream.terminate()
    stream.wait(timeout=2)
    pair = [
        subprocess.Popen([str(ctl), "stream", "/traffic"], env=env,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL),
        subprocess.Popen([str(ctl), "stream", "/memory"], env=env,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL),
    ]
    time.sleep(0.4)
    memory["open_streams_rss_kb"] = sum(rss_kb(proc.pid) or 0 for proc in pair)
    for proc in pair:
        proc.terminate()
        proc.wait(timeout=2)
    if rpc_ok:
        helper = subprocess.Popen([str(ctl), "rpc"], env=env, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        ready_line = helper.stdout.readline()
        helper.stdin.write("1\tstream\t/traffic\n2\tstream\t/memory\n")
        helper.stdin.flush()
        time.sleep(0.4)
        memory["rpc_helper_rss_kb"] = rss_kb(helper.pid)
        memory["rpc_ready"] = ready_line.startswith("event\tready")
        helper.stdin.close()
        helper.terminate()
        helper.wait(timeout=2)
    report["memory"] = memory

    if rpc_ok:
        rpc.stdin.close()
        rpc.wait(timeout=2)
    print(json.dumps(report, indent=2))
finally:
    server.terminate()
    try:
        server.wait(timeout=2)
    except subprocess.TimeoutExpired:
        server.kill()
    shutil.rmtree(work, ignore_errors=True)
PY
