#!/usr/bin/env bash
#
# infra-metrics-linux.sh — collect Linux host metrics and POST them as JSON.
#
# Collects: CPU, memory, swap, disks (from config), OS/kernel info,
# Docker containers (if present), common services (MySQL, Postgres, Redis, ...).
#
# Requires: bash, jq, curl (and coreutils/procps/systemd as on any Ubuntu droplet).
#
# Usage:
#   infra-metrics-linux.sh [-c /path/config.json] [--dry-run] [--debug]
#     --dry-run   print the JSON to stdout, do not send
#     --debug     verbose log to stderr
#
# Cron (every 5 minutes, the fastest the platform accepts):
#   */5 * * * * /opt/infra-agent/infra-metrics-linux.sh -c /opt/infra-agent/config.json >>/var/log/infra-metrics.log 2>&1
#
# Env overrides: INFRA_CONFIG, INFRA_ENDPOINT, INFRA_TOKEN, INFRA_SYSTEM_ID

# Started with `sh script.sh`? sh is often dash (Ubuntu/Debian), which can't run this script:
# restart it under bash. Kept POSIX so any sh can read it.
# (macOS sh is bash in POSIX mode, which also lacks needed features.)
case ":${SHELLOPTS:-}:" in *:posix:*) _infra_posix=1 ;; *) _infra_posix=0 ;; esac
if [ -z "${BASH_VERSION:-}" ] || [ "$_infra_posix" = 1 ]; then
  if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
  echo "this script needs bash: install bash, then run it as ./$(basename "$0") or bash $0" >&2; exit 1
fi
set -u
export LC_ALL=C
export PATH="$PATH:/usr/sbin:/sbin:/usr/local/bin"

AGENT_VERSION="1.1.0"
SCHEMA_VERSION=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${INFRA_CONFIG:-$SCRIPT_DIR/config.json}"
DRY_RUN=0
DEBUG=0

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="${2:-}"; shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    --debug)     DEBUG=1; shift ;;
    -h|--help)   sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

log()  { echo "$(date -u +%FT%TZ) infra-metrics: $*" >&2; }
dbg()  { [ "$DEBUG" = 1 ] && log "debug: $*"; return 0; }
have() { command -v "$1" >/dev/null 2>&1; }
# run a command with a time limit when `timeout` exists
tmo()  { local s="$1"; shift; if have timeout; then timeout "$s" "$@"; else "$@"; fi; }

for bin in jq curl awk df; do
  have "$bin" || { log "missing required tool: $bin"; exit 1; }
done
[ "$(uname -s)" = "Linux" ] || { log "Linux only"; exit 1; }
[ -r "$CONFIG" ] || { log "config not readable: $CONFIG"; exit 1; }
jq -e . "$CONFIG" >/dev/null 2>&1 || { log "config is not valid JSON: $CONFIG"; exit 1; }

cfg() { jq -r "$1" "$CONFIG"; }
# boolean option with a default (`x // true` would turn an explicit false into true)
cfgb() { jq -r "($1) | if . == null then $2 else . end" "$CONFIG"; }

ENDPOINT="${INFRA_ENDPOINT:-$(cfg '.endpoint // ""')}"
TOKEN="${INFRA_TOKEN:-$(cfg '.token // ""')}"
SYSTEM_ID="${INFRA_SYSTEM_ID:-$(cfg '.system_id // ""')}"
SERVER_NAME="$(cfg '.server_name // ""')"
TIMEOUT_S="$(cfg '.timeout_seconds // 15')"
RETRIES="$(cfg '.retries // 2')"
[ -n "$SERVER_NAME" ] || SERVER_NAME="$(hostname 2>/dev/null || echo unknown)"

sha256_hex() { # stdin -> hex digest
  if have sha256sum; then sha256sum | awk '{print $1}'
  elif have shasum; then shasum -a 256 | awk '{print $1}'
  elif have openssl; then openssl dgst -sha256 | awk '{print $NF}'
  else return 1; fi
}

# Stable id for this machine, so system_id can be left out of config.json (same machine =
# same id after every restart or reinstall of the agent). The raw machine id is hashed and
# never sent. Cloned VM images must get a fresh /etc/machine-id (cloud-init does this).
derive_system_id() {
  local raw="" f h
  for f in /etc/machine-id /var/lib/dbus/machine-id /sys/class/dmi/id/product_uuid; do
    [ -r "$f" ] && raw=$(tr -d '[:space:]' <"$f" 2>/dev/null)
    [ -n "$raw" ] && break
  done
  if [ -z "$raw" ]; then raw="hostname:$(hostname 2>/dev/null)"; dbg "no machine id, deriving system_id from hostname"; fi
  h=$(printf 'duktig-infra:%s' "$raw" | sha256_hex) || return 1
  [ -n "$h" ] && echo "sys-${h:0:24}"
}

# system_id identifies this machine in the platform. Optional in config: derived when empty.
if [ -z "$SYSTEM_ID" ] || [ "$SYSTEM_ID" = "null" ]; then
  SYSTEM_ID="$(derive_system_id)" || SYSTEM_ID=""
  [ -n "$SYSTEM_ID" ] || { log "could not derive system_id (no sha256 tool?); set system_id in config"; exit 1; }
  dbg "system_id derived: $SYSTEM_ID"
fi

if [ "$DRY_RUN" = 0 ] && { [ -z "$ENDPOINT" ] || [ -z "$TOKEN" ]; }; then
  log "endpoint/token missing in config"; exit 1
fi

# Prevent overlapping runs (cron every 5 minutes + slow host).
# The lock is per user: root uses /run (not world-writable), others $TMPDIR/infra-metrics.<uid>.lock.
# A single shared /tmp file breaks as soon as two users run the agent (a manual test as one user,
# cron as another): Linux refuses to open another user's file in /tmp, even for root
# (fs.protected_regular). Overridable with INFRA_LOCK_FILE.
LOCK_FILE="${INFRA_LOCK_FILE:-}"
if [ -z "$LOCK_FILE" ]; then
  if [ "$(id -u)" = 0 ] && [ -d /run ] && [ -w /run ]; then LOCK_FILE=/run/infra-metrics.lock
  else LOCK_FILE="${TMPDIR:-/tmp}/infra-metrics.$(id -u).lock"; fi
fi
if have flock; then
  if { exec 9>"$LOCK_FILE"; } 2>/dev/null; then
    flock -n 9 || { log "previous run still active, skipping"; exit 0; }
  else
    # Never stop reporting because of the lock: warn and run without overlap protection.
    log "warning: cannot open lock file $LOCK_FILE$(ls -ld "$LOCK_FILE" 2>/dev/null | awk '{print " (owner " $3 ")"}'), running without overlap protection; fix: rm -f $LOCK_FILE"
  fi
fi

num() { case "$1" in ''|*[!0-9.]*) echo 0 ;; *) echo "$1" ;; esac; }

