#!/usr/bin/env bash
#
# Duktig Infra Agent installer.
#
#   sudo ./install.sh --endpoint https://YOUR-SUBDOMAIN.duktig.io/infra/mtr --token YOUR_TOKEN
#
# Options:
#   --endpoint URL     ingest endpoint (required)
#   --token TOKEN      infra token (required; or set INFRA_TOKEN)
#   --system-id ID     system ID from the platform (optional, empty = auto-provision)
#   --name NAME        server name shown in the dashboard (default: hostname)
#   --dir PATH         install directory (default: /opt/infra-agent)
#   --yes, -y          do not ask: install missing jq/curl/cron and start cron automatically
#                      (alias: --install-deps). Without it, the installer asks first.
#   --no-cron          do not add the 5-minute cron entry
#   --uninstall        remove the cron entry and the install directory
#   -h, --help         show this help
#
# Safe to run again: it keeps an existing config.json and never duplicates the cron line.

set -euo pipefail

ENDPOINT="" TOKEN="${INFRA_TOKEN:-}" SYSTEM_ID="" NAME="$(hostname 2>/dev/null || echo server)"
DIR="/opt/infra-agent" ASSUME_YES=0 CRON=1 UNINSTALL=0
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bash"

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --endpoint)     ENDPOINT="${2:-}"; shift 2 ;;
    --token)        TOKEN="${2:-}"; shift 2 ;;
    --system-id)    SYSTEM_ID="${2:-}"; shift 2 ;;
    --name)         NAME="${2:-}"; shift 2 ;;
    --dir)          DIR="${2:-}"; shift 2 ;;
    --yes|-y|--install-deps) ASSUME_YES=1; shift ;;
    --no-cron)      CRON=0; shift ;;
    --uninstall)    UNINSTALL=1; shift ;;
    -h|--help)      sed -n '2,22p' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

OS="$(uname -s)"
case "$OS" in
  Linux)  SCRIPT="infra-metrics-linux.sh" ;;
  Darwin|FreeBSD|OpenBSD|NetBSD|DragonFly) SCRIPT="infra-metrics-bsd.sh" ;;
  *) die "unsupported OS: $OS" ;;
esac

[ "$(id -u)" -eq 0 ] || die "run as root (sudo ./install.sh ...)"

remove_cron() {
  command -v crontab >/dev/null 2>&1 || return 0
  ( crontab -l 2>/dev/null | grep -v 'infra-metrics-' || true ) | crontab -
}

if [ "$UNINSTALL" = 1 ]; then
  say "removing cron entry and $DIR"
  remove_cron
  rm -rf "$DIR"
  say "done"; exit 0
fi

[ -n "$ENDPOINT" ] || die "--endpoint is required"
[ -n "$TOKEN" ]    || die "--token is required"

# Not run from a clone (for example: curl ... | sudo bash)? Download the agent files first.
if [ ! -f "$SRC/$SCRIPT" ]; then
  command -v curl >/dev/null 2>&1 || die "curl is required to download the agent (or run install.sh from a full clone)"
  ref="${INFRA_AGENT_VERSION:-main}"
  case "$ref" in v[0-9]*) url="https://github.com/duktig-solutions/infra-agent/archive/refs/tags/$ref.tar.gz" ;;
                 *)       url="https://github.com/duktig-solutions/infra-agent/archive/refs/heads/$ref.tar.gz" ;; esac
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  say "downloading agent ($ref)"
  curl -fsSL "$url" | tar -xz -C "$TMP" --strip-components=1 || die "download failed: $url"
  SRC="$TMP/bash"
  [ -f "$SRC/$SCRIPT" ] || die "downloaded archive has no $SCRIPT"
fi

# --- requirements: bash, jq, curl, cron (installed AND running) -------------------------------
ask() {  # ask "question": yes with --yes/--install-deps, otherwise prompt on the terminal (default no)
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -r /dev/tty ] || return 1
  local a; printf '%s [y/N] ' "$1" >/dev/tty; read -r a </dev/tty || return 1
  case "$a" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

