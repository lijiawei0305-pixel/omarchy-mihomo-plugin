#!/usr/bin/env bash
# Functional checks for the persistent mihomo-ctl rpc helper.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
SERVER_PID=""
RPC_PID=""
cleanup() {
  [[ -n "$RPC_PID" ]] && kill "$RPC_PID" 2>/dev/null || true
  [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true
  [[ -n "${CHUNK_PID:-}" ]] && kill "$CHUNK_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/config/omarchy-mihomo" "$TMP/state" "$TMP/run" "$TMP/home"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_STATE_HOME="$TMP/state"
export XDG_RUNTIME_DIR="$TMP/run"
export HOME="$TMP/home"

python3 - "$TMP" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

tmp = Path(sys.argv[1])

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args):
        pass
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/traffic":
            body = b'{"up":3,"down":4}\n'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        payload = {
            "/version": {"version": "1.19.36"},
            "/configs": {"mode": "rule", "mixed-port": 7890},
            "/proxies": {"proxies": {"DIRECT": {"type": "Direct"}}},
            "/providers/proxies": {"providers": {}},
            "/rules": {"rules": [{"type": "MATCH", "payload": "", "proxy": "DIRECT"}]},
            "/connections": {"connections": []},
        }.get(path)
        if payload is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(tmp / "port").write_text(str(server.server_port), encoding="utf-8")
server.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 50); do
  [[ -s "$TMP/port" ]] && break
  sleep 0.05
done
PORT="$(cat "$TMP/port")"
printf 'endpoint = 127.0.0.1:%s\n' "$PORT" >"$XDG_CONFIG_HOME/omarchy-mihomo/config"

coproc RPC { "$ROOT/bin/mihomo-ctl" rpc; }
RPC_PID=$RPC_PID
IFS= read -r ready <&"${RPC[0]}"
[[ "$ready" == $'event\tready\t{}' ]] || { echo "rpc did not become ready: $ready" >&2; exit 1; }

rpc() {
  printf '%s\n' "$1" >&"${RPC[1]}"
  IFS= read -r line <&"${RPC[0]}"
  printf '%s' "$line"
}

status="$(rpc $'1\tstatus')"
python3 - "$status" <<'PY'
import json, sys
ident, state, payload = sys.argv[1].split("\t", 2)
assert ident == "1" and state == "ok", sys.argv[1]
data = json.loads(payload)
assert data["version"]["version"] == "1.19.36", data
assert data["configs"]["mixed-port"] == 7890, data
PY

rules="$(rpc $'2\tget\t/rules')"
python3 - "$rules" <<'PY'
import json, sys
ident, state, payload = sys.argv[1].split("\t", 2)
assert ident == "2" and state == "ok", sys.argv[1]
data = json.loads(payload)
assert data["rules"][0]["proxy"] == "DIRECT", data
PY

printf '%s\n' $'3\tstream\t/traffic' >&"${RPC[1]}"
IFS= read -r ack <&"${RPC[0]}"
[[ "$ack" == $'3\tok\t{}' ]] || { echo "stream ack failed: $ack" >&2; exit 1; }
IFS= read -r stream <&"${RPC[0]}"
[[ "$stream" == $'stream\t/traffic\t{"up":3,"down":4}' ]] || { echo "stream line failed: $stream" >&2; exit 1; }
stop="$(rpc $'4\tstopstream\t/traffic')"
[[ "$stop" == $'4\tok\t{}' ]] || { echo "stopstream failed: $stop" >&2; exit 1; }

# TCP and curl must return the same controller payload.
tcp_version="$("$ROOT/bin/mihomo-ctl" get /version)"
curl_version="$(MIHOMO_CTL_HTTP=curl "$ROOT/bin/mihomo-ctl" get /version)"
[[ "$tcp_version" == "$curl_version" ]] || { echo "tcp/curl version mismatch" >&2; exit 1; }

# Chunked GET bodies fall back to curl instead of handing framed bytes to QML.
python3 - "$TMP" <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
tmp = Path(sys.argv[1])
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args):
        pass
    def do_GET(self):
        body = b'{"version":"chunked"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.write(f"{len(body):X}\r\n".encode() + body + b"\r\n0\r\n\r\n")
server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(tmp / "chunk-port").write_text(str(server.server_port), encoding="utf-8")
server.serve_forever()
PY
CHUNK_PID=$!
for _ in $(seq 1 50); do
  [[ -s "$TMP/chunk-port" ]] && break
  sleep 0.05
done
CHUNK_PORT="$(cat "$TMP/chunk-port")"
printf 'endpoint = 127.0.0.1:%s\n' "$CHUNK_PORT" >"$XDG_CONFIG_HOME/omarchy-mihomo/config"
chunked="$("$ROOT/bin/mihomo-ctl" get /version)"
kill "$CHUNK_PID" 2>/dev/null || true
python3 - "$chunked" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["version"] == "chunked", data
PY

echo "ctl rpc tests: PASS"
