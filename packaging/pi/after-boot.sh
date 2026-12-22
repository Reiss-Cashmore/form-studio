#!/bin/sh
# What to run on the Raspberry Pi after a power cycle: show what is up, and bring up what is not.
#
#   packaging/pi/after-boot.sh --check [--json]    # read-only; exit 0 when everything is up, 1 otherwise
#   packaging/pi/after-boot.sh --up [--json]       # start what can be started without sudo, then check
#   packaging/pi/after-boot.sh --up --sudo         # also run `sudo systemctl start caddy avahi-daemon`
#
# Never prints the API token; the token file is only checked for its mode (0600).
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
SERVING_DIR=${FORM_SERVING_DIR:-/home/pi/form-studio}
DATA_DIR=${FORM_DATA:-$HOME/FORM}
TOKEN_FILE=${FORM_TOKEN_FILE:-$DATA_DIR/http_api_token}
PORT=${FORM_PORT:-4173}
HEALTHZ_URL=${FORM_HEALTHZ_URL:-http://127.0.0.1:$PORT/healthz}
TLS_HEALTHZ_URL=${FORM_TLS_HEALTHZ_URL:-https://formstudio.local:8443/healthz}
CA_CER=${FORM_CA_CER:-/var/lib/form-studio/ca.cer}
CADDYFILE=${FORM_CADDYFILE:-/etc/caddy/Caddyfile}
UNIT_NAME=${FORM_UNIT_NAME:-form-studio}
MIN_FREE_MB=${FORM_MIN_FREE_MB:-1024}
HEALTHZ_TIMEOUT=${FORM_HEALTHZ_TIMEOUT:-30}
HEALTHZ_INTERVAL=${FORM_HEALTHZ_INTERVAL:-1}

MODE=check
JSON=0
SUDO=0
for arg in "$@"; do
  case "$arg" in
    --check) MODE=check ;;
    --up) MODE=up ;;
    --json) JSON=1 ;;
    --sudo) SUDO=1 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "after-boot.sh: unknown option $arg (--check, --up, --json, --sudo)" >&2; exit 2 ;;
  esac
done
if [ "$SUDO" = 1 ] && [ "$MODE" != "up" ]; then
  echo "after-boot.sh: --sudo is only valid with --up" >&2
  exit 2
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/form-after-boot.XXXXXX") || {
  echo "after-boot.sh: could not create a temporary directory" >&2
  exit 2
}
trap 'rm -rf "$TMP"' 0 1 2 15

CHECK_N=0
ACTION_N=0

add_check() {
  # add_check <name> <0|1> <detail>
  CHECK_N=$((CHECK_N + 1))
  printf '%s\n' "$1" > "$TMP/$CHECK_N.name"
  printf '%s\n' "$2" > "$TMP/$CHECK_N.ok"
  printf '%s\n' "$3" | tr '\n\t' '  ' | sed 's/[[:space:]]*$//' > "$TMP/$CHECK_N.detail"
}

add_action() {
  ACTION_N=$((ACTION_N + 1))
  printf '%s\n' "$1" | tr '\n\t' '  ' > "$TMP/action.$ACTION_N"
}

read_token() {
  if [ -r "$TOKEN_FILE" ]; then
    tr -d '[:space:]' < "$TOKEN_FILE"
  fi
}

last_line() {
  printf '%s\n' "$1" | sed '/^[[:space:]]*$/d' | tail -n 1
}

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/	/\\t/g'
}

check_services() {
  state=$(systemctl is-active caddy 2>/dev/null || true)
  [ -n "$state" ] || state=unknown
  if [ "$state" = "active" ]; then add_check caddy 1 "$state"; else add_check caddy 0 "$state"; fi

  state=$(systemctl is-active avahi-daemon 2>/dev/null || true)
  [ -n "$state" ] || state=unknown
  if [ "$state" = "active" ]; then add_check avahi-daemon 1 "$state"; else add_check avahi-daemon 0 "$state"; fi

  active=$(systemctl --user is-active "$UNIT_NAME" 2>/dev/null || true)
  [ -n "$active" ] || active=unknown
  enabled=$(systemctl --user is-enabled "$UNIT_NAME" 2>/dev/null || true)
  [ -n "$enabled" ] || enabled=unknown
  if [ "$active" = "active" ] && [ "$enabled" = "enabled" ]; then
    add_check "$UNIT_NAME" 1 "active, enabled"
  else
    add_check "$UNIT_NAME" 0 "active=$active, enabled=$enabled"
  fi
}