ok()   { printf '  [ok]      %s\n' "$*"; }
bad()  { printf '  [missing] %s\n' "$*"; }

say "checking requirements"
missing=""
ok "bash ${BASH_VERSION%%(*}"
for b in jq curl; do
  if command -v "$b" >/dev/null 2>&1; then ok "$b"; else bad "$b"; missing="$missing $b"; fi
done
if [ "$CRON" = 1 ]; then
  if command -v crontab >/dev/null 2>&1; then ok "cron (crontab command)"; else bad "cron"; missing="$missing cron"; fi
fi

if [ -n "$missing" ]; then
  if command -v apt-get >/dev/null 2>&1; then PM=apt
  elif command -v dnf >/dev/null 2>&1;     then PM=dnf
  elif command -v yum >/dev/null 2>&1;     then PM=yum
  elif command -v zypper >/dev/null 2>&1;  then PM=zypper
  else PM=""; fi
  [ -n "$PM" ] || die "missing:$missing. No supported package manager found (apt, dnf, yum, zypper); install them manually (on macOS: brew install jq)"
  ask "Install missing packages with $PM:$missing ?" || die "missing:$missing. Install them and re-run (or use --yes to install automatically)"
  case "$PM" in
    apt)    apt-get update -qq && apt-get install -y $missing ;;
    dnf)    dnf install -y ${missing//cron/cronie} ;;
    yum)    yum install -y ${missing//cron/cronie} ;;
    zypper) zypper --non-interactive install $missing ;;
  esac
  for b in $missing; do
    case "$b" in cron) b='crontab' ;; esac
    command -v "$b" >/dev/null 2>&1 || die "$b is still missing after installation"
  done
  ok "installed:$missing"
fi

# cron installed is not enough: the daemon must be running or nothing will ever be sent
if [ "$CRON" = 1 ] && [ "$OS" = Linux ] && command -v systemctl >/dev/null 2>&1; then
  svc=""
  for u in cron crond; do systemctl cat "$u.service" >/dev/null 2>&1 && { svc="$u"; break; }; done
  if [ -n "$svc" ]; then
    if systemctl is-active --quiet "$svc"; then ok "cron service running ($svc)"
    else
      bad "cron service ($svc) is not running"
      if ask "Enable and start $svc now?"; then systemctl enable --now "$svc" && ok "$svc started"
      else say "warning: reports will not be sent until $svc is running"; fi
    fi
  fi
fi

say "installing to $DIR"
mkdir -p "$DIR"
install -m 755 "$SRC/$SCRIPT" "$DIR/$SCRIPT"

if [ -f "$DIR/config.json" ]; then
  say "keeping existing $DIR/config.json"
else
  say "writing $DIR/config.json"
  jq --arg e "$ENDPOINT" --arg t "$TOKEN" --arg s "$SYSTEM_ID" --arg n "$NAME" \
     '.endpoint=$e | .token=$t | .system_id=$s | .server_name=$n' \
     "$SRC/config.example.json" > "$DIR/config.json"
  chmod 600 "$DIR/config.json"
fi

say "testing (nothing is sent)"
"$DIR/$SCRIPT" -c "$DIR/config.json" --dry-run >/dev/null || die "dry run failed; run: $DIR/$SCRIPT -c $DIR/config.json --dry-run --debug"

if [ "$CRON" = 1 ]; then
  say "adding cron entry (every 5 minutes)"
  remove_cron
  ( crontab -l 2>/dev/null || true; echo "*/5 * * * * $DIR/$SCRIPT -c $DIR/config.json >>/var/log/infra-metrics.log 2>&1" ) | crontab -
fi

cat <<MSG

Installed. Next steps:
  1. Edit $DIR/config.json (disks, services, paths, checks).
  2. Send one real report:  $DIR/$SCRIPT -c $DIR/config.json --debug
  3. Open the Infrastructure section in your dashboard: the server appears after the first report.
MSG
