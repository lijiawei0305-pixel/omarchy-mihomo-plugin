#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

TOOLS="$TMP/tools"
mkdir -p "$TOOLS" "$TMP/work"
for command in bash uname gzip sha256sum awk mktemp install chmod cp mv mkdir rm flock pgrep cat dirname head; do
  ln -s "/usr/bin/$command" "$TOOLS/$command"
done

FAKE_BINARY="$TMP/fake-mihomo"
cat > "$FAKE_BINARY" <<'SH'
#!/usr/bin/env bash
printf 'Mihomo Meta v1.19.36 test\n'
SH
chmod 700 "$FAKE_BINARY"
FAKE_ASSET="$TMP/mihomo-linux-amd64-v1.19.36.gz"
gzip -c "$FAKE_BINARY" > "$FAKE_ASSET"
DIGEST="$(sha256sum "$FAKE_ASSET" | awk '{print $1}')"
FAKE_RELEASE="$TMP/release.json"
cat > "$FAKE_RELEASE" <<EOF_RELEASE
{
  "tag_name": "v1.19.36",
  "assets": [
    {
      "name": "mihomo-linux-amd64-v1.19.36.gz",
      "digest": "sha256:$DIGEST"
    }
  ]
}
EOF_RELEASE

cat > "$TOOLS/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
output=""
for ((index = 1; index <= $#; index++)); do
  if [[ "${!index}" == "-o" ]]; then
    index=$((index + 1))
    output="${!index}"
  fi
done
url="${!#}"
if [[ "$url" == *api.github.com* ]]; then
  cat "$FAKE_RELEASE"
else
  cp "$FAKE_ASSET" "$output"
fi
SH
chmod 700 "$TOOLS/curl"

cat > "$TOOLS/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  *"show-environment"*) exit 0 ;;
  cat*) exit 1 ;;
  *" cat "*) exit 1 ;;
  *"enable --now"*) : > "$FAKE_READY"; exit 0 ;;
  *"daemon-reload"*) exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod 700 "$TOOLS/systemctl"

CORE_DIR="$TMP/data/omarchy-mihomo/core/bin"
PATH="$TOOLS" \
  XDG_DATA_HOME="$TMP/data" \
  OMARCHY_MIHOMO_VERSION=1.19.36 \
  OMARCHY_MIHOMO_CORE_BIN_DIR="$CORE_DIR" \
  FAKE_RELEASE="$FAKE_RELEASE" FAKE_ASSET="$FAKE_ASSET" \
  "$ROOT/bin/install-mihomo" > "$TMP/install.json"

grep -q '"installed":true' "$TMP/install.json"
[[ -x "$CORE_DIR/mihomo" ]]
[[ "$("$CORE_DIR/mihomo" -v)" == *'Mihomo Meta v1.19.36'* ]]
grep -qx "version=1.19.36" "$CORE_DIR/metadata"
grep -qx "asset=mihomo-linux-amd64-v1.19.36.gz" <(sed -n '2p' "$CORE_DIR/metadata")

# Re-running setup reuses the plugin-owned core and never downloads again.
PATH="$TOOLS" OMARCHY_MIHOMO_CORE_BIN_DIR="$CORE_DIR" \
  "$ROOT/bin/install-mihomo" > "$TMP/reuse.json"
grep -q '"reason":"plugin-core"' "$TMP/reuse.json"

# A normal system/PATH core wins over the plugin installer.
EXTERNAL="$TMP/external/mihomo"
mkdir -p "${EXTERNAL%/*}"
cat > "$EXTERNAL" <<'SH'
#!/usr/bin/env bash
echo 'external mihomo'
SH
chmod 700 "$EXTERNAL"
EXTERNAL_DIR="$TMP/external-core/bin"
PATH="${EXTERNAL%/*}:$TOOLS" OMARCHY_MIHOMO_CORE_BIN_DIR="$EXTERNAL_DIR" \
  "$ROOT/bin/install-mihomo" > "$TMP/existing.json"
grep -q '"reason":"existing-core"' "$TMP/existing.json"
[[ ! -e "$EXTERNAL_DIR/mihomo" ]]

