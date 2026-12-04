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
#   --install-deps     install jq, curl and cron with apt/dnf if missing
#   --no-cron          do not add the 5-minute cron entry
#   --uninstall        remove the cron entry and the install directory
#   -h, --help         show this help
#
# Safe to run again: it keeps an existing config.json and never duplicates the cron line.

set -euo pipefail

ENDPOINT="" TOKEN="${INFRA_TOKEN:-}" SYSTEM_ID="" NAME="$(hostname 2>/dev/null || echo server)"
DIR="/opt/infra-agent" DEPS=0 CRON=1 UNINSTALL=0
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
    --install-deps) DEPS=1; shift ;;
    --no-cron)      CRON=0; shift ;;
    --uninstall)    UNINSTALL=1; shift ;;
    -h|--help)      sed -n '2,20p' "$0"; exit 0 ;;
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
[ -f "$SRC/$SCRIPT" ] || die "run install.sh from a full clone of the repository (missing $SRC/$SCRIPT)"

missing=""
for b in jq curl; do command -v "$b" >/dev/null 2>&1 || missing="$missing $b"; done
[ "$CRON" = 0 ] || command -v crontab >/dev/null 2>&1 || missing="$missing cron"
if [ -n "$missing" ]; then
  if [ "$DEPS" = 1 ]; then
    say "installing:$missing"
    if   command -v apt-get >/dev/null 2>&1; then apt-get update -qq && apt-get install -y jq curl cron
    elif command -v dnf     >/dev/null 2>&1; then dnf install -y jq curl cronie && systemctl enable --now crond
    elif command -v brew    >/dev/null 2>&1; then die "install with Homebrew as your normal user: brew install jq"
    else die "no supported package manager; install manually:$missing"; fi
  else
    die "missing tools:$missing (install them, or re-run with --install-deps)"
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
