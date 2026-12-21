#!/bin/sh
# Deploy, inspect, or roll back Form Studio in the Raspberry Pi serving checkout.
#
#   packaging/pi/deploy.sh deploy <ref>
#   packaging/pi/deploy.sh --status [--json]
#   packaging/pi/deploy.sh --rollback <ref> [--force]
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
SCRIPT_REPO=$(cd "$SCRIPT_DIR/../.." && pwd -P)

SERVING_DIR=${FORM_SERVING_DIR:-/home/pi/form-studio}
DATA_DIR=${FORM_DATA:-$HOME/FORM}
PORT=${FORM_PORT:-4173}
HEALTHZ_URL=${FORM_HEALTHZ_URL:-http://127.0.0.1:$PORT/healthz}
TOKEN_FILE=${FORM_TOKEN_FILE:-$DATA_DIR/http_api_token}
SMOKE_TIMEOUT=${FORM_SMOKE_TIMEOUT:-30}
SMOKE_INTERVAL=${FORM_SMOKE_INTERVAL:-1}
UNIT_NAME=${FORM_UNIT_NAME:-form-studio}

usage() {
  cat <<'EOF'
Usage:
  packaging/pi/deploy.sh deploy <ref>
  packaging/pi/deploy.sh --status [--json]
  packaging/pi/deploy.sh --rollback <ref> [--force]
EOF
}

MODE=""
REF=""
JSON=0
FORCE=0

if [ $# -eq 0 ]; then
  usage >&2
  exit 2
fi

case "$1" in
  deploy)
    MODE=deploy
    shift
    if [ $# -ne 1 ] || [ -z "${1:-}" ]; then
      echo "deploy.sh: deploy requires <ref>" >&2
      exit 2
    fi
    case "$1" in
      -*) echo "deploy.sh: unexpected option $1" >&2; exit 2 ;;
    esac
    REF=$1
    ;;
  --status)
    MODE=status
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        --json) JSON=1 ;;
        *) echo "deploy.sh: unknown option $1" >&2; exit 2 ;;
      esac
      shift
    done
    ;;
  --rollback)
    MODE=rollback
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        --force) FORCE=1 ;;
        -*) echo "deploy.sh: unknown option $1" >&2; exit 2 ;;
        *)
          if [ -z "$REF" ]; then
            REF=$1
          else
            echo "deploy.sh: unexpected argument $1" >&2
            exit 2
          fi
          ;;
      esac
      shift
    done
    if [ -z "$REF" ]; then
      echo "deploy.sh: --rollback requires <ref>" >&2
      exit 2
    fi
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "deploy.sh: unknown subcommand $1" >&2
    usage >&2
    exit 2
    ;;
esac

pick_python() {
  repo=$1
  if [ -n "${FORM_PYTHON:-}" ]; then
    printf '%s\n' "$FORM_PYTHON"
    return 0
  fi
  if [ -x "$repo/.venv/bin/python" ]; then
    printf '%s\n' "$repo/.venv/bin/python"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    command -v python3
    return 0
  fi
  command -v python
}

read_token() {
  if [ -r "$TOKEN_FILE" ]; then
    tr -d '[:space:]' < "$TOKEN_FILE"
  fi
}