# A bad GitHub digest leaves no partially installed core.
BAD_DIR="$TMP/bad/bin"
cat > "$FAKE_RELEASE" <<'EOF_BAD_RELEASE'
{
  "tag_name": "v1.19.36",
  "assets": [
    {
      "name": "mihomo-linux-amd64-v1.19.36.gz",
      "digest": "sha256:0000000000000000000000000000000000000000000000000000000000000000"
    }
  ]
}
EOF_BAD_RELEASE
set +e
PATH="$TOOLS" OMARCHY_MIHOMO_VERSION=1.19.36 OMARCHY_MIHOMO_CORE_BIN_DIR="$BAD_DIR" \
  FAKE_RELEASE="$FAKE_RELEASE" FAKE_ASSET="$FAKE_ASSET" \
  "$ROOT/bin/install-mihomo" > "$TMP/bad.out" 2> "$TMP/bad.err"
status=$?
set -e
[[ $status -ne 0 ]]
[[ ! -e "$BAD_DIR/mihomo" ]]
grep -q 'checksum mismatch' "$TMP/bad.err"

# Never download a second copy while a package-managed core is already
# running, even when its executable is outside PATH.
RUNNING_TOOLS="$TMP/running-tools"
mkdir -p "$RUNNING_TOOLS"
cat > "$RUNNING_TOOLS/pgrep" <<'SH'
#!/usr/bin/env bash
printf '4242\n'
SH
chmod 700 "$RUNNING_TOOLS/pgrep"
RUNNING_DIR="$TMP/running-core/bin"
running_install="$(PATH="$RUNNING_TOOLS:$TOOLS" OMARCHY_MIHOMO_CORE_BIN_DIR="$RUNNING_DIR" \
  "$ROOT/bin/install-mihomo")"
grep -q '"reason":"running-core"' <<<"$running_install"
[[ ! -e "$RUNNING_DIR/mihomo" ]]

# mihomo-setup sees the plugin-owned fallback only after PATH lookup fails.
CTL="$TMP/ctl"
cat > "$CTL" <<'SH'
#!/usr/bin/env bash
[[ -e "$FAKE_READY" ]] || exit 1
[[ "${1:-} ${2:-}" == "get /version" ]] || exit 2
printf '{"version":"fake"}\\n'
SH
chmod 700 "$CTL"
status_json="$(PATH="$TOOLS" XDG_DATA_HOME="$TMP/data" MIHOMO_CTL="$CTL" \
  "$ROOT/bin/mihomo-setup" status)"
python3 - "$status_json" "$TMP/data/omarchy-mihomo/core/bin/mihomo" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "needs-setup", data
assert data["binary"] is True, data
assert data["binaryPath"] == sys.argv[2], data
PY

setup_json="$(PATH="$TOOLS" XDG_CONFIG_HOME="$TMP/config" XDG_DATA_HOME="$TMP/data" \
  MIHOMO_CTL="$CTL" MIHOMO_SETUP_ATTEMPTS=1 FAKE_READY="$TMP/ready" \
  OMARCHY_MIHOMO_CORE_BIN_DIR="$CORE_DIR" "$ROOT/bin/mihomo-setup" setup)"
python3 - "$setup_json" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "ready", data
assert data["managed"] is True, data
PY
service="$TMP/config/systemd/user/omarchy-mihomo.service"
grep -Fq "ExecStart=\"$CORE_DIR/mihomo\"" "$service"

# A system-level unit blocks plugin-managed setup instead of creating a second
# service beside it.
rm -f "$TMP/ready"
cat > "$TOOLS/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  *"is-active"*) printf 'active\\n'; exit 0 ;;
  *"is-enabled"*) printf 'enabled\\n'; exit 0 ;;
  *"show-environment"*) exit 0 ;;
  *" cat "*) exit 1 ;;
  cat*) exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod 700 "$TOOLS/systemctl"
conflict_json="$(PATH="$TOOLS" XDG_CONFIG_HOME="$TMP/config" XDG_DATA_HOME="$TMP/data" \
  MIHOMO_CTL="$CTL" OMARCHY_MIHOMO_CORE_BIN_DIR="$CORE_DIR" \
  "$ROOT/bin/mihomo-setup" status)"
python3 - "$conflict_json" <<'PY'
import json
import sys
data = json.loads(sys.argv[1])
assert data["state"] == "service-conflict", data
PY

printf 'mihomo installer tests: PASS\n'