# ---------------------------------------------------------------- CPU
collect_cpu() {
  local a b
  a=$(awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
  sleep 1
  b=$(awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
  local usage
  usage=$(awk -v a="$a" -v b="$b" 'BEGIN{
    split(a,x," "); split(b,y," ");
    ta=0; tb=0; for(i=1;i<=8;i++){ta+=x[i]; tb+=y[i]}
    ia=x[4]+x[5]; ib=y[4]+y[5];
    dt=tb-ta; di=ib-ia;
    if(dt<=0){print 0} else {printf "%.2f", (dt-di)*100/dt}
    }')
  local iowait
  iowait=$(awk -v a="$a" -v b="$b" 'BEGIN{
    split(a,x," "); split(b,y," ");
    ta=0; tb=0; for(i=1;i<=8;i++){ta+=x[i]; tb+=y[i]}
    dt=tb-ta; if(dt<=0){print 0} else {printf "%.2f", (y[5]-x[5])*100/dt}
    }')
  local cores model l1 l5 l15
  cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)
  model=$(awk -F: '/model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo)
  [ -n "$model" ] || model=$(lscpu 2>/dev/null | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
  read -r l1 l5 l15 _ < /proc/loadavg
  jq -n --argjson usage "$(num "$usage")" --argjson iowait "$(num "$iowait")" \
        --argjson cores "$(num "$cores")" --arg model "$model" \
        --argjson l1 "$(num "$l1")" --argjson l5 "$(num "$l5")" --argjson l15 "$(num "$l15")" \
    '{usage_percent:$usage, iowait_percent:$iowait, cores:$cores, model:$model,
      load_avg:{"1m":$l1,"5m":$l5,"15m":$l15}}'
}

# ------------------------------------------------------ Memory + Swap
collect_memory() {
  awk '
    /^MemTotal:/{mt=$2} /^MemAvailable:/{ma=$2} /^MemFree:/{mf=$2}
    /^Buffers:/{bu=$2} /^Cached:/{ca=$2}
    /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
    END{
      if(ma==""){ma=mf+bu+ca}
      mu=mt-ma; su=st-sf
      printf "{\"memory\":{\"total_bytes\":%.0f,\"used_bytes\":%.0f,\"available_bytes\":%.0f,\"cached_bytes\":%.0f,\"used_percent\":%.2f},", mt*1024, mu*1024, ma*1024, (ca+0)*1024, (mt>0? mu*100/mt:0)
      printf "\"swap\":{\"total_bytes\":%.0f,\"used_bytes\":%.0f,\"free_bytes\":%.0f,\"used_percent\":%.2f}}", st*1024, su*1024, sf*1024, (st>0? su*100/st:0)
    }' /proc/meminfo
}

# --------------------------------------------------------------- Disks
collect_disks() {
  local path out
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ ! -e "$path" ]; then
      jq -nc --arg p "$path" '{path:$p, status:"nok", message:"path not found"}'; continue
    fi
    out=$(tmo 10 df -PB1 -- "$path" 2>/dev/null | awk 'NR==2{print $1,$2,$3,$4,$6}')
    if [ -z "$out" ]; then
      jq -nc --arg p "$path" '{path:$p, status:"nok", message:"df failed"}'; continue
    fi
    local inodes
    inodes=$(tmo 10 df -Pi -- "$path" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $2,$3,$5}')
    jq -nc --arg p "$path" --arg d "$out" --arg i "${inodes:-0 0 0}" '
      ($d|split(" ")) as $x | ($i|split(" ")) as $n |
      {path:$p, status:"ok", message:"", filesystem:$x[0], mount:$x[4],
       total_bytes:($x[1]|tonumber), used_bytes:($x[2]|tonumber), available_bytes:($x[3]|tonumber),
       used_percent:(if ($x[1]|tonumber)>0 then ((($x[2]|tonumber)*10000/($x[1]|tonumber)|round)/100) else 0 end),
       inodes_total:($n[0]|tonumber), inodes_used:($n[1]|tonumber), inodes_used_percent:($n[2]|tonumber)}'
  done < <(jq -r '.disks[]? // empty' "$CONFIG") | jq -s .
}

# ------------------------------------------------------------------ OS
collect_os() {
  local name="" version="" version_id="" pretty="" id=""
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    name="${NAME:-}"; version="${VERSION:-}"; version_id="${VERSION_ID:-}"; pretty="${PRETTY_NAME:-}"; id="${ID:-}"
  fi
  jq -n --arg name "$name" --arg id "$id" --arg version "$version" --arg vid "$version_id" \
        --arg pretty "$pretty" --arg kernel "$(uname -r)" --arg arch "$(uname -m)" \
        --arg kver "$(uname -v)" \
        --arg virt "$(have systemd-detect-virt && systemd-detect-virt 2>/dev/null || echo unknown)" \
    '{family:"linux", name:$name, id:$id, version:$version, version_id:$vid, pretty_name:$pretty,
      kernel_version:$kernel, kernel_build:$kver, architecture:$arch,
      virtualization:$virt}'
}