redact_stream() {
  # Redact literal TOKEN (via env, never argv) plus Bearer / token= patterns.
  FORM_REDACT_TOKEN="$1" awk '
    BEGIN { tok = ENVIRON["FORM_REDACT_TOKEN"] }
    {
      line = $0
      if (tok != "") {
        idx = index(line, tok)
        while (idx > 0) {
          line = substr(line, 1, idx - 1) "[REDACTED]" substr(line, idx + length(tok))
          idx = index(line, tok)
        }
      }
      gsub(/Bearer[ \t]+[A-Za-z0-9._~+\/-]+=*/, "Bearer [REDACTED]", line)
      gsub(/([#?&]token=)[^& \t"\047]+/, "\\1[REDACTED]", line)
      print line
    }
  '
}

require_serving_checkout() {
  want_branch=${1:-}
  resolved_serving=$(cd "$SERVING_DIR" 2>/dev/null && pwd -P) || {
    echo "deploy.sh: serving checkout not found: $SERVING_DIR" >&2
    exit 1
  }
  resolved_pwd=$(pwd -P)
  if [ "$resolved_pwd" != "$resolved_serving" ]; then
    echo "deploy.sh: must be run from the serving checkout ($resolved_serving), not $resolved_pwd" >&2
    exit 1
  fi
  toplevel=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "deploy.sh: not a git repository: $resolved_pwd" >&2
    exit 1
  }
  resolved_top=$(cd "$toplevel" && pwd -P)
  if [ "$resolved_top" != "$resolved_serving" ]; then
    echo "deploy.sh: must be run at the root of $resolved_serving" >&2
    exit 1
  fi
  if [ -n "$(git status --porcelain)" ]; then
    echo "deploy.sh: serving checkout is dirty; commit or stash changes first" >&2
    exit 1
  fi
  if [ -n "$want_branch" ]; then
    branch=$(git symbolic-ref --short HEAD 2>/dev/null || true)
    if [ "$branch" != "$want_branch" ]; then
      echo "deploy.sh: serving checkout must be on $want_branch (currently: ${branch:-detached})" >&2
      exit 1
    fi
  fi
}

check_env_warnings() {
  repo=$1
  py=$2
  helper_root=$repo
  if [ ! -f "$helper_root/form/deploy.py" ]; then
    helper_root=$SCRIPT_REPO
  fi
  if [ -f "$helper_root/form/deploy.py" ]; then
    env_out=$("$py" "$helper_root/form/deploy.py" check-env --repo "$repo" 2>/dev/null || true)
    if [ -n "$env_out" ]; then
      printf '%s\n' "$env_out"
      echo "deploy.sh: run packaging/pi/setup.sh before restarting if dependencies or ports changed."
    fi
  fi
}

run_smoke() {
  tok=$1
  start_ts=$(date +%s)
  while :; do
    if [ -n "$tok" ]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "$HEALTHZ_URL" 2>/dev/null || true)
    else
      code=$(curl -s -o /dev/null -w '%{http_code}' "$HEALTHZ_URL" 2>/dev/null || true)
    fi
    if [ "$code" = "200" ]; then
      echo "smoke: /healthz returned 200"
      return 0
    fi
    now_ts=$(date +%s)
    elapsed=$((now_ts - start_ts))
    if [ "$elapsed" -ge "$SMOKE_TIMEOUT" ]; then
      echo "smoke: /healthz did not return 200 within ${SMOKE_TIMEOUT}s (last status: ${code:-000})" >&2
      echo "--- last 40 journal lines (tokens redacted) ---" >&2
      journalctl --user -u "$UNIT_NAME" -n 40 --no-pager 2>&1 | redact_stream "$tok" >&2 || true
      return 1
    fi
    sleep "$SMOKE_INTERVAL"
  done
}

do_status() {
  resolved_serving=$(cd "$SERVING_DIR" 2>/dev/null && pwd -P) || {
    echo "deploy.sh: serving checkout not found: $SERVING_DIR" >&2
    exit 1
  }
  sha=$(git -C "$resolved_serving" rev-parse --short HEAD 2>/dev/null || echo "unknown")
  ref=$(git -C "$resolved_serving" symbolic-ref --short HEAD 2>/dev/null || \
        git -C "$resolved_serving" describe --tags --exact-match HEAD 2>/dev/null || \
        echo "detached")
  unit=$(systemctl --user is-active "$UNIT_NAME" 2>/dev/null || true)
  [ -n "$unit" ] || unit="unknown"

  tok=$(read_token)
  hz_tmp=$(mktemp)
  trap 'rm -f "$hz_tmp"' EXIT
  if [ -n "$tok" ]; then
    hz_code=$(curl -s -o "$hz_tmp" -w '%{http_code}' -H "Authorization: Bearer $tok" "$HEALTHZ_URL" 2>/dev/null || echo "000")
  else
    hz_code=$(curl -s -o "$hz_tmp" -w '%{http_code}' "$HEALTHZ_URL" 2>/dev/null || echo "000")
  fi
  hz_body=$(cat "$hz_tmp" 2>/dev/null || true)
  rm -f "$hz_tmp"
  trap - EXIT

  py=$(pick_python "$resolved_serving")
  version=$(PYTHONPATH="$resolved_serving${PYTHONPATH:+:$PYTHONPATH}" "$py" -c 'import form; print(form.shown_version())' 2>/dev/null || echo "unknown")

  helper_root=$resolved_serving
  if [ ! -f "$helper_root/form/deploy.py" ]; then
    helper_root=$SCRIPT_REPO
  fi

  if [ "$JSON" = 1 ]; then
    "$py" "$helper_root/form/deploy.py" status-json \
      --checkout "$resolved_serving" \
      --ref "$ref" \
      --sha "$sha" \
      --unit "$unit" \
      --healthz-code "$hz_code" \
      --healthz-body "$hz_body" \
      --version "$version"
    return 0
  fi

  if [ "$hz_code" = "200" ]; then
    hz_text="ok (200)"
    # Prefer version from /healthz if available
    hz_ver=$(printf '%s' "$hz_body" | "$py" -c 'import json,sys; d=json.load(sys.stdin); print(d.get("version",""))' 2>/dev/null || true)
    if [ -n "$hz_ver" ]; then
      version=$hz_ver
    fi
  else
    hz_text="unreachable ($hz_code)"
  fi

  printf 'checkout: %s\n' "$resolved_serving"
  printf 'ref:      %s\n' "$ref"
  printf 'sha:      %s\n' "$sha"
  printf 'unit:     %s\n' "$unit"
  printf 'healthz:  %s\n' "$hz_text"
  printf 'version:  %s\n' "$version"
}

do_deploy() {
  require_serving_checkout "pi-shell-spike"
  py=$(pick_python "$PWD")

  git fetch origin
  if git show-ref --verify --quiet "refs/tags/$REF"; then
    git checkout --detach "$REF"
  else
    git merge --ff-only "$REF"
  fi

  check_env_warnings "$PWD" "$py"

  systemctl --user restart "$UNIT_NAME"
  tok=$(read_token)
  run_smoke "$tok"
}

do_rollback() {
  require_serving_checkout ""
  py=$(pick_python "$PWD")
  helper_root=$PWD
  if [ ! -f "$helper_root/form/deploy.py" ]; then
    helper_root=$SCRIPT_REPO
  fi

  set +e
  rb_why=$("$py" "$helper_root/form/deploy.py" check-rollback --repo "$PWD" --ref "$REF" --data "$DATA_DIR" 2>&1)
  rb_rc=$?
  set -e
  if [ "$rb_rc" -ne 0 ]; then
    if [ "$FORCE" = 1 ]; then
      echo "deploy.sh: WARNING (--force): $rb_why" >&2
    else
      echo "deploy.sh: refusing rollback to $REF: $rb_why" >&2
      echo "deploy.sh: pass --force only on the owner's word." >&2
      exit 2
    fi
  fi

  git checkout --detach "$REF"
  check_env_warnings "$PWD" "$py"

  systemctl --user restart "$UNIT_NAME"
  tok=$(read_token)
  run_smoke "$tok"
}

case "$MODE" in
  status) do_status ;;
  deploy) do_deploy ;;
  rollback) do_rollback ;;
esac