check_deploy() {
  if [ ! -f "$SCRIPT_DIR/deploy.sh" ]; then
    add_check deploy 0 "deploy.sh not found beside after-boot.sh"
    return 0
  fi
  if out=$(sh "$SCRIPT_DIR/deploy.sh" --status 2>&1); then
    sha=$(printf '%s\n' "$out" | sed -n 's/^sha:[[:space:]]*//p' | head -n 1)
    hz=$(printf '%s\n' "$out" | sed -n 's/^healthz:[[:space:]]*//p' | head -n 1)
    [ -n "$sha" ] || sha=unknown
    [ -n "$hz" ] || hz=unknown
    case "$hz" in
      ok*) add_check deploy 1 "sha $sha; healthz $hz" ;;
      *) add_check deploy 0 "sha $sha; healthz $hz" ;;
    esac
  else
    rc=$?
    add_check deploy 0 "deploy.sh --status failed (exit $rc): $(last_line "$out")"
  fi
}

check_tls() {
  code=$(curl -sk -o /dev/null -w '%{http_code}' "$TLS_HEALTHZ_URL" 2>/dev/null || true)
  [ -n "$code" ] || code=000
  if [ "$code" = "200" ]; then add_check tls-healthz 1 "$code"; else add_check tls-healthz 0 "$code"; fi
}

check_ca() {
  if [ -f "$CA_CER" ]; then add_check ca-root 1 "present ($CA_CER)"; else add_check ca-root 0 "missing ($CA_CER)"; fi
}

check_token() {
  if [ ! -f "$TOKEN_FILE" ]; then
    add_check token-mode 0 "missing ($TOKEN_FILE)"
    return 0
  fi
  mode=$(stat -c '%a' "$TOKEN_FILE" 2>/dev/null || true)
  case "$mode" in
    600|0600) add_check token-mode 1 "0600" ;;
    *) add_check token-mode 0 "mode ${mode:-unknown}; expected 0600" ;;
  esac
}

check_mdns() {
  if ip=$(python3 -c "import socket; print(socket.gethostbyname('formstudio.local'))" 2>/dev/null) && [ -n "$ip" ]; then
    add_check mdns 1 "$ip"
  else
    add_check mdns 0 "could not resolve formstudio.local"
  fi
}

has_global_protocols() {
  awk '
    BEGIN { in_servers = 0; depth = 0; found = 0 }
    {
      line = $0
      sub(/#.*/, "", line)
      if (!in_servers && line ~ /^[[:space:]]*servers[[:space:]]*\{/) {
        in_servers = 1
        depth = 0
      }
      if (in_servers) {
        if (line ~ /^[[:space:]]*protocols[[:space:]]+h1[[:space:]]+h2[[:space:]]*$/) found = 1
        opens = gsub(/\{/, "{", line)
        closes = gsub(/\}/, "}", line)
        depth += opens - closes
        if (depth <= 0) in_servers = 0
      }
    }
    END { exit(found ? 0 : 1) }
  ' "$CADDYFILE"
}

check_caddy_config() {
  if [ ! -r "$CADDYFILE" ]; then
    add_check caddy-config 0 "cannot read $CADDYFILE (may need sudo)"
    return 0
  fi
  if ! command -v caddy >/dev/null 2>&1; then
    add_check caddy-config 0 "caddy is not installed"
    return 0
  fi
  if val_out=$(caddy validate --config "$CADDYFILE" 2>&1); then val_rc=0; else val_rc=$?; fi
  proto_ok=0
  if has_global_protocols; then proto_ok=1; fi
  if [ "$val_rc" -eq 0 ] && [ "$proto_ok" -eq 1 ]; then
    add_check caddy-config 1 "valid; global servers protocols h1 h2 present"
    return 0
  fi
  if [ "$val_rc" -ne 0 ]; then
    reason=$(last_line "$val_out")
    case "$val_out" in
      *[Pp]ermission\ denied*|*"operation not permitted"*)
        add_check caddy-config 0 "validation refused (may need sudo): ${reason:-exit $val_rc}" ;;
      *)
        add_check caddy-config 0 "validation failed (exit $val_rc): ${reason:-no output}" ;;
    esac
    return 0
  fi
  add_check caddy-config 0 "global servers block with protocols h1 h2 missing"
}