# -------------------------------------------------------------- Docker
collect_docker() {
  if [ "$(cfgb '.docker' true)" != "true" ]; then
    jq -nc '{enabled:false, status:"ok", message:"docker monitoring disabled"}'; return
  fi
  if ! have docker; then
    jq -nc '{installed:false, status:"ok", message:"docker not installed"}'; return
  fi
  local ver
  ver=$(tmo 5 docker version --format '{{.Server.Version}}' 2>/dev/null)
  if [ -z "$ver" ]; then
    jq -nc '{installed:true, daemon_running:false, status:"nok", message:"docker daemon not running"}'; return
  fi
  local extra; extra=$(docker_extras 2>/dev/null); [ -n "$extra" ] || extra='{}'
  tmo 15 docker ps -a --no-trunc --format '{{json .}}' 2>/dev/null | jq -s --arg ver "$ver" --argjson extra "$extra" '
    map({
      id: (.ID[0:12]), name: .Names, image: .Image,
      state: .State, text: .Status,
      health: (if (.Status|test("\\(healthy\\)")) then "healthy"
               elif (.Status|test("\\(unhealthy\\)")) then "unhealthy"
               elif (.Status|test("health: starting")) then "starting"
               else "none" end),
      exit_code: ((.Status | capture("Exited \\((?<c>[0-9]+)\\)") | .c | tonumber)? // null),
      ports: .Ports, created: .CreatedAt
    } | {id, name, image, state, health, exit_code, ports, created,
      status: (if (.state=="running" and .health!="unhealthy") or (.state=="exited" and .exit_code==0) then "ok" else "nok" end),
      message: .text}) as $c0 |
    ($c0 | map(. + ($extra[.name] // {}))) as $c |
    ($c|map(select(.status=="nok")|.name)) as $bad |
    {installed:true, daemon_running:true, version:$ver,
     status:(if ($bad|length)>0 then "nok" else "ok" end),
     message:(if ($bad|length)>0 then "\($bad|length) of \($c|length) containers not ok: \($bad|join(", "))" else "" end),
     summary:{total:($c|length),
              running:($c|map(select(.state=="running"))|length),
              exited:($c|map(select(.state=="exited"))|length),
              restarting:($c|map(select(.state=="restarting"))|length),
              paused:($c|map(select(.state=="paused"))|length),
              unhealthy:($c|map(select(.health=="unhealthy"))|length)},
     containers:$c}'
}

# ------------------------------------------------------------ Services
# Known services for autodetect: type|name|units(space sep)|port
KNOWN_SERVICES='mysql|mysql|mysql mysqld mariadb|3306
postgres|postgres|postgresql|5432
redis|redis|redis-server redis|6379
mongodb|mongodb|mongod|27017
memcached|memcached|memcached|11211
rabbitmq|rabbitmq|rabbitmq-server|5672
nginx|nginx|nginx|80
apache|apache|apache2 httpd|
php-fpm|php-fpm|php-fpm php8.3-fpm php8.2-fpm php8.1-fpm php8.0-fpm php7.4-fpm|'

port_open() { # port
  [ -n "$1" ] || return 1
  tmo 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null
}

find_unit() { # list of candidate units -> first installed one
  have systemctl || return 1
  local u
  for u in $1; do
    if systemctl list-unit-files "$u.service" 2>/dev/null | grep -q "^$u.service"; then
      echo "$u"; return 0
    fi
  done
  return 1
}

service_version() { # type
  case "$1" in
    mysql)    tmo 3 mysqld --version 2>/dev/null || tmo 3 mysql --version 2>/dev/null ;;
    postgres) tmo 3 psql --version 2>/dev/null ;;
    redis)    tmo 3 redis-server --version 2>/dev/null ;;
    mongodb)  tmo 3 mongod --version 2>/dev/null | head -1 ;;
    nginx)    tmo 3 nginx -v 2>&1 ;;
    *) ;;
  esac | head -1
}

emit_service() { # name type unit port explicit(0/1)
  local name="$1" type="$2" unit="$3" port="$4" explicit="$5"
  local ustate="not_installed" popen="null" status
  if [ -n "$unit" ] && have systemctl; then
    ustate=$(systemctl is-active "$unit" 2>/dev/null | head -1)
    [ -n "$ustate" ] || ustate="unknown"
  fi
  if [ -n "$port" ]; then
    if port_open "$port"; then popen="true"; else popen="false"; fi
  fi
  if [ "$ustate" = "active" ] || [ "$popen" = "true" ]; then status="running"
  elif [ "$ustate" = "not_installed" ] && [ "$popen" != "true" ]; then status="not_installed"
  else status="stopped"; fi
  # autodetect: stay silent about things that are not on this host
  if [ "$explicit" = 0 ] && [ "$status" = "not_installed" ]; then return; fi
  # autodetected + stopped + not enabled at boot = installed but unused, not an outage
  if [ "$explicit" = 0 ] && [ "$status" = "stopped" ] && [ -n "$unit" ] \
     && ! systemctl is-enabled "$unit" >/dev/null 2>&1; then return; fi
  jq -nc --arg name "$name" --arg type "$type" --arg unit "$unit" --arg us "$ustate" \
         --arg status "$status" --arg ver "$(service_version "$type")" \
         --argjson port "${port:-null}" --argjson popen "$popen" '
    (if $status=="not_installed" then "not installed" else ([(if $unit!="" then "unit \($unit): \($us)" else empty end), (if $port!=null then "port \($port) \(if $popen then "open" else "closed" end)" else empty end)] | join(", ")) end) as $msg |
    {name:$name, type:$type, status:(if $status=="running" then "ok" else "nok" end), state:$status, message:$msg,
     unit:(if $unit=="" then null else $unit end), unit_state:$us,
     port:$port, port_open:$popen,
     version:(if $ver=="" then null else $ver end)}'
}

collect_services() {
  local seen=" "
  # custom (explicit) services first
  local row name type unit port
  while IFS=$'\t' read -r name type unit port; do
    [ -n "$name" ] || continue
    [ "$unit" = "-" ] && unit=""
    [ "$port" = "-" ] && port=""
    emit_service "$name" "$type" "$unit" "$port" 1
    seen="$seen$type "
  done < <(jq -r '.services.custom[]? | [.name, (.type // .name), (.unit // "-"), (.port // "-")] | @tsv' "$CONFIG")

  if [ "$(cfgb '.services.autodetect' true)" = "true" ]; then
    local t n units p u
    while IFS='|' read -r t n units p; do
      [ -n "$t" ] || continue
      case "$seen" in *" $t "*) continue ;; esac
      u=$(find_unit "$units" || true)
      emit_service "$n" "$t" "${u:-}" "$p" 0
    done <<< "$KNOWN_SERVICES"
  fi
}

# ------------------------------------------------------------ State file
# Small JSON file that survives between runs (cron starts a fresh process on every run).
# It holds: previous counters (to turn them into rates/deltas), when slow items were last
# measured, and the hash/time of the last reference ("system") block sent. Losing it is safe:
# everything is simply measured/sent again. Two kinds of updates:
#   st_always  advances immediately (sampled rates: network, disk io)
#   st_ok      advances only after the server accepted the payload (event deltas: oom, ssh
#              failures, new ports, reboot, "slow item sent"), so a failed send is not lost.
NOW=$(date +%s)
STATE_FILE="${INFRA_STATE_FILE:-$(cfg '.state_file // ""')}"
[ -n "$STATE_FILE" ] || STATE_FILE="/var/tmp/infra-metrics.state.json"
STATE='{}'
if [ -r "$STATE_FILE" ]; then STATE=$(jq -c . "$STATE_FILE" 2>/dev/null) || STATE='{}'; fi
[ -n "$STATE" ] || STATE='{}'
UPD_ALWAYS=$(mktemp) || exit 1
UPD_OK=$(mktemp) || exit 1
BODY=""
TOPFILE=""
DSTATS_FILE=""
cleanup() { rm -f "$BODY" "$UPD_ALWAYS" "$UPD_OK" "$TOPFILE" "$DSTATS_FILE"; }
trap cleanup EXIT
st_always() { printf '%s\n' "$1" >> "$UPD_ALWAYS"; }
st_ok()     { printf '%s\n' "$1" >> "$UPD_OK"; }
st_get()    { jq -r "($1) // empty" <<<"$STATE" 2>/dev/null; }

