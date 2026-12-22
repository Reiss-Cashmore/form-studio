#!/bin/sh
# Form Studio on a Raspberry Pi 5 (aarch64, Debian trixie): the engine headless, PrusaSlicer from apt. The runbook is
# packaging/pi/README.md.
#
#   packaging/pi/setup.sh --check          # report what is missing; install nothing
#   packaging/pi/setup.sh                  # ask before each step that installs something
#   packaging/pi/setup.sh --yes            # no prompts (FORM_YES=1 is the same)
#   packaging/pi/setup.sh --edge-only      # install only the Caddy TLS edge and export the CA root
#   FORM_DIR=~/form-studio FORM_SOURCE=<git url> packaging/pi/setup.sh   # clone first into FORM_DIR (default: this checkout)
#   FORM_DATA=~/FORM FORM_PORT=4173 packaging/pi/setup.sh                # what goes into studio.toml
#
# Steps: the apt packages (git, curl, build-essential, xvfb, prusa-slicer and the system libraries OCP links), uv, the
# checkout's .venv (what run.sh does), the native ports when Rust is there, the Xvfb wrapper for PrusaSlicer, the
# PrusaSlicer bundles Debian ships seeded into ~/.config/PrusaSlicer/vendor (the adapter reads that folder first, so
# presets resolve without the program ever being opened), ~/.config/form-studio/studio.toml from studio.toml.example
# (never over one that exists), a systemd user unit, then `form setup --check` so you see what the app would.
# It never runs a fix from `form setup`, never uses sudo without saying so, and is for aarch64 machines only
# (install.sh is for the others).
set -eu

cd "$(dirname "$0")/../.."
SELF=$PWD/packaging/pi
CHECK=0
EDGE_ONLY=0
YES=${FORM_YES:-0}
for a in "$@"; do
  case "$a" in
    --check) CHECK=1 ;;
    --edge-only) EDGE_ONLY=1 ;;
    --yes|-y) YES=1 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "setup.sh: unknown option $a (--check, --yes, --edge-only)" >&2; exit 2 ;;
  esac
done
FORM_DIR=${FORM_DIR:-$PWD}
FORM_DATA=${FORM_DATA:-$HOME/FORM}
FORM_PORT=${FORM_PORT:-4173}
case "$FORM_DIR" in "~/"*) FORM_DIR=$HOME/${FORM_DIR#~/} ;; esac
case "$FORM_DATA" in "~/"*) FORM_DATA=$HOME/${FORM_DATA#~/} ;; esac

bold() { printf '\033[1m%s\033[0m\n' "$1"; }
has_tty() { (exec </dev/tty) 2>/dev/null; }
ask() {  # ask "question" -> 0 for yes; reads the terminal even when piped
  if [ "$YES" = 1 ]; then return 0; fi
  printf '%s [Y/n] ' "$1"
  if has_tty; then read -r a </dev/tty || a=""; else a="n"; echo "n (no terminal: --yes or FORM_YES=1 to say yes)"; fi
  case "$a" in n|N|no|No) return 1 ;; *) return 0 ;; esac
}
need() { if [ "$CHECK" = 1 ]; then bold "missing: $1"; fi; }
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"

# ---------------------------------------------------------------- the machine
arch=$(uname -m)
if [ "$arch" != aarch64 ]; then
  echo "setup.sh is for a Raspberry Pi 5 (Linux aarch64); this machine reports $arch. Use install.sh." >&2
  exit 1
fi
if [ -r /etc/os-release ]; then . /etc/os-release; fi
case "${VERSION_CODENAME:-}" in
  trixie) ;;
  "") echo "Note: could not read /etc/os-release. PrusaSlicer 2.9.2 is in Debian trixie (Raspberry Pi OS trixie); bookworm has 2.5.0." >&2 ;;
  *) echo "Note: $PRETTY_NAME. PrusaSlicer from apt is 2.9.2 on trixie, 2.5.0 on ${VERSION_CODENAME}; older ones may not slice every recipe." >&2 ;;
esac
mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
if [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -lt 15000 ]; then
  echo "Note: ${mem_mb} MB RAM. The unit file sets FORM_KERNEL_WORKER_MB=1536 (two workers); add 2 GB of zram (apt install zram-tools), and stop the service while the whole test suite runs." >&2
fi

