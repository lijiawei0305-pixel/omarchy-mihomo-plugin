#!/usr/bin/env bash
set -euo pipefail

# Exercise the System Proxy contract without changing the host desktop proxy.
# The fake controller response is served by curl, while a local TCP listener
# is created only for the final success case.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/mihomo-sysproxy.XXXXXXXX")"
trap 'kill "${LISTENER_PID:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT

export FAKE="$TMP/fake"
mkdir -p "$FAKE" "$TMP/config"
export XDG_CONFIG_HOME="$TMP/config"
export XDG_STATE_HOME="$TMP/state"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$TMP/unused"
DROPIN="$XDG_CONFIG_HOME/environment.d/99-mihomo-proxy.conf"
STATE="$XDG_STATE_HOME/omarchy-mihomo/sysproxy"
CTL="$ROOT/bin/mihomo-ctl"

cat >"$FAKE/pgrep" <<'SH'
#!/usr/bin/env bash
exit 1
SH

cat >"$FAKE/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${FAKE_CONFIG_MODE:-mixed}" == "port-only" ]]; then
  body='{"port":7890}'
else
  body="{\"mixed-port\":${FAKE_MIXED_PORT:-7890}}"
fi
outfile=""
write_out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) outfile="$2"; shift 2 ;;
    --write-out) write_out="$2"; shift 2 ;;
    --request|--max-time|--unix-socket|--header|--data|--data-binary) shift 2 ;;
    --disable|--silent|--show-error|--noproxy) shift ;;
    *) shift ;;
  esac
done
if [[ -n "$outfile" ]]; then
  printf '%s' "$body" > "$outfile"
  [[ "$write_out" == "%{http_code}" ]] && printf '200'
else
  printf '%s\n200\n' "$body"
fi
SH

cat >"$FAKE/gsettings" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "${NO_GSETTINGS:-}" != 1 ]] || exit 1
path="$FAKE/${2#org.gnome.system.}.$3"
case "$1" in
  get)
    if [[ -f "$path" ]]; then cat "$path"; exit; fi
    case "$3" in
      mode) echo "'none'" ;;
      host) echo "''" ;;
      port) echo 0 ;;
      use-authentication) echo false ;;
      ignore-hosts) echo "['localhost']" ;;
      *) exit 1 ;;
    esac ;;
  set)
    [[ "${FAIL_KEY:-}" != "${path##*/}" ]] || exit 1
    printf '%s\n' "$4" > "$path" ;;
  *) exit 1 ;;
esac
SH

cat >"$FAKE/dbus-update-activation-environment" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE/dbus"
SH

cat >"$FAKE/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == --user && "${NO_SYSTEMD:-}" != 1 ]] || exit 1
case "$2" in
  show-environment)
    for path in "$FAKE"/var.*; do
      [[ -f "$path" ]] || continue
      printf '%s=%s\n' "${path##*.}" "$(<"$path")"
    done ;;
  set-environment)
    [[ "${FAIL_ENV:-}" != 1 ]] || exit 1
    [[ "${IGNORE_ENV:-}" != 1 ]] || exit 0
    shift 2
    for arg; do printf '%s' "${arg#*=}" > "$FAKE/var.${arg%%=*}"; done ;;
  unset-environment)
    [[ "${FAIL_ENV:-}" != 1 ]] || exit 1
    [[ "${REFILL_ENV:-}" != 1 ]] || exit 0
    shift 2
    for arg; do rm -f "$FAKE/var.$arg"; done ;;
  *) exit 1 ;;
esac
SH