check_git() {
  if ! git -C "$SERVING_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    add_check serving-git 0 "not a git checkout: $SERVING_DIR"
    return 0
  fi
  branch=$(git -C "$SERVING_DIR" symbolic-ref --short HEAD 2>/dev/null || echo detached)
  dirty=$(git -C "$SERVING_DIR" status --porcelain 2>/dev/null || true)
  if [ -z "$dirty" ] && [ "$branch" = "pi-shell-spike" ]; then
    add_check serving-git 1 "clean, on pi-shell-spike"
  elif [ -z "$dirty" ]; then
    add_check serving-git 0 "clean, but on $branch (expected pi-shell-spike)"
  else
    count=$(printf '%s\n' "$dirty" | wc -l | tr -d ' ')
    add_check serving-git 0 "dirty ($count changed), on $branch"
  fi
}

check_ghostex() {
  missing=""
  if pgrep -f gxserver >/dev/null 2>&1; then :; else missing="gxserver"; fi
  if pgrep -f Ghostex >/dev/null 2>&1; then :; else
    if [ -n "$missing" ]; then missing="$missing, Ghostex"; else missing="Ghostex"; fi
  fi
  if [ -z "$missing" ]; then
    add_check ghostex 1 "gxserver running; Ghostex running"
  else
    add_check ghostex 0 "not running: $missing (open Ghostex on the desktop)"
  fi
}

check_disk() {
  if [ ! -d "$DATA_DIR" ]; then
    add_check disk-space 0 "missing $DATA_DIR"
    return 0
  fi
  avail_kb=$(df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $4}') || avail_kb=""
  case "$avail_kb" in
    ''|*[!0-9]*)
      add_check disk-space 0 "could not read free space under $DATA_DIR"
      ;;
    *)
      human=$(df -Ph "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print $4}') || human="${avail_kb}K"
      [ -n "$human" ] || human="${avail_kb}K"
      min_kb=$((MIN_FREE_MB * 1024))
      if [ "$avail_kb" -ge "$min_kb" ]; then
        add_check disk-space 1 "$human free under $DATA_DIR"
      else
        add_check disk-space 0 "$human free under $DATA_DIR (below ${MIN_FREE_MB} MB)"
      fi
      ;;
  esac
}

run_checks() {
  CHECK_N=0
  check_services
  check_deploy
  check_tls
  check_ca
  check_token
  check_mdns
  check_caddy_config
  check_git
  check_ghostex
  check_disk
}

poll_local_healthz() {
  tok=$(read_token)
  start_ts=$(date +%s)
  while :; do
    if [ -n "$tok" ]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "$HEALTHZ_URL" 2>/dev/null || true)
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' "$HEALTHZ_URL" 2>/dev/null || true)
    fi
    if [ "$code" = "200" ]; then return 0; fi
    now_ts=$(date +%s)
    if [ $((now_ts - start_ts)) -ge "$HEALTHZ_TIMEOUT" ]; then return 1; fi
    sleep "$HEALTHZ_INTERVAL"
  done
}