save_state() { # $1 = 1 when the server accepted the payload
  [ "$DRY_RUN" = 1 ] && return 0
  local new tmpf
  if [ "$1" = 1 ]; then new=$(cat "$UPD_ALWAYS" "$UPD_OK"); else new=$(cat "$UPD_ALWAYS"); fi
  new=$(printf '%s\n' "$new" | jq -s -c --argjson s "$STATE" 'reduce .[] as $u ($s; . * $u)' 2>/dev/null) || return 0
  tmpf="$STATE_FILE.$$"
  ( umask 077; printf '%s' "$new" > "$tmpf" ) 2>/dev/null && mv -f "$tmpf" "$STATE_FILE" 2>/dev/null || { rm -f "$tmpf"; dbg "cannot write state file $STATE_FILE"; }
}

SLOW_INT=$(cfg '.slow_interval_seconds // 3600')
REF_INT=$(cfg '.reference_interval_seconds // 3600')
FORCE=0; [ "$DRY_RUN" = 1 ] && FORCE=1      # --dry-run measures and shows everything

slow_due() { # key -> 0 when this slow item should be measured now
  [ "$FORCE" = 1 ] && return 0
  local last; last=$(st_get ".slow.\"$1\"")
  [ -z "$last" ] || [ $((NOW - last)) -ge "$SLOW_INT" ]
}

# ------------------------------------------------- Health: rates and deltas
collect_network() {
  local cur rx tx er prev prx ptx per pts dt
  cur=$(awk -F'[: ]+' 'NR>2 && $2!="lo" && $2 !~ /^(veth|docker|br-|virbr|cni|flannel|cali)/ {rx+=$3; er+=$5+$13; tx+=$11} END{printf "%.0f %.0f %.0f", rx, tx, er}' /proc/net/dev 2>/dev/null)
  read -r rx tx er <<<"$cur"
  [ -n "${rx:-}" ] || { echo null; return; }
  st_always "$(jq -nc --argjson rx "$rx" --argjson tx "$tx" --argjson er "$er" --argjson ts "$NOW" '{net:{rx:$rx,tx:$tx,err:$er,ts:$ts}}')"
  prev=$(st_get 'if .net then (.net | "\(.rx) \(.tx) \(.err) \(.ts)") else empty end')
  [ -n "$prev" ] || { echo null; return; }
  read -r prx ptx per pts <<<"$prev"
  dt=$((NOW - pts))
  if [ "$dt" -gt 0 ] && [ "$rx" -ge "$prx" ] && [ "$tx" -ge "$ptx" ] && [ "$er" -ge "$per" ]; then
    jq -nc --argjson r $(((rx-prx)/dt)) --argjson t $(((tx-ptx)/dt)) --argjson e $((er-per)) \
      '{rx_bytes_per_s:$r, tx_bytes_per_s:$t, errors:$e}'
  else echo null; fi
}

collect_io() { # busiest physical disk, % of time it was doing I/O since the previous run
  local cur prev pts dt u
  cur=$(awk '$3 ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/ {printf "%s:%s ", $3, $13}' /proc/diskstats 2>/dev/null)
  [ -n "$cur" ] || { echo '{"util_percent":null}'; return; }
  st_always "$(jq -nc --arg c "$cur" --argjson ts "$NOW" '{io:{ticks:$c,ts:$ts}}')"
  prev=$(st_get '.io.ticks'); pts=$(st_get '.io.ts')
  if [ -n "$prev" ] && [ -n "$pts" ] && [ $((NOW - pts)) -gt 0 ]; then
    dt=$((NOW - pts))
    u=$(awk -v cur="$cur" -v prev="$prev" -v dt="$dt" 'BEGIN{
      n=split(prev,p," "); for(i=1;i<=n;i++){split(p[i],kv,":"); pv[kv[1]]=kv[2]}
      m=split(cur,c," "); mx=-1
      for(i=1;i<=m;i++){split(c[i],kv,":"); if((kv[1] in pv) && kv[2]>=pv[kv[1]]){u=(kv[2]-pv[kv[1]])/(dt*10); if(u>100)u=100; if(u>mx)mx=u}}
      if(mx>=0) printf "%.2f", mx}')
  fi
  jq -nc --arg u "${u:-}" '{util_percent:($u|tonumber? // null)}'
}

collect_psi() { # kernel pressure stall info (avg10, "some"): how long tasks waited for cpu/memory/io
  local f out="" v
  for f in cpu memory io; do
    v=$(awk '/^some/{for(i=1;i<=NF;i++) if($i ~ /^avg10=/){sub("avg10=","",$i); print $i}}' "/proc/pressure/$f" 2>/dev/null)
    out="$out$v "
  done
  jq -nc --arg o "$out" '($o|split(" ")) as $a |
    {cpu_avg10:($a[0]|tonumber? // null), memory_avg10:($a[1]|tonumber? // null), io_avg10:($a[2]|tonumber? // null)}'
}

collect_timesync() {
  local v=""
  have timedatectl && v=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
  if [ -z "$v" ] && have chronyc; then
    if chronyc tracking 2>/dev/null | grep -q 'Leap status *: Normal'; then v=yes; else v=no; fi
  fi
  case "$v" in yes) echo '{"ntp_synced":true}' ;; no) echo '{"ntp_synced":false}' ;; *) echo '{"ntp_synced":null}' ;; esac
}

collect_failed_units() {
  have systemctl || { echo null; return; }
  local names
  names=$(systemctl list-units --state=failed --no-legend --plain --no-pager 2>/dev/null | awk 'NF{print $1}')
  jq -nc --arg n "$names" '($n|split("\n")|map(select(length>0))) as $l | {count:($l|length), names:$l}'
}

collect_oom() { # OOM kills since the last delivered run
  local now prev
  now=$(awk '/^oom_kill /{print $2}' /proc/vmstat 2>/dev/null)
  [ -n "$now" ] || { echo null; return; }
  st_ok "$(jq -nc --argjson n "$now" '{oom:$n}')"
  prev=$(st_get '.oom')
  if [ -z "$prev" ]; then echo null
  elif [ "$now" -ge "$prev" ]; then echo $((now - prev))
  else echo "$now"; fi      # counter went back: the machine rebooted
}

collect_reboot() { # true when the boot time differs from the last delivered run
  local bt prev
  bt=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null)
  [ -n "$bt" ] || { echo null; return; }
  st_ok "$(jq -nc --argjson b "$bt" '{btime:$b}')"
  prev=$(st_get '.btime')
  if [ -z "$prev" ]; then echo null
  elif [ $((bt - prev)) -gt 120 ] || [ $((prev - bt)) -gt 120 ]; then echo true
  else echo false; fi
}