if [ "$EDGE_ONLY" = 0 ]; then
# ---------------------------------------------------------------- apt packages
PKGS="git curl build-essential xvfb prusa-slicer libgl1 libegl1 libxrender1 libxext6 libxi6 libsm6 caddy openssl"
missing=""
for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || missing="$missing $p"; done
if [ -n "$missing" ]; then
  need "apt install:$missing"
  if [ "$CHECK" = 0 ] && ask "Install$missing with apt (uses sudo)?"; then
    sudo apt-get update -q
    # shellcheck disable=SC2086
    sudo apt-get install -y -q --no-install-recommends $missing
  fi
fi

# ---------------------------------------------------------------- uv
if ! command -v uv >/dev/null 2>&1; then
  need "uv (installs Python 3.12 for this machine)"
  if [ "$CHECK" = 0 ] && ask "Install uv from https://astral.sh/uv?"; then
    curl -LsSf https://astral.sh/uv/install.sh | sh
  fi
fi

# ---------------------------------------------------------------- the source
if [ ! -f "$FORM_DIR/run.sh" ]; then
  need "a Form Studio checkout in $FORM_DIR (FORM_SOURCE=<git url>)"
  if [ "$CHECK" = 0 ] && ask "Clone ${FORM_SOURCE:-?} into $FORM_DIR?"; then
    git clone "${FORM_SOURCE:?Set FORM_SOURCE to a git url}" "$FORM_DIR"
  fi
fi
cd "$FORM_DIR" 2>/dev/null || { echo "No checkout in $FORM_DIR; run again without --check (FORM_SOURCE=<git url> to clone)." >&2; exit 1; }
if [ ! -f run.sh ]; then
  echo "No Form Studio checkout in $FORM_DIR (no run.sh)." >&2
  exit 1
fi

