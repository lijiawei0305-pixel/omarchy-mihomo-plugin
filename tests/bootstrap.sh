#!/usr/bin/env bash
set -euo pipefail

# Exercise the plugin-owned bootstrap path without starting a real core or
# touching the user's systemd manager. The fake systemctl marks the service as
# started and the fake controller becomes reachable at that point.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAKE="$TMP/fake"
mkdir -p "$FAKE"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_DATA_HOME="$TMP/data"
export MIHOMO_CTL="$FAKE/mihomo-ctl"
export MIHOMO_SETUP_ATTEMPTS=1
export FAKE_READY="$TMP/ready"
unset MIHOMO_BIN OMARCHY_MIHOMO_CORE_HOME OMARCHY_MIHOMO_SYSTEMD_USER_DIR FAKE_CORE_PID

cat >"$FAKE/mihomo-ctl" <<'SH'
#!/usr/bin/bash
set -euo pipefail
[[ -e "$FAKE_READY" ]] || exit 1
[[ "${1:-} ${2:-}" == "get /version" ]] || exit 2
printf '{"version":"fake"}\n'
SH
chmod 700 "$FAKE/mihomo-ctl"

# Keep a non-executable mihomo earlier in PATH for the missing-core check.
: >"$FAKE/mihomo"

cat >"$FAKE/pgrep" <<'SH'
#!/usr/bin/bash
[[ -n "${FAKE_CORE_PID:-}" ]] || exit 1
printf '%s\n' "$FAKE_CORE_PID"
SH
chmod 700 "$FAKE/pgrep"

ln -s /usr/bin/dirname "$FAKE/dirname"
ln -s /usr/bin/head "$FAKE/head"

cat >"$FAKE/systemctl" <<'SH'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  *"show-environment"*) exit 0 ;;
  cat*) exit 1 ;;
  *" cat "*) exit 1 ;;
  *"enable --now"*) : >"$FAKE_READY"; exit 0 ;;
  *"daemon-reload"*) exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod 700 "$FAKE/systemctl"
export PATH="$FAKE:/usr/bin:/bin"

missing="$(PATH="$FAKE" /usr/bin/bash "$ROOT/bin/mihomo-setup" status)"
python3 - "$missing" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "needs-core", data
assert data["binary"] is False, data
PY

# A running package-managed core may not have a binary on this shell's PATH.
# Keep the UI in a controller-unavailable state instead of offering a second
# core installation.
running="$(FAKE_CORE_PID=4242 PATH="$FAKE" /usr/bin/bash "$ROOT/bin/mihomo-setup" status)"
python3 - "$running" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "controller-unavailable", data
assert data["binary"] is False, data
PY
set +e
running_setup="$(FAKE_CORE_PID=4242 PATH="$FAKE" /usr/bin/bash "$ROOT/bin/mihomo-setup" setup)"
running_status=$?
set -e
[[ $running_status -ne 0 ]]
python3 - "$running_setup" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "controller-unavailable", data
PY

# An executable placeholder is enough: the fake service does not execute it.
chmod 700 "$FAKE/mihomo"
setup="$($ROOT/bin/mihomo-setup setup)"
python3 - "$setup" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "ready", data
assert data["managed"] is True, data
PY

core_home="$XDG_CONFIG_HOME/omarchy-mihomo/core"
bootstrap="$core_home/config.yaml"
service="$XDG_CONFIG_HOME/systemd/user/omarchy-mihomo.service"
[[ -f "$bootstrap" && -f "$service" ]]
[[ "$(stat -c '%a' "$bootstrap")" == "600" ]]
grep -Fq 'external-controller: 127.0.0.1:9090' "$bootstrap"
grep -Fq 'X-Omarchy-Mihomo-Managed: true' "$service"
grep -Fq 'ExecStart=' "$service"
if grep -Eq '^(tun|geox-url):' "$bootstrap"; then
  echo 'bootstrap unexpectedly depends on TUN or Geo resources' >&2
  exit 1
fi

preflight="$($ROOT/bin/mihomo-setup preflight --stack mips)"
preflight_gvisor="$($ROOT/bin/mihomo-setup preflight --stack gvisor)"
python3 - "$preflight" "$preflight_gvisor" <<'PY'
import json
import sys
for raw in sys.argv[1:]:
    data = json.loads(raw)
    ids = {check["id"] for check in data["checks"]}
    assert {"tunCapability", "firewallTunCompatibility"} <= ids, data
PY

(
  source "$ROOT/bin/mihomo-setup" status >/dev/null
  # Simulate a core with a different permitted and effective capability mask.
  snapshot=$'Name:\tmihomo-alpha\nCapPrm:\t000000000000ffff\nCapEff:\t0000000000003000'
  [[ "$(read_core_capabilities <<< "$snapshot")" == "0000000000003000" ]]
  [[ -z "$(read_core_capabilities <<< $'Name:\tmihomo\nCapEff:\tinvalid')" ]]
  if read_core_capabilities <<< $'Name:\tother\nCapEff:\t0000000000003000'; then
    echo 'preflight accepted capabilities from an unrelated process' >&2
    exit 1
  fi
)

cat >"$FAKE/getcap" <<'SH'
#!/usr/bin/bash
[[ "$1" == "$EXPECTED_BINARY" ]] || exit 1
printf '%s %s\n' "$1" "$FILE_CAPS"
SH
chmod 700 "$FAKE/getcap"
ln -s "$FAKE/mihomo" "$TMP/core link"
python3 - "$ROOT/bin/mihomo-setup" "$TMP/core link" <<'PY'
import json
import os
import subprocess
import sys

setup, link = sys.argv[1:]
binary = os.path.realpath(link)

def capability(flags, *, path=binary, pid=""):
    env = dict(os.environ, MIHOMO_BIN=path, EXPECTED_BINARY=binary,
               FILE_CAPS=flags, FAKE_CORE_PID=str(pid))
    data = json.loads(subprocess.check_output([setup, "preflight"], env=env))
    return next(c for c in data["checks"] if c["id"] == "tunCapability")

granted = "cap_net_admin,cap_net_raw=ep"
for caps in [granted, "cap_net_raw=eip cap_net_admin+ep", "cap_kill=eip cap_net_admin,cap_net_raw+ep"]:
    check = capability(caps)
    assert check["status"] == "ok", check
for caps in [
    "", "cap_net_admin,cap_net_raw=p", "cap_net_raw=eip cap_net_admin+p",
    "cap_net_admin=ep cap_net_raw+i", "cap_net_admin,cap_net_raw_extra=ep",
]:
    check = capability(caps)
    assert check.get("messageKey") == "diagnosticCapabilityMissing", check

# The Python test process is unrelated to Mihomo, even if its PID was reported.
for pid in ["", os.getpid(), 2147483647]:
    check = capability(granted, path=link, pid=pid)
    assert check["status"] == "ok" and check["message"] == binary + " " + granted, check
PY

printf 'bootstrap tests: PASS\n'