chmod 700 "$FAKE"/*
export PATH="$FAKE:/usr/bin:/bin"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

fail_cmd() {
  if "$ROOT/bin/mihomo-ctl" sysproxy on 127.0.0.1 "$1" >"$TMP/out" 2>"$TMP/err"; then
    echo "expected failure for port $1" >&2
    exit 1
  fi
}

# A regular HTTP port is not accepted as a mixed-port substitute.
export FAKE_CONFIG_MODE=port-only
fail_cmd "$PORT"
grep -Fq "requires Mihomo mixed-port $PORT" "$TMP/out"

# The controller must report the requested mixed-port, and a real listener
# must exist before the desktop proxy is changed.
export FAKE_CONFIG_MODE=mixed
export FAKE_MIXED_PORT="$PORT"
MISMATCH_PORT=$((PORT == 65535 ? PORT - 1 : PORT + 1))
fail_cmd "$MISMATCH_PORT"
grep -Fq "requires Mihomo mixed-port $MISMATCH_PORT" "$TMP/out"
fail_cmd "$PORT"
grep -Fq "not listening on mixed-port $PORT" "$TMP/out"

PORT="$PORT" python3 - <<'PY' &
import socket
import os
import select

servers = [socket.socket(), socket.socket()]
for server, port in zip(servers, (int(os.environ["PORT"]), 0)):
    server.bind(("127.0.0.1", port))
    server.listen()
with open(os.path.join(os.environ['FAKE'], 'next-port'), 'w') as stream:
    print(servers[1].getsockname()[1], file=stream)
while True:
    for server in select.select(servers, [], [])[0]:
        connection, _ = server.accept()
        connection.close()
PY
LISTENER_PID=$!
for _ in $(seq 1 20); do
  if /usr/bin/bash -c "exec 3<>/dev/tcp/127.0.0.1/$PORT" >/dev/null 2>&1; then break; fi
  sleep 0.05
done

if "$ROOT/bin/mihomo-ctl" sysproxy on evil.example "$PORT" >"$TMP/out" 2>"$TMP/err"; then
  echo "expected non-local system proxy host to be rejected" >&2
  exit 1
fi
grep -Fq "system proxy host must be local" "$TMP/out"

if "$CTL" sysproxy on ::1 "$PORT" >"$TMP/out" 2>"$TMP/err"; then
  echo "IPv4 listener accepted for IPv6 proxy" >&2
  exit 1
fi
fail_cmd 18446744073709551617
grep -Fq 'sysproxy port required' "$TMP/out"

# An unrelated desktop or session proxy must survive a no-op off, initial
# enable, a mixed-port change and the final off, even across processes.
printf "'manual'\n" > "$FAKE/proxy.mode"
printf "'previous.example'\n" > "$FAKE/proxy.http.host"
printf '8080\n' > "$FAKE/proxy.http.port"
printf 'true\n' > "$FAKE/proxy.http.use-authentication"
printf 'http://previous.example:8080' > "$FAKE/var.http_proxy"
printf '' > "$FAKE/var.HTTP_PROXY"
printf 'internal.example' > "$FAKE/var.NO_PROXY"
"$CTL" set-lang zh >/dev/null
"$CTL" sysproxy off >/dev/null
[[ "$(<"$FAKE/proxy.mode")" == "'manual'" && "$(<"$FAKE/var.http_proxy")" == 'http://previous.example:8080' ]]
grep -Fq '"enabled":false' <<< "$("$CTL" sysproxy status)"

result="$("$CTL" sysproxy on 127.0.0.1 "$PORT")"
grep -Fq '"ok":true' <<<"$result"
[[ "$(stat -c %a "$STATE")" == 600 ]]
[[ "$(<"$FAKE/proxy.http.use-authentication")" == false ]]
grep -Fq "ALL_PROXY=socks5://127.0.0.1:$PORT" "$DROPIN"
grep -Fq "http_proxy=http://127.0.0.1:$PORT" "$FAKE/dbus"
grep -Fq '"enabled":true' <<< "$("$CTL" sysproxy status)"
NEXT_PORT="$(<"$FAKE/next-port")"
FAIL_ENV=1 FAKE_MIXED_PORT="$NEXT_PORT" fail_cmd "$NEXT_PORT"
[[ "$(<"$FAKE/proxy.http.port")" == "$PORT" && "$(<"$FAKE/var.http_proxy")" == "http://127.0.0.1:$PORT" ]]
grep -Fq "http_proxy=http://127.0.0.1:$PORT" "$DROPIN"
FAKE_MIXED_PORT="$NEXT_PORT" "$CTL" sysproxy on 127.0.0.1 "$NEXT_PORT" >/dev/null
[[ "$(<"$FAKE/proxy.socks.port")" == "$NEXT_PORT" && "$(<"$FAKE/var.https_proxy")" == "http://127.0.0.1:$NEXT_PORT" ]]
printf 'http://changed.example:3128' > "$FAKE/var.HTTPS_PROXY"
"$CTL" sysproxy off >/dev/null
[[ ! -e "$DROPIN" && ! -e "$STATE" ]]
[[ "$(<"$FAKE/proxy.http.host")" == "'previous.example'" && "$(<"$FAKE/proxy.http.port")" == 8080 ]]
[[ "$(<"$FAKE/proxy.http.use-authentication")" == true ]]
[[ "$(<"$FAKE/var.http_proxy")" == 'http://previous.example:8080' && "$(<"$FAKE/var.NO_PROXY")" == internal.example ]]
[[ "$(<"$FAKE/var.HTTPS_PROXY")" == 'http://changed.example:3128' ]]
[[ -f "$FAKE/var.HTTP_PROXY" && ! -s "$FAKE/var.HTTP_PROXY" && ! -e "$FAKE/var.all_proxy" ]]
grep -Fxq 'HTTPS_PROXY=http://changed.example:3128' "$FAKE/dbus"
grep -Fxq 'all_proxy=' "$FAKE/dbus"
grep -Fq '"language":"zh"' <<< "$("$CTL" lang)"

# Roll back partial writes and reject silent failures.
FAIL_KEY=proxy.https.port fail_cmd "$PORT"
FAIL_ENV=1 fail_cmd "$PORT"
IGNORE_ENV=1 fail_cmd "$PORT"
[[ ! -e "$DROPIN" && ! -e "$STATE" ]]
[[ "$(<"$FAKE/proxy.http.host")" == "'previous.example'" && "$(<"$FAKE/proxy.http.port")" == 8080 ]]

NO_SYSTEMD=1 "$CTL" sysproxy on 127.0.0.1 "$PORT" >/dev/null
[[ ! -e "$DROPIN" ]]
grep -Fq '"backend":"gsettings"' <<< "$(NO_SYSTEMD=1 "$CTL" sysproxy status)"
if FAIL_KEY=proxy.http.port NO_SYSTEMD=1 "$CTL" sysproxy off >/dev/null; then exit 1; fi
[[ "$(<"$FAKE/proxy.http.host")" == "'127.0.0.1'" ]]
printf "'changed.example'\n" > "$FAKE/proxy.http.host"
grep -Fq '"enabled":true' <<< "$(NO_SYSTEMD=1 "$CTL" sysproxy status)"
NO_SYSTEMD=1 "$CTL" sysproxy off >/dev/null
[[ "$(<"$FAKE/proxy.http.host")" == "'changed.example'" && "$(<"$FAKE/proxy.http.port")" == "$PORT" ]]
[[ "$(<"$FAKE/proxy.https.host")" == "''" && "$(<"$FAKE/proxy.socks.host")" == "''" ]]

# Changing desktop mode elsewhere must not discard the previous authentication setting.
printf 'true\n' > "$FAKE/proxy.http.use-authentication"
NO_SYSTEMD=1 "$CTL" sysproxy on 127.0.0.1 "$PORT" >/dev/null
printf "'none'\n" > "$FAKE/proxy.mode"
NO_SYSTEMD=1 "$CTL" sysproxy off >/dev/null
[[ "$(<"$FAKE/proxy.mode")" == "'none'" && "$(<"$FAKE/proxy.http.use-authentication")" == true ]]

NO_GSETTINGS=1 "$CTL" sysproxy on 127.0.0.1 "$PORT" >/dev/null
printf 'http://user.example:8080' > "$FAKE/var.http_proxy"
grep -Fq '"backend":"env"' <<< "$(NO_GSETTINGS=1 "$CTL" sysproxy status)"
if FAIL_ENV=1 NO_GSETTINGS=1 "$CTL" sysproxy off >/dev/null; then exit 1; fi
[[ -f "$STATE" ]]
REFILL_ENV=1 NO_GSETTINGS=1 "$CTL" sysproxy off >/dev/null
[[ ! -e "$STATE" && ! -e "$DROPIN" ]]
[[ "$(<"$FAKE/var.http_proxy")" == 'http://user.example:8080' && ! -s "$FAKE/var.all_proxy" ]]
grep -Fxq 'http_proxy=http://user.example:8080' "$FAKE/dbus"

# Legacy versions kept the UI flag and drop-in only.
"$CTL" sysproxy on 127.0.0.1 "$PORT" >/dev/null
rm "$STATE"
grep -Fq '"enabled":true' <<< "$("$CTL" sysproxy status)"
"$CTL" sysproxy off >/dev/null
[[ ! -e "$DROPIN" && "$(<"$FAKE/proxy.mode")" == "'none'" && ! -s "$FAKE/var.http_proxy" ]]

NO_SYSTEMD=1 "$CTL" sysproxy on 127.0.0.1 "$PORT" >/dev/null
rm "$STATE"
printf "'user.example'\n" > "$FAKE/proxy.http.host"
grep -Fq '"enabled":true' <<< "$(NO_SYSTEMD=1 "$CTL" sysproxy status)"
NO_SYSTEMD=1 "$CTL" sysproxy off >/dev/null
[[ "$(<"$FAKE/proxy.http.host")" == "'user.example'" && "$(<"$FAKE/proxy.https.host")" == "''" ]]

printf 'custom=true\n' > "$DROPIN"
fail_cmd "$PORT"
"$CTL" sysproxy off >/dev/null
[[ "$(<"$DROPIN")" == 'custom=true' ]]

printf 'system proxy tests: PASS\n'