# ---------------------------------------------------------------- the environment (what run.sh does)
if [ ! -x .venv/bin/python ] || ! .venv/bin/python -c 'import build123d, numpy' 2>/dev/null; then
  need ".venv: uv venv --python 3.12, requirements.lock and the package (about 300 MB of wheels, the CAD kernel most of it)"
  if [ "$CHECK" = 0 ] && command -v uv >/dev/null 2>&1 && ask "Create or complete it now?"; then
    [ -x .venv/bin/python ] || uv venv --python 3.12 .venv
    # lib3mf (build123d's 3MF writer) has no Linux arm64 wheel, and uv refuses the whole lock for it (the first run on
    # the Pi stopped here). As scripts/headless/deps.sh does: the lock without it, lib3mf alone where a wheel exists,
    # else the stand-in so build123d imports (3MF reading falls back to form/recon/mesh.py's zip reader).
    grep -v '^lib3mf==' requirements.lock > /tmp/form-lock.txt
    uv pip install --quiet --python .venv/bin/python --no-deps -r /tmp/form-lock.txt
    uv pip install --quiet --python .venv/bin/python --no-deps -r requirements.lock 2>/dev/null || true
    SP=$(.venv/bin/python -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')
    .venv/bin/python -c 'import lib3mf' 2>/dev/null || { mkdir -p "$SP/lib3mf" && cp scripts/headless/lib3mf_standin.py "$SP/lib3mf/__init__.py"; }
    uv pip install --quiet --python .venv/bin/python --no-deps -e .
  fi
fi

# ---------------------------------------------------------------- the native ports (optional)
if ! command -v cargo >/dev/null 2>&1; then
  need "Rust (optional): the native ports in .fast/ports; the Python fallback runs without them, slower"
  if [ "$CHECK" = 0 ] && ask "Install Rust from https://sh.rustup.rs and build the ports?"; then
    curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
    export PATH="$HOME/.cargo/bin:$PATH"
  fi
fi
if [ -x .venv/bin/python ] && command -v cargo >/dev/null 2>&1 && [ -d .fast/ports ]; then
  bold "Native ports"
  .venv/bin/python scripts/build_native.py            # builds what it can, never fails the caller
  .venv/bin/python scripts/build_native.py --check    # says which are in use
fi

# ---------------------------------------------------------------- PrusaSlicer: wrapper and bundles
PROFILES=/usr/share/PrusaSlicer/profiles
VENDOR=$HOME/.config/PrusaSlicer/vendor
if [ -x /usr/bin/prusa-slicer ] && [ -d "$PROFILES" ]; then
  if [ ! -x "$HOME/.local/bin/prusa-slicer-cli" ]; then
    need "~/.local/bin/prusa-slicer-cli (Xvfb wrapper, for if the CLI wants a display)"
    if [ "$CHECK" = 0 ] && ask "Install it?"; then
      mkdir -p "$HOME/.local/bin" && cp "$SELF/prusa-slicer-cli.sh" "$HOME/.local/bin/prusa-slicer-cli" && chmod +x "$HOME/.local/bin/prusa-slicer-cli"
    fi
  fi
  if ! ls "$VENDOR"/*.ini >/dev/null 2>&1; then
    need "PrusaSlicer's bundles in $VENDOR (from $PROFILES, so presets resolve headless and through the wrapper)"
    if [ "$CHECK" = 0 ] && ask "Copy them there?"; then
      mkdir -p "$VENDOR" && cp "$PROFILES"/*.ini "$VENDOR/"
    fi
  fi
fi

# ---------------------------------------------------------------- studio.toml
CONF=$HOME/.config/form-studio/studio.toml
if [ ! -f "$CONF" ]; then
  need "$CONF (from packaging/pi/studio.toml.example; edit [printer] and the [slicer.prusa] presets after)"
  if [ "$CHECK" = 0 ] && ask "Write it?"; then
    mkdir -p "$(dirname "$CONF")"
    tmp=$(mktemp) && sed -e "s|^dir = \"~/FORM\"|dir = \"$FORM_DATA\"|" -e "s|^port = 4173|port = $FORM_PORT|" "$SELF/studio.toml.example" > "$tmp" \
      && mv "$tmp" "$CONF"
  fi
fi
# From a source checkout the checkout's own studio.toml would win over the person's (form/config.py): name it.
export FORM_CONFIG=$CONF

# ---------------------------------------------------------------- the systemd user unit
UNIT_DIR=$HOME/.config/systemd/user
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  if [ ! -f "$UNIT_DIR/form-studio.service" ]; then
    need "$UNIT_DIR/form-studio.service (the engine in the background; enable-linger to start it at boot)"
    if [ "$CHECK" = 0 ] && ask "Install it (not started)?"; then
      mkdir -p "$UNIT_DIR"
      tmp=$(mktemp) && sed -e "s|@HOME@|$HOME|g" -e "s|@SRC@|$FORM_DIR|g" "$SELF/form-studio.service" > "$tmp" \
        && mv "$tmp" "$UNIT_DIR/form-studio.service"
      systemctl --user daemon-reload
      echo "  start: systemctl --user start form-studio      log: journalctl --user -u form-studio -f"
      echo "  at boot: sudo loginctl enable-linger $USER"
    fi
  fi
else
  echo "Note: no systemd user session here (ssh without one): skip the unit, or run 'loginctl enable-linger $USER' first." >&2
fi
fi

# ---------------------------------------------------------------- Caddy TLS edge (module C)
CADDY_DIR=${FORM_CADDY_DIR:-/etc/caddy}
CADDY_SITE=${FORM_CADDY_SITE:-$CADDY_DIR/Caddyfile.d/form-studio.caddy}
CADDY_MAIN=${FORM_CADDY_MAIN:-$CADDY_DIR/Caddyfile}
CA_DIR=${FORM_CA_DIR:-/var/lib/form-studio}
CA_CER=${FORM_CA_CER:-$CA_DIR/ca.cer}
CA_ROOT=${FORM_CA_ROOT:-/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt}
CADDY_LOG_DIR=${FORM_CADDY_LOG_DIR:-/var/log/caddy}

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
  ' "$1"
}

ensure_caddy_main() {
  if [ ! -s "$CADDY_MAIN" ]; then
    printf '%s\n' \
      '{' \
      '	# HTTP/3 off until the iPad app'\''s QUIC connections to the edge are understood (21 Dec 2026): h2 only.' \
      '	servers {' \
      '		protocols h1 h2' \
      '	}' \
      '}' \
      '' \
      '# Form Studio on the Pi (docs/plans/ipad/03-edge-tls.md): the TLS edge in front of the loopback engine.' \
      'import Caddyfile.d/*.caddy' | sudo tee "$CADDY_MAIN" >/dev/null
    return 0
  fi
  if ! has_global_protocols "$CADDY_MAIN"; then
    tmp_caddy=$(mktemp)
    {
      printf '%s\n' \
        '{' \
        '	# HTTP/3 off until the iPad app'\''s QUIC connections to the edge are understood (21 Dec 2026): h2 only.' \
        '	servers {' \
        '		protocols h1 h2' \
        '	}' \
        '}' \
        ''
      sudo cat "$CADDY_MAIN"
    } > "$tmp_caddy"
    sudo tee "$CADDY_MAIN" < "$tmp_caddy" >/dev/null
    rm -f "$tmp_caddy"
  fi
  if ! grep -qE '^[[:space:]]*import[[:space:]]+Caddyfile\.d/\*\.caddy\b' "$CADDY_MAIN" 2>/dev/null; then
    printf '\nimport Caddyfile.d/*.caddy\n' | sudo tee -a "$CADDY_MAIN" >/dev/null
  fi
}

if command -v caddy >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
  caddy_main_ok=0
  if [ -r "$CADDY_MAIN" ] && has_global_protocols "$CADDY_MAIN" \
     && grep -qE '^[[:space:]]*import[[:space:]]+Caddyfile\.d/\*\.caddy\b' "$CADDY_MAIN" 2>/dev/null; then
    caddy_main_ok=1
  fi
  if [ ! -f "$CADDY_SITE" ] || ! cmp -s "$SELF/caddy/form-studio.caddy" "$CADDY_SITE" || [ ! -f "$CA_CER" ] || [ "$caddy_main_ok" = 0 ]; then
    need "Caddy TLS edge ($CADDY_MAIN, $CADDY_SITE and $CA_CER)"
  fi
  if [ "$CHECK" = 0 ] && { [ "$EDGE_ONLY" = 1 ] || [ ! -f "$CADDY_SITE" ] || ! cmp -s "$SELF/caddy/form-studio.caddy" "$CADDY_SITE" || [ ! -f "$CA_CER" ] || [ "$caddy_main_ok" = 0 ]; }; then
    if ask "Install Caddy TLS edge ($CADDY_SITE) and export CA root to $CA_CER (uses sudo)?"; then
      sudo mkdir -p "$(dirname "$CADDY_SITE")" "$CA_DIR" "$CADDY_LOG_DIR"
      sudo chown caddy:caddy "$CA_DIR" "$CADDY_LOG_DIR"
      sudo cp "$SELF/caddy/form-studio.caddy" "$CADDY_SITE"
      ensure_caddy_main
      if systemctl is-active --quiet caddy; then
        sudo systemctl reload caddy
      else
        sudo systemctl start caddy
      fi
      i=0
      while ! sudo test -f "$CA_ROOT" && [ "$i" -lt 20 ]; do
        sleep 0.5
        i=$((i + 1))
      done
      if sudo test -f "$CA_ROOT"; then
        sudo openssl x509 -in "$CA_ROOT" -outform DER -out "$CA_CER"
        sudo chown caddy:caddy "$CA_CER"
      else
        echo "Note: $CA_ROOT did not appear within 10s; re-run --edge-only after Caddy initializes its internal CA." >&2
      fi
    fi
  fi
fi

if [ "$EDGE_ONLY" = 1 ]; then
  exit 0
fi

# ---------------------------------------------------------------- what Form Studio itself says
if [ "$CHECK" = 1 ]; then
  exit 0
fi
if [ -x .venv/bin/python ]; then
  bold "Form Studio's own check"
  .venv/bin/python -m form setup --check || true
fi
bold "Next"
echo "  edit $CONF: [printer], and the three [slicer.prusa] preset names"
echo "    grep -E '^\\[(printer|print|filament):' $PROFILES/PrusaResearch.ini | grep -i <your printer>"
echo "  export FORM_CONFIG=$CONF"
echo "  .venv/bin/python -m form serve                                        # http://127.0.0.1:$FORM_PORT on the Pi"
echo "  ssh -N -L $FORM_PORT:127.0.0.1:$FORM_PORT $USER@<pi>                  # from a laptop, then http://127.0.0.1:$FORM_PORT"
echo "  .venv/bin/python scripts/ci/bench.py run --out bench.json --skip-app  # the numbers that set the timeouts"
bold "If an iPad is lost (rotate the token)"
echo "  rm $FORM_DATA/http_api_token && systemctl --user restart form-studio"
echo "  $FORM_DIR/.venv/bin/python -m form serve --print-token"