do_up() {
  ACTION_N=0
  enabled=$(systemctl --user is-enabled "$UNIT_NAME" 2>/dev/null || true)
  if [ "$enabled" != "enabled" ]; then
    if systemctl --user enable "$UNIT_NAME" >/dev/null 2>&1; then
      add_action "systemctl --user enable $UNIT_NAME: ok"
    else
      add_action "systemctl --user enable $UNIT_NAME: failed"
    fi
  fi

  active=$(systemctl --user is-active "$UNIT_NAME" 2>/dev/null || true)
  if [ "$active" != "active" ]; then
    if systemctl --user start "$UNIT_NAME" >/dev/null 2>&1; then
      add_action "systemctl --user start $UNIT_NAME: ok"
    else
      add_action "systemctl --user start $UNIT_NAME: failed"
    fi
    if poll_local_healthz; then
      add_action "healthz: 200 within ${HEALTHZ_TIMEOUT}s"
    else
      add_action "healthz: did not return 200 within ${HEALTHZ_TIMEOUT}s"
    fi
  fi

  caddy_state=$(systemctl is-active caddy 2>/dev/null || true)
  avahi_state=$(systemctl is-active avahi-daemon 2>/dev/null || true)
  if [ "$caddy_state" != "active" ] || [ "$avahi_state" != "active" ]; then
    cmd="sudo systemctl start caddy avahi-daemon"
    if [ "$SUDO" = 1 ]; then
      if sudo systemctl start caddy avahi-daemon; then
        add_action "$cmd: ok"
      else
        add_action "$cmd: failed"
      fi
    else
      add_action "skipped (needs sudo): $cmd"
    fi
  fi
  add_action "hint: if Ghostex is not running, open Ghostex on the desktop"
}

compute_overall() {
  overall=1
  i=1
  while [ "$i" -le "$CHECK_N" ]; do
    ok=$(cat "$TMP/$i.ok")
    if [ "$ok" != "1" ]; then overall=0; fi
    i=$((i + 1))
  done
}

output_text() {
  a=1
  while [ "$a" -le "$ACTION_N" ]; do
    printf 'up: %s\n' "$(cat "$TMP/action.$a")"
    a=$((a + 1))
  done
  i=1
  while [ "$i" -le "$CHECK_N" ]; do
    if [ "$(cat "$TMP/$i.ok")" = "1" ]; then
      name=$(cat "$TMP/$i.name")
      detail=$(cat "$TMP/$i.detail")
      if [ -n "$detail" ]; then printf '%s: ok (%s)\n' "$name" "$detail"; else printf '%s: ok\n' "$name"; fi
    fi
    i=$((i + 1))
  done
  # Failing lines last.
  i=1
  while [ "$i" -le "$CHECK_N" ]; do
    if [ "$(cat "$TMP/$i.ok")" != "1" ]; then
      name=$(cat "$TMP/$i.name")
      detail=$(cat "$TMP/$i.detail")
      if [ -n "$detail" ]; then printf '%s: FAIL (%s)\n' "$name" "$detail"; else printf '%s: FAIL\n' "$name"; fi
    fi
    i=$((i + 1))
  done
}

output_json() {
  printf '{\n  "overall": %s,\n  "checks": {\n' "$([ "$overall" = 1 ] && echo true || echo false)"
  i=1
  while [ "$i" -le "$CHECK_N" ]; do
    name=$(cat "$TMP/$i.name")
    ok=$(cat "$TMP/$i.ok")
    detail=$(cat "$TMP/$i.detail")
    if [ "$ok" = "1" ]; then bool=true; status=ok; else bool=false; status=failed; fi
    if [ "$i" -gt 1 ]; then printf ',\n'; fi
    printf '    "%s": {"ok": %s, "status": "%s", "detail": "%s"}' \
      "$(json_escape "$name")" "$bool" "$status" "$(json_escape "$detail")"
    i=$((i + 1))
  done
  printf '\n  },\n  "actions": ['
  a=1
  while [ "$a" -le "$ACTION_N" ]; do
    if [ "$a" -gt 1 ]; then printf ','; fi
    printf '\n    "%s"' "$(json_escape "$(cat "$TMP/action.$a")")"
    a=$((a + 1))
  done
  if [ "$ACTION_N" -gt 0 ]; then printf '\n  '; fi
  printf ']\n}\n'
}

if [ "$MODE" = "up" ]; then
  do_up
fi
run_checks
if [ "$JSON" = 1 ]; then
  compute_overall
  output_json
else
  compute_overall
  output_text
fi
if [ "$overall" = 1 ]; then exit 0; else exit 1; fi
