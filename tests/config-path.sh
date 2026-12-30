#!/usr/bin/env bash
set -euo pipefail

# Relative -f/-d/-ext-ctl-unix values must be resolved against the core cwd.
# Discovery, configinfo, and doctor all start mihomo-ctl from another directory.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
CORE_PID=""
trap 'kill "${CORE_PID:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/core" "$TMP/other" "$TMP/config/omarchy-mihomo"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_STATE_HOME="$TMP/state"

cat >"$TMP/bin/pgrep" <<'SH'
#!/usr/bin/env bash
[[ -n "${TEST_CORE_PID:-}" ]] || exit 1
printf '%s\n' "$TEST_CORE_PID"
SH
chmod 700 "$TMP/bin/pgrep"
export PATH="$TMP/bin:/usr/bin:/bin"

cat >"$TMP/core/config.yaml" <<'YAML'
mixed-port: 7890
external-controller: 127.0.0.1:19090
external-controller-unix: controller.sock
secret: relative-secret
dns:
  enable: true
  listen: 127.0.0.1:1053
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
YAML

(
  cd "$TMP/core"
  exec python3 -c 'import time; time.sleep(60)' -f config.yaml -d . -ext-ctl-unix controller.sock
) &
CORE_PID=$!
export TEST_CORE_PID="$CORE_PID"

# Give the fake core a moment to appear in /proc.
for _ in $(seq 1 50); do
  [[ -r "/proc/$CORE_PID/cwd" ]] && break
  sleep 0.05
done

cd "$TMP/other"
INFO="$("$ROOT/bin/mihomo-ctl" coreinfo)"
CONFIG="$("$ROOT/bin/mihomo-ctl" configinfo)"
ENDPOINT="$("$ROOT/bin/mihomo-ctl" endpoint)"

python3 - "$TMP/core" "$INFO" "$CONFIG" "$ENDPOINT" <<'PY'
import json, os, sys
core, info, config, endpoint = sys.argv[1:]
info = json.loads(info)
config = json.loads(config)
endpoint = json.loads(endpoint)
want = os.path.realpath(os.path.join(core, "config.yaml"))
sock = os.path.realpath(os.path.join(core, "controller.sock"))
assert info["configPath"] == want, info
assert info["configDir"] == os.path.realpath(core), info
assert config["path"] == want, config
assert config["dnsEnable"] is True, config
assert config["dnsListen"] == "127.0.0.1:1053", config
assert config["dnsMode"] == "fake-ip", config
assert config["dnsFakeIp"] == "198.18.0.1/16", config
assert endpoint["transport"] == "unix", endpoint
assert endpoint["target"] == sock, endpoint
assert endpoint["secret"] is True, endpoint
PY

kill "$CORE_PID" 2>/dev/null || true
wait "$CORE_PID" 2>/dev/null || true
(
  cd "$TMP/core"
  exec python3 -c 'import time; time.sleep(60)' -d .
) &
CORE_PID=$!
export TEST_CORE_PID="$CORE_PID"
for _ in $(seq 1 50); do
  [[ -r "/proc/$CORE_PID/cwd" ]] && break
  sleep 0.05
done
DIR_INFO="$("$ROOT/bin/mihomo-ctl" coreinfo)"
DIR_CONFIG="$("$ROOT/bin/mihomo-ctl" configinfo)"
python3 - "$TMP/core" "$DIR_INFO" "$DIR_CONFIG" <<'PY'
import json, os, sys
core, info, config = sys.argv[1:]
info = json.loads(info)
config = json.loads(config)
want = os.path.realpath(os.path.join(core, "config.yaml"))
assert info["configPath"] == want, info
assert config["path"] == want, config
assert config["dnsEnable"] is True, config
PY

printf 'relative config path tests: PASS\n'