# Top 3 processes by cpu (sampled over 1 s, % of one core) and by memory. Names only, never
# command lines (arguments can contain secrets). top runs in the background during the cpu sample.
start_top() {
  have top || return 0
  TOPFILE=$(mktemp) || return 0
  ( LC_ALL=C top -b -n 2 -d 1 -w 512 > "$TOPFILE" 2>/dev/null ) &
  TOP_PID=$!
}
collect_top() {
  local cpu="" mem=""
  [ -n "$TOPFILE" ] && cpu=$(awk '/^top -/{n++} n==2 && /^ *PID /{h=1; next} n==2 && h && NF>=12 {print $1"\t"$12"\t"$9"\t"$10; if(++c>=3) exit}' "$TOPFILE")
  if [ -z "$cpu" ]; then
    cpu=$(ps -eo pid=,comm=,pcpu=,pmem= --sort=-pcpu 2>/dev/null | head -3 | awk '{print $1"\t"$2"\t"$3"\t"$4}')
  fi
  mem=$(ps -eo pid=,comm=,pcpu=,pmem= --sort=-rss 2>/dev/null | head -3 | awk '{print $1"\t"$2"\t"$3"\t"$4}')
  jq -nc --arg c "$cpu" --arg m "$mem" '
    def rows: split("\n") | map(select(length>0) | split("\t") |
      {pid:(.[0]|tonumber? // null), name:.[1], cpu_percent:(.[2]|tonumber? // null), memory_percent:(.[3]|tonumber? // null)});
    {cpu:($c|rows), memory:($m|rows)}'
}

# ------------------------------------------- Slow items (default hourly)
collect_updates() {
  local mgr="" pending="" sec="" reboot=false r l tf rc
  if have apt-get; then
    mgr=apt
    if [ -x /usr/lib/update-notifier/apt-check ]; then
      r=$(tmo 60 /usr/lib/update-notifier/apt-check 2>&1 | tail -1); pending=${r%%;*}; sec=${r##*;}
    else
      l=$(tmo 60 apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ')
      pending=$(printf '%s\n' "$l" | grep -c .); sec=$(printf '%s\n' "$l" | grep -ci security)
    fi
    { [ -e /var/run/reboot-required ] || [ -e /run/reboot-required ]; } && reboot=true
  elif have dnf || have yum; then
    mgr=dnf; have dnf || mgr=yum
    tf=$(mktemp); tmo 180 "$mgr" -q check-update >"$tf" 2>/dev/null; rc=$?
    if [ "$rc" = 0 ] || [ "$rc" = 100 ]; then
      pending=$(grep -cE '^[A-Za-z0-9._+-]+\.[A-Za-z0-9_]+[[:space:]]+[0-9A-Za-z:._~+-]+[[:space:]]+[A-Za-z0-9._-]+' "$tf")
      sec=$(tmo 120 "$mgr" -q updateinfo list security 2>/dev/null | grep -c '/Sec\.')
    fi
    rm -f "$tf"
    if have needs-restarting; then needs-restarting -r >/dev/null 2>&1 || reboot=true; fi
  elif have zypper; then
    mgr=zypper
    pending=$(tmo 120 zypper -q --non-interactive lu 2>/dev/null | grep -c '^v |')
    sec=$(tmo 120 zypper -q --non-interactive lp --category security 2>/dev/null | grep -c ' needed ')
    [ -e /run/reboot-needed ] && reboot=true
  else
    return 0
  fi
  jq -nc --arg m "$mgr" --arg p "$pending" --arg s "$sec" --argjson r "$reboot" \
    '{manager:$m, pending:($p|tonumber? // null), security:($s|tonumber? // null), reboot_required:$r}'
}

collect_certs() { # certificate files: configured paths/globs + Let's Encrypt autodetect
  local pat f end epoch days
  { jq -r '.certificates[]? // empty' "$CONFIG"
    [ "$(cfgb '.certificates_autodetect' true)" = "true" ] && echo '/etc/letsencrypt/live/*/cert.pem'
  } | while read -r pat; do
    for f in $pat; do
      [ -f "$f" ] || continue
      end=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | cut -d= -f2)
      epoch=""; [ -n "$end" ] && epoch=$(date -u -d "$end" +%s 2>/dev/null)
      if [ -z "$epoch" ]; then
        jq -nc --arg n "$f" '{kind:"cert", name:$n, status:"nok", message:"cannot read certificate", value:null}'; continue
      fi
      days=$(awk -v e="$epoch" -v n="$NOW" 'BEGIN{printf "%.1f", (e-n)/86400}')
      jq -nc --arg n "$f" --argjson d "$days" --arg until "$(date -u -d "@$epoch" +%F)" '
        {kind:"cert", name:$n, value:$d,
         status:(if $d>0 then "ok" else "nok" end),
         message:(if $d>0 then "expires in \($d) days (\($until))" else "expired \(-$d) days ago (\($until))" end)}'
    done
  done
}

collect_cloud() { # provider inventory from the local metadata service (2 s timeout), best effort
  local d="/sys/class/dmi/id" vendor product tag region itype iid ip prov="" zone mt
  vendor=$(cat $d/sys_vendor 2>/dev/null); product=$(cat $d/product_name 2>/dev/null); tag=$(cat $d/chassis_asset_tag 2>/dev/null)
  local m="curl -sf -m 2"
  case "$vendor|$product|$tag" in
    *DigitalOcean*)
      prov=digitalocean
      region=$($m http://169.254.169.254/metadata/v1/region); iid=$($m http://169.254.169.254/metadata/v1/id)
      ip=$($m http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address) ;;
    *Amazon*)
      prov=aws
      local tok; tok=$($m -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
      local h=(-H "X-aws-ec2-metadata-token: $tok") b=http://169.254.169.254/latest/meta-data
      region=$($m "${h[@]}" $b/placement/region); itype=$($m "${h[@]}" $b/instance-type)
      iid=$($m "${h[@]}" $b/instance-id); ip=$($m "${h[@]}" $b/public-ipv4) ;;
    *Hetzner*)
      prov=hetzner
      region=$($m http://169.254.169.254/hetzner/v1/metadata/region); iid=$($m http://169.254.169.254/hetzner/v1/metadata/instance-id)
      ip=$($m http://169.254.169.254/hetzner/v1/metadata/public-ipv4) ;;
    *"Google Compute Engine"*|*Google*)
      prov=gcp
      local g="http://169.254.169.254/computeMetadata/v1/instance"
      zone=$($m -H 'Metadata-Flavor: Google' $g/zone); region=$(basename "${zone:-}" | sed 's/-[a-z]$//')
      mt=$($m -H 'Metadata-Flavor: Google' $g/machine-type); itype=$(basename "${mt:-}")
      iid=$($m -H 'Metadata-Flavor: Google' $g/id)
      ip=$($m -H 'Metadata-Flavor: Google' $g/network-interfaces/0/access-configs/0/external-ip) ;;
    *7783-7084-3265-9085-8269-3286-77*)
      prov=azure
      local az; az=$($m -H 'Metadata: true' 'http://169.254.169.254/metadata/instance/compute?api-version=2021-02-01')
      region=$(jq -r '.location // empty' <<<"$az" 2>/dev/null); itype=$(jq -r '.vmSize // empty' <<<"$az" 2>/dev/null)
      iid=$(jq -r '.vmId // empty' <<<"$az" 2>/dev/null)
      ip=$($m -H 'Metadata: true' 'http://169.254.169.254/metadata/instance/network/interface/0/ipv4/ipAddress/0/publicIpAddress?api-version=2021-02-01&format=text') ;;
    *) echo null; return ;;
  esac
  jq -nc --arg p "$prov" --arg r "${region:-}" --arg t "${itype:-}" --arg i "${iid:-}" --arg ip "${ip:-}" '
    def n: if .=="" then null else . end;
    {provider:$p, region:($r|n), instance_type:($t|n), instance_id:($i|n), public_ipv4:($ip|n)}'
}

# Directories/files to watch (backups, uploads...). Measured at their own interval (default
# 1 h) because walking a big tree is expensive; only measured paths are sent.
collect_paths() {
  local p interval t tf rc out size files newest msg last
  while IFS=$'\t' read -r p interval t; do
    [ -n "$p" ] || continue
    if [ "$FORCE" != 1 ]; then
      last=$(st_get ".paths.\"$p\""); [ -z "$last" ] || [ $((NOW - last)) -ge "$interval" ] || continue
    fi
    st_ok "$(jq -nc --arg p "$p" --argjson n "$NOW" '{paths:{($p):$n}}')"
    if [ ! -e "$p" ]; then
      jq -nc --arg p "$p" '{path:$p, status:"nok", message:"path not found"}'; continue
    fi
    tf=$(mktemp)
    if [ -f "$p" ]; then
      printf '%s %s\n' "$(stat -c %s "$p" 2>/dev/null)" "$(stat -c %Y "$p" 2>/dev/null)" > "$tf"; rc=0
    else
      tmo "$t" find -H "$p" -type f -printf '%s %T@\n' >"$tf" 2>/dev/null; rc=$?
    fi
    if [ "$rc" = 124 ]; then
      rm -f "$tf"
      jq -nc --arg p "$p" --arg t "$t" '{path:$p, status:"nok", message:"measuring timed out after \($t)s (raise timeout_seconds or interval_seconds)"}'; continue
    fi
    out=$(awk '{s+=$1; n++; if($2>m)m=$2} END{printf "%.0f %.0f %.0f", s, n, m}' "$tf"); rm -f "$tf"
    read -r size files newest <<<"$out"
    msg=""; [ "$rc" != 0 ] && msg="some entries not readable"
    [ "${files:-0}" = 0 ] && msg="no files"
    jq -nc --arg p "$p" --argjson s "${size:-0}" --argjson f "${files:-0}" --argjson nw "${newest:-0}" --argjson now "$NOW" --arg m "$msg" '
      {path:$p, status:"ok", message:$m, size_bytes:$s, files:$f,
       newest_file_age_seconds:(if $f>0 then ($now-$nw) else null end)}'
  done < <(jq -r '.paths[]? | (if type=="string" then [., 3600, 120] else [.path, (.interval_seconds // 3600), (.timeout_seconds // 120)] end) | @tsv' "$CONFIG")
}

# Custom checks: a command from config.json. Exit 0 = ok. type "number": the last output line is
# stored as the value (queue length, backup age, ...) so the platform can alert on thresholds.
collect_checks() {
  local n i name cmd type t interval last s0 s1 out rc val msg status ms
  n=$(jq -r '.checks | length' "$CONFIG" 2>/dev/null); [ -n "$n" ] || n=0
  for ((i=0; i<n; i++)); do
    name=$(jq -r ".checks[$i].name // empty" "$CONFIG"); cmd=$(jq -r ".checks[$i].command // empty" "$CONFIG")
    [ -n "$name" ] && [ -n "$cmd" ] || continue
    type=$(jq -r ".checks[$i].type // \"status\"" "$CONFIG"); t=$(jq -r ".checks[$i].timeout_seconds // 10" "$CONFIG")
    interval=$(jq -r ".checks[$i].interval_seconds // 0" "$CONFIG")
    if [ "$interval" -gt 0 ] && [ "$FORCE" != 1 ]; then
      last=$(st_get ".checks.\"$name\""); [ -z "$last" ] || [ $((NOW - last)) -ge "$interval" ] || continue
      st_ok "$(jq -nc --arg p "$name" --argjson n "$NOW" '{checks:{($p):$n}}')"
    fi
    s0=$(date +%s%N 2>/dev/null)
    out=$(tmo "$t" bash -c "$cmd" 2>&1); rc=$?
    s1=$(date +%s%N 2>/dev/null)
    ms=null; case "$s0$s1" in *[!0-9]*|'') ;; *) ms=$(( (s1 - s0) / 1000000 )) ;; esac
    msg=$(printf '%s' "$out" | tr '\n\r\t' '   ' | cut -c1-200)
    status=ok; val=null
    if [ "$rc" = 124 ]; then status=nok; msg="timed out after ${t}s"
    elif [ "$rc" != 0 ]; then status=nok; [ -n "$msg" ] || msg="exit code $rc"
    elif [ "$type" = "number" ]; then
      val=$(printf '%s\n' "$out" | awk 'NF{l=$0} END{print l}' | tr -d '[:space:]')
      case "$val" in ''|*[!0-9.eE+-]*) status=nok; msg="output is not a number: $msg"; val=null ;; esac
    fi
    jq -nc --arg n "$name" --arg s "$status" --arg m "$msg" --argjson v "${val:-null}" --argjson ms "$ms" \
      '{kind:"custom", name:$n, status:$s, message:$m, value:$v, duration_ms:$ms}'
  done
}

# -------------------------------------------------------------- Security
collect_security() {
  [ "$(cfgb '.security' true)" = "true" ] || { echo null; return; }
  local last fails="" inst=false run=false banned="" jails j b fw="none" fwactive=false
  local ports_tsv ports_now prev_ports sshd_out rootlogin pw who_n

  # failed ssh logins since the last delivered run (cap 1 h); null on the first run
  last=$(st_get '.last_run')
  st_ok "$(jq -nc --argjson n "$NOW" '{last_run:$n}')"
  if [ -n "$last" ] && have journalctl; then
    [ $((NOW - last)) -gt 3600 ] && last=$((NOW - 3600))
    fails=$(journalctl _COMM=sshd --since "@$last" --no-pager -q -o cat 2>/dev/null | grep -cE 'Failed (password|publickey|keyboard-interactive)')
  fi

  if have fail2ban-client; then
    inst=true
    if tmo 5 fail2ban-client ping >/dev/null 2>&1; then
      run=true; banned=0
      jails=$(tmo 5 fail2ban-client status 2>/dev/null | awk -F'Jail list:' '/Jail list:/{gsub(/[ \t]/,"",$2); print $2}')
      for j in ${jails//,/ }; do
        b=$(tmo 5 fail2ban-client status "$j" 2>/dev/null | awk -F: '/Currently banned/{gsub(/[ \t]/,"",$2); print $2}')
        banned=$((banned + ${b:-0}))
      done
    fi
  fi

  # firewall on this host (a provider-level cloud firewall is not visible from inside)
  if have ufw && tmo 5 ufw status 2>/dev/null | grep -q '^Status: active'; then fw=ufw; fwactive=true
  elif have firewall-cmd && tmo 5 firewall-cmd --state >/dev/null 2>&1; then fw=firewalld; fwactive=true
  elif have nft && tmo 5 nft list ruleset 2>/dev/null | grep -q 'hook input.*policy drop'; then fw=nftables; fwactive=true
  elif have iptables && tmo 5 iptables -S INPUT 2>/dev/null | grep -qE '^-P INPUT (DROP|REJECT)|^-A INPUT'; then fw=iptables; fwactive=true
  fi

  # listening sockets reachable from outside (not loopback); "new" = not there on the last delivered run
  ports_now=null; ports_tsv=""
  if have ss; then
    ports_tsv=$(ss -H -lntup 2>/dev/null | awk '{
      n=split($5,a,":"); port=a[n]; addr=substr($5,1,length($5)-length(port)-1)
      if (addr ~ /^127\./ || addr ~ /^\[?::1\]?$/) next
      proc=""; if (match($0,/users:\(\("[^"]+"/)) proc=substr($0,RSTART+9,RLENGTH-10)
      print $1":"port"\t"proc}' | sort -u)
  fi
  prev_ports=$(jq -c '.ports // null' <<<"$STATE")
  if have ss; then
    st_ok "$(jq -nc --arg t "$ports_tsv" '{ports:($t|split("\n")|map(select(length>0)|split("\t")[0])|unique)}')"
  fi

  sshd_out=$(tmo 5 sshd -T 2>/dev/null)
  rootlogin=$(awk '$1=="permitrootlogin"{print $2; exit}' <<<"$sshd_out")
  pw=$(awk '$1=="passwordauthentication"{print $2; exit}' <<<"$sshd_out")
  who_n=$(who 2>/dev/null | wc -l | tr -d ' ')

  jq -nc --arg fails "$fails" --argjson inst "$inst" --argjson run "$run" --arg banned "$banned" \
    --arg fw "$fw" --argjson fwa "$fwactive" --arg who "$who_n" --arg rl "${rootlogin:-}" --arg pw "${pw:-}" \
    --arg tsv "$ports_tsv" --argjson hass "$(have ss && echo true || echo false)" --argjson prev "${prev_ports:-null}" '
    ($tsv|split("\n")|map(select(length>0)|split("\t")|{port:.[0], process:(.[1]//"")})) as $now |
    {ssh_failed_logins:($fails|tonumber? // null),
     ssh:{root_login:(if $rl=="" then null else $rl end), password_auth:(if $pw=="" then null else ($pw=="yes") end)},
     fail2ban:{installed:$inst, running:$run, banned:($banned|tonumber? // null)},
     firewall:{active:$fwa, type:$fw},
     logged_in_users:($who|tonumber? // null),
     listening_ports:(if $hass then ($now|length) else null end),
     new_ports:(if $hass and $prev!=null then ($now|map(select(.port as $p | ($prev|index($p))==null))) else null end)}'
}

# ------------------------------------------------------ Docker extras
# Per-container restart count, json log size (the classic disk filler), cpu and memory.
docker_extras() {
  local ids insp stats
  ids=$(tmo 10 docker ps -aq 2>/dev/null)
  [ -n "$ids" ] || { echo '{}'; return; }
  insp=$(tmo 15 docker inspect --format '{{.Name}}|{{.RestartCount}}|{{.LogPath}}' $ids 2>/dev/null | while IFS='|' read -r n rc lp; do
    sz=""; [ -n "$lp" ] && [ -f "$lp" ] && sz=$(stat -c %s "$lp" 2>/dev/null)
    printf '%s\t%s\t%s\n' "${n#/}" "$rc" "$sz"
  done)
  stats=""
  [ -n "$DSTATS_FILE" ] && stats=$(cat "$DSTATS_FILE" 2>/dev/null)
  jq -nc --arg i "$insp" --arg s "$stats" '
    def tobytes: try (capture("^(?<n>[0-9.]+)\\s*(?<u>[A-Za-z]*)") | (.n|tonumber) *
      ({"B":1,"kB":1000,"KB":1000,"MB":1e6,"GB":1e9,"TB":1e12,"KiB":1024,"MiB":1048576,"GiB":1073741824,"TiB":1099511627776}[.u] // 1) | floor) catch null;
    ( [$i|split("\n")[]|select(length>0)|split("\t")|{(.[0]):{restart_count:(.[1]|tonumber? // null), log_bytes:(.[2]|tonumber? // null)}}] | add // {} ) as $a |
    ( [$s|split("\n")[]|select(length>0)|split("\t")|{(.[0]):{cpu_percent:(.[1]|rtrimstr("%")|tonumber? // null), memory_bytes:(.[2]|split(" / ")[0]|tobytes)}}] | add // {} ) as $b |
    ($a * $b)'
}

docker_disk() {
  tmo 30 docker system df --format '{{json .}}' 2>/dev/null | jq -sc '
    def hb: try (capture("^(?<n>[0-9.]+)\\s*(?<u>[A-Za-z]*)") | (.n|tonumber) *
      ({"B":1,"kB":1000,"KB":1000,"MB":1e6,"GB":1e9,"TB":1e12}[.u] // 1) | floor) catch null;
    if length==0 then null else
    {images_bytes:(map(select(.Type=="Images")|.Size|hb)|add),
     volumes_bytes:(map(select(.Type=="Local Volumes")|.Size|hb)|add),
     reclaimable_bytes:(map(.Reclaimable|hb)|add)} end' 2>/dev/null
}

# docker stats takes seconds with many containers: start it in the background, read it later
start_dstats() {
  have docker || return 0
  [ "$(cfgb '.docker' true)" = "true" ] && [ "$(cfgb '.docker_stats' true)" = "true" ] || return 0
  DSTATS_FILE=$(mktemp "${TMPDIR:-/tmp}/infra-dstats.XXXXXX") || { DSTATS_FILE=""; return 0; }
  ( tmo 20 docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' > "$DSTATS_FILE" 2>/dev/null ) &
  DSTATS_PID=$!
}

# ---------------------------------------------------------------- Main
dbg "collecting"
start_top; start_dstats
CPU=$(collect_cpu)
[ -n "${TOP_PID:-}" ] && wait "$TOP_PID" 2>/dev/null
[ -n "${DSTATS_PID:-}" ] && wait "$DSTATS_PID" 2>/dev/null
MEM=$(collect_memory)
DISKS=$(collect_disks)
OSINFO=$(collect_os)
DOCKER=$(collect_docker)
SERVICES=$(collect_services | jq -s .)
PATHS=$(collect_paths | jq -s .)

NET=$(collect_network); IO=$(collect_io); PSI=$(collect_psi); TIMESYNC=$(collect_timesync)
FAILED=$(collect_failed_units); OOM=$(collect_oom); REBOOT=$(collect_reboot); TOP=$(collect_top)
UPTIME=$(awk '{printf "%d",$1}' /proc/uptime 2>/dev/null)
UPDATES=null; CERTS=''
if slow_due updates; then
  UPDATES=$(collect_updates); [ -n "$UPDATES" ] || UPDATES=null
  st_ok "$(jq -nc --argjson n "$NOW" '{slow:{updates:$n}}')"
fi
if slow_due certs; then
  CERTS=$(collect_certs | jq -s . 2>/dev/null)
  st_ok "$(jq -nc --argjson n "$NOW" '{slow:{certs:$n}}')"
fi
CHECKS=$( { [ -n "$CERTS" ] && jq -c '.[]' <<<"$CERTS"; collect_checks; } | jq -s . )

CLOUD=$(st_get '.cloud'); [ -n "$CLOUD" ] || CLOUD=null
if slow_due cloud; then
  CLOUD=$(collect_cloud); [ -n "$CLOUD" ] || CLOUD=null
  st_always "$(jq -nc --argjson c "$CLOUD" --argjson n "$NOW" '{cloud:$c, slow:{cloud:$n}}')"
fi
SECURITY=$(collect_security); [ -n "$SECURITY" ] || SECURITY=null

# Docker disk usage is a slow item too (docker system df walks images/volumes)
if jq -e '.installed==true and .daemon_running==true' <<<"$DOCKER" >/dev/null 2>&1 && slow_due dockerdisk; then
  DDISK=$(docker_disk); [ -n "$DDISK" ] || DDISK=null
  DOCKER=$(jq -c --argjson d "$DDISK" 'if $d!=null then . + {disk:$d} else . end' <<<"$DOCKER")
  st_ok "$(jq -nc --argjson n "$NOW" '{slow:{dockerdisk:$n}}')"
fi

# Reference block: what rarely changes. Sent when it changed, on first run, or every
# reference_interval_seconds (0 = every run), so reception always has fresh machine info.
SYSTEM=$(jq -nc --arg name "$SERVER_NAME" --arg host "$(hostname 2>/dev/null)" --argjson os "$OSINFO" \
  --argjson cpu "$CPU" --argjson docker "$DOCKER" --argjson cloud "$CLOUD" '
  {server:{name:$name, hostname:$host}, os:$os, cpu:{model:$cpu.model, cores:$cpu.cores},
   docker:{installed:($docker.installed // null), version:($docker.version // null)}, cloud:$cloud}')
REF_HASH=$(jq -S -c . <<<"$SYSTEM" | sha256_hex)
INC_REF=false
if [ "$FORCE" = 1 ] || [ "$REF_INT" -le 0 ] \
   || [ "$(st_get '.ref.hash')" != "$REF_HASH" ] \
   || [ $((NOW - $(st_get '.ref.sent_at // 0'))) -ge "$REF_INT" ]; then
  INC_REF=true
  st_ok "$(jq -nc --arg h "$REF_HASH" --argjson n "$NOW" '{ref:{hash:$h, sent_at:$n}}')"
fi

PAYLOAD=$(jq -nc \
  --arg system "$SYSTEM_ID" --argjson schema "$SCHEMA_VERSION" --arg agent "$AGENT_VERSION" \
  --arg ts "$(date -u +%FT%TZ)" --argjson sys "$SYSTEM" --argjson incref "$INC_REF" \
  --argjson cpu "$CPU" --argjson mem "$MEM" --argjson disks "${DISKS:-[]}" \
  --argjson docker "$DOCKER" --argjson services "${SERVICES:-[]}" \
  --argjson paths "${PATHS:-[]}" --argjson checks "${CHECKS:-[]}" --argjson security "$SECURITY" \
  --argjson up "$(num "$UPTIME")" --argjson net "$NET" --argjson io "$IO" --argjson psi "$PSI" \
  --argjson tsync "$TIMESYNC" --argjson failed "$FAILED" --argjson oom "$OOM" --argjson reboot "$REBOOT" \
  --argjson top "$TOP" --argjson updates "$UPDATES" '
  ([ ($disks[]|select(.status=="nok")|"disk \(.path)"),
     (if $docker.status=="nok" then "docker" else empty end),
     ($services[]|select(.status=="nok")|"service \(.name)"),
     (if (($failed.count // 0) > 0) then "failed units (\($failed.names|join(", ")))" else empty end),
     ($paths[]|select(.status=="nok")|"path \(.path)"),
     ($checks[]|select(.status=="nok")|"\(if .kind=="cert" then "cert" else "check" end) \(.name)") ]) as $bad |
  {schema_version:$schema, system_id:$system,
   status:(if ($bad|length)>0 then "nok" else "ok" end),
   message:(if ($bad|length)>0 then "not ok: \($bad|join(", "))" else "" end),
   agent_version:$agent, collected_at:$ts}
  + (if $incref then {system:$sys} else {} end)
  + {cpu:($cpu|del(.model)), memory:$mem.memory, swap:$mem.swap, disks:$disks, docker:$docker, services:$services,
     health:({uptime_seconds:$up, rebooted:$reboot, oom_kills:$oom, time_sync:$tsync, failed_units:$failed,
              pressure:$psi, io:$io, network:$net, top_processes:$top}
             + (if $updates!=null then {updates:$updates} else {} end)),
     paths:$paths, checks:$checks}
  + (if $security!=null then {security:$security} else {} end)') || { log "failed to build payload"; exit 1; }

if [ "$DRY_RUN" = 1 ]; then
  echo "$PAYLOAD" | jq .
  exit 0
fi

BODY=$(mktemp) || exit 1
printf '%s' "$PAYLOAD" > "$BODY"

attempt=0
while :; do
  # token goes through curl's stdin config so it never shows in `ps`
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl -sS -K - \
          -o /dev/null -w '%{http_code}' --max-time "$TIMEOUT_S" \
          -X POST -H 'Content-Type: application/json' \
          -H "User-Agent: infra-metrics/$AGENT_VERSION" \
          --data-binary @"$BODY" "$ENDPOINT" 2>&1)
  case "$code" in
    2??) dbg "sent ok ($code)"; save_state 1; exit 0 ;;
    4??) log "rejected by server (HTTP $code), not retrying"; save_state 0; exit 1 ;;
  esac
  attempt=$((attempt+1))
  if [ "$attempt" -gt "$RETRIES" ]; then
    log "send failed after $attempt attempts (last: $code)"; save_state 0; exit 1
  fi
  sleep $((attempt*2))
done
