#!/usr/bin/env bash
#
# infra-metrics-bsd.sh — macOS / BSD variant of infra-metrics-linux.sh.
# Same config.json, same JSON payload shape (os.family = "macos" | "bsd").
#
# Supported: macOS (tested), FreeBSD (full support, untested), OpenBSD, NetBSD,
# DragonFly (best effort: unknown memory values are sent as null, never guessed).
#
# Requires: bash (3.2+ is enough), jq, curl.
#   macOS:   brew install jq        FreeBSD: pkg install bash jq curl
#   OpenBSD: pkg_add bash jq curl
#
# Usage: infra-metrics-bsd.sh [-c /path/config.json] [--dry-run] [--debug]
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
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/sbin"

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
    -h|--help)   sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

log()  { echo "$(date -u +%FT%TZ) infra-metrics: $*" >&2; }
dbg()  { [ "$DEBUG" = 1 ] && log "debug: $*"; return 0; }
have() { command -v "$1" >/dev/null 2>&1; }
# run a command with a time limit (macOS has no `timeout`: gtimeout from coreutils, else a pure-bash fallback)
tmo() {
  local s="$1"; shift
  if have timeout; then timeout "$s" "$@"; return; fi
  if have gtimeout; then gtimeout "$s" "$@"; return; fi
  "$@" & local pid=$! rc w
  ( sleep "$s"; kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 & w=$!
  wait "$pid" 2>/dev/null; rc=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  [ "$rc" = 143 ] && rc=124
  return "$rc"
}

OS_NAME="$(uname -s)"
case "$OS_NAME" in
  Darwin)                              FAMILY="macos" ;;
  FreeBSD|OpenBSD|NetBSD|DragonFly)    FAMILY="bsd" ;;
  *) echo "unsupported OS: $OS_NAME (use infra-metrics-linux.sh for Linux)" >&2; exit 1 ;;
esac

for bin in jq curl awk df sysctl; do
  have "$bin" || { log "missing required tool: $bin"; exit 1; }
done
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
  if have shasum; then shasum -a 256 | awk '{print $1}'
  elif have sha256sum; then sha256sum | awk '{print $1}'
  elif have sha256; then sha256 -q
  elif have openssl; then openssl dgst -sha256 | awk '{print $NF}'
  else return 1; fi
}

# Stable id for this machine, so system_id can be left out of config.json (same machine =
# same id after every restart or reinstall of the agent). The hardware UUID is hashed and
# never sent. Cloned VMs must have distinct hardware/host UUIDs.
derive_system_id() {
  local raw="" h
  if [ "$OS_NAME" = "Darwin" ] && have ioreg; then
    raw=$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | awk -F'"' '/IOPlatformUUID/{print $4; exit}')
  else
    # FreeBSD/DragonFly: kern.hostuuid, OpenBSD: hw.uuid, NetBSD: machdep.dmi.system-uuid
    for k in kern.hostuuid hw.uuid machdep.dmi.system-uuid; do
      raw=$(sysctl -n "$k" 2>/dev/null | tr -d '[:space:]')
      [ -n "$raw" ] && break
    done
  fi
  if [ -z "$raw" ]; then raw="hostname:$(hostname 2>/dev/null)"; dbg "no hardware uuid, deriving system_id from hostname"; fi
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

# No flock on macOS/BSD: use an atomic mkdir lock with stale-pid detection.
# Per user (uid in the name), so a manual run as one user never blocks cron running as another.
# Overridable with INFRA_LOCK_FILE.
LOCKDIR="${INFRA_LOCK_FILE:-${TMPDIR:-/tmp}/infra-metrics.$(id -u).lock}"
BODY=""
DSTATS_FILE=""
cleanup() { rm -f "$BODY" "${UPD_ALWAYS:-}" "${UPD_OK:-}" "${DSTATS_FILE:-}"; rm -rf "$LOCKDIR"; }
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  oldpid=$(cat "$LOCKDIR/pid" 2>/dev/null)
  if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
    log "previous run still active, skipping"; exit 0
  fi
  rm -rf "$LOCKDIR"; mkdir "$LOCKDIR" 2>/dev/null || { log "cannot take lock $LOCKDIR$(ls -ld "$LOCKDIR" 2>/dev/null | awk '{print " (owner " $3 ")"}'); fix: rm -rf $LOCKDIR"; exit 1; }
fi
echo $$ > "$LOCKDIR/pid"
trap cleanup EXIT

num()  { case "$1" in ''|*[!0-9.]*) echo 0 ;; *) echo "$1" ;; esac; }
# number or JSON null
numn() { case "$1" in ''|*[!0-9.]*) echo null ;; *) echo "$1" ;; esac; }

# ---------------------------------------------------------------- CPU
cp_sample() { # "total idle" from kern.cp_time (idle is always the last field)
  sysctl -n kern.cp_time 2>/dev/null | tr ',' ' ' | awk '{t=0; for(i=1;i<=NF;i++) t+=$i; print t, $NF}'
}

collect_cpu() {
  local usage="" cores model l
  if [ "$FAMILY" = "macos" ]; then
    local idle
    idle=$(top -l 2 -n 0 -s 1 2>/dev/null | awk '/^CPU usage/{l=$0} END{
      n=split(l,a," "); for(i=1;i<=n;i++) if(a[i]=="idle"){v=a[i-1]; sub("%","",v); print v}}')
    [ -n "$idle" ] && usage=$(awk -v i="$idle" 'BEGIN{printf "%.2f", 100-i}')
    model=$(sysctl -n machdep.cpu.brand_string 2>/dev/null)
  else
    local a b
    a=$(cp_sample); sleep 1; b=$(cp_sample)
    usage=$(awk -v a="$a" -v b="$b" 'BEGIN{split(a,x," "); split(b,y," ");
      dt=y[1]-x[1]; di=y[2]-x[2]; if(dt>0) printf "%.2f", (dt-di)*100/dt}')
    model=$(sysctl -n hw.model 2>/dev/null)
  fi
  [ -n "$model" ] || model=$(sysctl -n hw.model 2>/dev/null)
  cores=$(sysctl -n hw.ncpu 2>/dev/null)
  # "load averages: 1.20 1.30 1.40" (macOS/BSD uptime; commas on some systems)
  l=$(uptime | sed 's/.*load averages*: *//' | tr -d ',')
  set -- $l
  jq -n --argjson usage "$(numn "$usage")" --argjson cores "$(num "$cores")" --arg model "${model:-}" \
        --argjson l1 "$(num "${1:-}")" --argjson l5 "$(num "${2:-}")" --argjson l15 "$(num "${3:-}")" \
    '{usage_percent:$usage, iowait_percent:null, cores:$cores, model:$model,
      load_avg:{"1m":$l1,"5m":$l5,"15m":$l15}}'
}

# ------------------------------------------------------ Memory + Swap
# size like 12.5M / 3G / 400K -> bytes
to_bytes='function tb(v,  u,n){u=substr(v,length(v),1); n=v+0;
  if(u=="K")n*=1024; else if(u=="M")n*=1048576; else if(u=="G")n*=1073741824; else if(u=="T")n*=1099511627776; return n}'

mem_raw() { # prints: total available cached   (empty = unknown)
  local total
  total=$(sysctl -n hw.memsize 2>/dev/null || sysctl -n hw.physmem 2>/dev/null)
  case "$OS_NAME" in
    Darwin)
      vm_stat 2>/dev/null | awk -v total="$total" '
        /page size of/{for(i=1;i<=NF;i++) if($i=="of") ps=$(i+1)+0}
        /^Pages free/{f=$NF+0} /^Pages inactive/{ia=$NF+0}
        /^Pages speculative/{s=$NF+0} /^File-backed/{c=$NF+0}
        END{printf "%.0f %.0f %.0f\n", total, (f+ia+s)*ps, c*ps}' ;;
    FreeBSD|DragonFly)
      local ps fr ina ca arc
      ps=$(sysctl -n vm.stats.vm.v_page_size 2>/dev/null)
      fr=$(sysctl -n vm.stats.vm.v_free_count 2>/dev/null)
      ina=$(sysctl -n vm.stats.vm.v_inactive_count 2>/dev/null)
      ca=$(sysctl -n vm.stats.vm.v_cache_count 2>/dev/null); ca=${ca:-0}
      arc=$(sysctl -n kstat.zfs.misc.arcstats.size 2>/dev/null); arc=${arc:-0}
      if [ -n "$ps" ] && [ -n "$fr" ] && [ -n "$ina" ]; then
        awk -v t="$total" -v p="$ps" -v f="$fr" -v i="$ina" -v c="$ca" -v a="$arc" \
          'BEGIN{printf "%.0f %.0f %.0f\n", t, (f+i+c)*p+a, c*p+a}'
      else echo "$total  "; fi ;;
    OpenBSD)
      # "Memory: Real: 187M/1137M act/tot Free: 2788M Cache: 477M Swap: 0K/1024M"
      top -b -d1 2>/dev/null | awk -v total="$total" "$to_bytes"'
        /^Memory:/{for(i=1;i<=NF;i++){ if($i=="Free:")f=tb($(i+1)); if($i=="Cache:")c=tb($(i+1)) }}
        END{ if(f!="") printf "%.0f %.0f %.0f\n", total, f+c, c; else printf "%.0f  \n", total }' ;;
    *) echo "$total  " ;;
  esac
}

swap_raw() { # prints: total used (bytes)
  case "$OS_NAME" in
    Darwin) # total = 2048.00M  used = 1000.00M  free = 1048.00M
      sysctl -n vm.swapusage 2>/dev/null | awk "$to_bytes"'{for(i=1;i<=NF;i++){
        if($i=="total")t=tb($(i+2)); if($i=="used")u=tb($(i+2))} printf "%.0f %.0f\n", t, u}' ;;
    FreeBSD|DragonFly)
      swapinfo -k 2>/dev/null | awk 'NR>1 && $1!="Total"{t+=$2; u+=$3} END{printf "%.0f %.0f\n", t*1024, u*1024}' ;;
    OpenBSD|NetBSD) # total: 1048576 1K-blocks allocated, 0 used, 1048576 available
      swapctl -sk 2>/dev/null | awk '/^total:/{printf "%.0f %.0f\n", $2*1024, $5*1024}' ;;
  esac
}

collect_memory() {
  local total avail cached st su
  read -r total avail cached <<< "$(mem_raw)"
  read -r st su <<< "$(swap_raw)"
  jq -n --argjson total "$(numn "${total:-}")" --argjson avail "$(numn "${avail:-}")" \
        --argjson cached "$(numn "${cached:-}")" --argjson st "$(num "${st:-}")" --argjson su "$(num "${su:-}")" '
    {memory:{total_bytes:$total,
             used_bytes:(if $avail==null or $total==null then null else $total-$avail end),
             available_bytes:$avail, cached_bytes:$cached,
             used_percent:(if $avail==null or $total==null or $total==0 then null
                           else ((($total-$avail)*10000/$total|round)/100) end)},
     swap:{total_bytes:$st, used_bytes:$su, free_bytes:($st-$su),
           used_percent:(if $st>0 then (($su*10000/$st|round)/100) else 0 end)}}'
}

# --------------------------------------------------------------- Disks
collect_disks() {
  local path out
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ ! -e "$path" ]; then
      jq -nc --arg p "$path" '{path:$p, status:"nok", message:"path not found"}'; continue
    fi
    # Filesystem 1K-blocks Used Avail Capacity iused ifree %iused Mounted-on
    out=$(tmo 10 df -ik "$path" 2>/dev/null | awk 'NR==2{print $1,$2,$3,$4,$6,$7}')
    if [ -z "$out" ]; then
      jq -nc --arg p "$path" '{path:$p, status:"nok", message:"df failed"}'; continue
    fi
    local mount
    mount=$(tmo 10 df -k "$path" 2>/dev/null | awk 'NR==2{print $NF}')
    jq -nc --arg p "$path" --arg d "$out" --arg m "$mount" '
      ($d|split(" ")|map(tonumber? // .)) as $x |
      ($x[1]*1024) as $tot | ($x[2]*1024) as $used |
      ($x[4] + $x[5]) as $it |
      {path:$p, status:"ok", message:"", filesystem:$x[0], mount:$m,
       total_bytes:$tot, used_bytes:$used, available_bytes:($x[3]*1024),
       used_percent:(if $tot>0 then (($used*10000/$tot|round)/100) else 0 end),
       inodes_total:$it, inodes_used:$x[4],
       inodes_used_percent:(if $it>0 then (($x[4]*100/$it|round)) else 0 end)}'
  done < <(jq -r '.disks[]? // empty' "$CONFIG") | jq -s .
}

# ------------------------------------------------------------------ OS
collect_os() {
  local name id version version_id pretty virt
  if [ "$FAMILY" = "macos" ]; then
    name=$(sw_vers -productName 2>/dev/null); version_id=$(sw_vers -productVersion 2>/dev/null)
    version="$version_id ($(sw_vers -buildVersion 2>/dev/null))"
    id="macos"
    [ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = "1" ] && virt="vm" || virt="none"
  else
    name="$OS_NAME"; id=$(echo "$OS_NAME" | tr '[:upper:]' '[:lower:]')
    version_id=$(freebsd-version 2>/dev/null || uname -r); version="$version_id"
    virt=$(sysctl -n kern.vm_guest 2>/dev/null); [ -n "$virt" ] || virt="unknown"
  fi
  pretty="$name $version_id"
  jq -n --arg family "$FAMILY" --arg name "$name" --arg id "$id" --arg version "$version" \
        --arg vid "$version_id" --arg pretty "$pretty" --arg kernel "$(uname -r)" \
        --arg kver "$(uname -v)" --arg arch "$(uname -m)" --arg virt "$virt" \
    '{family:$family, name:$name, id:$id, version:$version, version_id:$vid, pretty_name:$pretty,
      kernel_version:$kernel, kernel_build:$kver, architecture:$arch,
      virtualization:$virt}'
}

# -------------------------------------------------------------- Docker
collect_docker() {
  if [ "$(cfgb '.docker' true)" != "true" ]; then jq -nc '{enabled:false, status:"ok", message:"docker monitoring disabled"}'; return; fi
  if ! have docker; then jq -nc '{installed:false, status:"ok", message:"docker not installed"}'; return; fi
  local ver
  ver=$(tmo 5 docker version --format '{{.Server.Version}}' 2>/dev/null)
  if [ -z "$ver" ]; then jq -nc '{installed:true, daemon_running:false, status:"nok", message:"docker daemon not running"}'; return; fi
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
# No systemd here: a service is "running" if its process exists or its port answers.
# type|name|process names|binaries|port
KNOWN_SERVICES='mysql|mysql|mysqld mariadbd|mysqld mariadbd mysql|3306
postgres|postgres|postgres|postgres psql pg_ctl|5432
redis|redis|redis-server|redis-server|6379
mongodb|mongodb|mongod|mongod|27017
memcached|memcached|memcached|memcached|11211
rabbitmq|rabbitmq||rabbitmq-server|5672
nginx|nginx|nginx|nginx|80
apache|apache|httpd apache2|httpd apache2|
php-fpm|php-fpm|php-fpm|php-fpm|'

port_open() { [ -n "$1" ] || return 1; tmo 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1" 2>/dev/null; }

any_running() { local p; for p in $1; do pgrep -x "$p" >/dev/null 2>&1 && return 0; done; return 1; }
any_installed() { local b; for b in $1; do have "$b" && return 0; done; return 1; }

service_version() {
  case "$1" in
    mysql)    tmo 3 mysqld --version 2>/dev/null || tmo 3 mysql --version 2>/dev/null ;;
    postgres) tmo 3 psql --version 2>/dev/null ;;
    redis)    tmo 3 redis-server --version 2>/dev/null ;;
    mongodb)  tmo 3 mongod --version 2>/dev/null | head -1 ;;
    nginx)    tmo 3 nginx -v 2>&1 ;;
    *) ;;
  esac | head -1
}

emit_service() { # name type procs bins port explicit
  local name="$1" type="$2" procs="$3" bins="$4" port="$5" explicit="$6"
  local prun="null" popen="null" status
  if [ -n "$procs" ]; then if any_running "$procs"; then prun="true"; else prun="false"; fi; fi
  if [ -n "$port" ]; then if port_open "$port"; then popen="true"; else popen="false"; fi; fi
  if [ "$prun" = "true" ] || [ "$popen" = "true" ]; then status="running"
  elif [ "$explicit" = 1 ] || any_installed "$bins"; then status="stopped"
  else status="not_installed"; fi
  # autodetect only reports what is running; list must-run services in services.custom
  [ "$explicit" = 0 ] && [ "$status" != "running" ] && return
  jq -nc --arg name "$name" --arg type "$type" --arg status "$status" \
         --arg ver "$(service_version "$type")" --argjson port "${port:-null}" \
         --argjson prun "$prun" --argjson popen "$popen" '
    (if $status=="not_installed" then "not installed" else ([(if $prun!=null then "process \(if $prun then "running" else "not running" end)" else empty end), (if $port!=null then "port \($port) \(if $popen then "open" else "closed" end)" else empty end)] | join(", ")) end) as $msg |
    {name:$name, type:$type, status:(if $status=="running" then "ok" else "nok" end), state:$status, message:$msg,
     unit:null, unit_state:null,
     process_running:$prun, port:$port, port_open:$popen,
     version:(if $ver=="" then null else $ver end)}'
}

collect_services() {
  local seen=" " name type proc port
  while IFS=$'\t' read -r name type proc port; do
    [ -n "$name" ] || continue
    [ "$proc" = "-" ] && proc=""
    [ "$port" = "-" ] && port=""
    emit_service "$name" "$type" "$proc" "" "$port" 1
    seen="$seen$type "
  done < <(jq -r '.services.custom[]? | [.name, (.type // .name), (.process // "-"), (.port // "-")] | @tsv' "$CONFIG")

  if [ "$(cfgb '.services.autodetect' true)" = "true" ]; then
    local t n procs bins p
    while IFS='|' read -r t n procs bins p; do
      [ -n "$t" ] || continue
      case "$seen" in *" $t "*) continue ;; esac
      emit_service "$n" "$t" "$procs" "$bins" "$p" 0
    done <<< "$KNOWN_SERVICES"
  fi
}

# ------------------------------------------------------------ State file
# Same idea as the Linux script: previous counters, slow-item timestamps, reference hash.
#   st_always  advances immediately (sampled rates)   st_ok  only after the server accepted the payload
NOW=$(date +%s)
STATE_FILE="${INFRA_STATE_FILE:-$(cfg '.state_file // ""')}"
[ -n "$STATE_FILE" ] || STATE_FILE="/var/tmp/infra-metrics.state.json"
STATE='{}'
if [ -r "$STATE_FILE" ]; then STATE=$(jq -c . "$STATE_FILE" 2>/dev/null) || STATE='{}'; fi
[ -n "$STATE" ] || STATE='{}'
UPD_ALWAYS=$(mktemp "${TMPDIR:-/tmp}/infra-upd-a.XXXXXX") || exit 1
UPD_OK=$(mktemp "${TMPDIR:-/tmp}/infra-upd-o.XXXXXX") || exit 1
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

boot_epoch() { # kern.boottime: "{ sec = 1700000000, usec = 0 } ..." (macOS/FreeBSD) or a plain epoch (OpenBSD)
  sysctl -n kern.boottime 2>/dev/null | awk '{
    if (match($0,/sec = [0-9]+/)) {print substr($0,RSTART+6,RLENGTH-6)} else {print $1+0}}'
}
fsize() { stat -f %z "$1" 2>/dev/null || stat -c %s "$1" 2>/dev/null; }

# ------------------------------------------------- Health: rates and deltas
collect_network() { # macOS and FreeBSD only (netstat column layout differs on OpenBSD/NetBSD)
  local cur rx tx er prev prx ptx per pts dt
  case "$OS_NAME" in
    Darwin)  cur=$(netstat -inb 2>/dev/null | awk '$1 ~ /^en[0-9]+\*?$/ && $3 ~ /^<Link#/ {rx+=$(NF-4); tx+=$(NF-1); er+=$(NF-5)+$(NF-2)} END{printf "%.0f %.0f %.0f", rx, tx, er}') ;;
    FreeBSD) cur=$(netstat -ibn 2>/dev/null | awk '$1 !~ /^(lo|pflog|pfsync|enc)/ && $3 ~ /^<Link#/ {rx+=$(NF-4); tx+=$(NF-1); er+=$(NF-6)+$(NF-2)} END{printf "%.0f %.0f %.0f", rx, tx, er}') ;;
    *) echo null; return ;;
  esac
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

collect_reboot() { # true when the boot time differs from the last delivered run
  local bt prev
  bt=$(boot_epoch)
  [ -n "$bt" ] || { echo null; return; }
  st_ok "$(jq -nc --argjson b "$bt" '{btime:$b}')"
  prev=$(st_get '.btime')
  if [ -z "$prev" ]; then echo null
  elif [ $((bt - prev)) -gt 120 ] || [ $((prev - bt)) -gt 120 ]; then echo true
  else echo false; fi
}

# Top 3 by cpu and by memory. Names only, never command lines (arguments can contain secrets).
# ps reports a decaying average, not a 1 s sample like the Linux script.
collect_top() {
  local all cpu mem
  all=$(ps -Ao pid=,pcpu=,pmem=,comm= 2>/dev/null | awk '{c=$0; sub(/^ *[0-9]+ +[0-9.]+ +[0-9.]+ +/,"",c); n=split(c,p,"/"); print $1"\t"p[n]"\t"$2"\t"$3}')
  cpu=$(printf '%s\n' "$all" | sort -t"$(printf '\t')" -k3,3 -nr | head -3)
  mem=$(printf '%s\n' "$all" | sort -t"$(printf '\t')" -k4,4 -nr | head -3)
  jq -nc --arg c "$cpu" --arg m "$mem" '
    def rows: split("\n") | map(select(length>0) | split("\t") |
      {pid:(.[0]|tonumber? // null), name:.[1], cpu_percent:(.[2]|tonumber? // null), memory_percent:(.[3]|tonumber? // null)});
    {cpu:($c|rows), memory:($m|rows)}'
}

# ------------------------------------------- Slow items (default hourly)
collect_certs() { # certificate files: configured paths/globs + Let's Encrypt autodetect
  local pat f end epoch days
  { jq -r '.certificates[]? // empty' "$CONFIG"
    if [ "$(cfgb '.certificates_autodetect' true)" = "true" ]; then
      echo '/etc/letsencrypt/live/*/cert.pem'; echo '/usr/local/etc/letsencrypt/live/*/cert.pem'
    fi
  } | while read -r pat; do
    for f in $pat; do
      [ -f "$f" ] || continue
      end=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | cut -d= -f2)
      epoch=""
      if [ -n "$end" ]; then
        epoch=$(date -j -u -f "%b %e %T %Y %Z" "$end" +%s 2>/dev/null || date -u -d "$end" +%s 2>/dev/null)
      fi
      if [ -z "$epoch" ]; then
        jq -nc --arg n "$f" '{kind:"cert", name:$n, status:"nok", message:"cannot read certificate", value:null}'; continue
      fi
      days=$(awk -v e="$epoch" -v n="$NOW" 'BEGIN{printf "%.1f", (e-n)/86400}')
      jq -nc --arg n "$f" --argjson d "$days" --arg until "$(date -u -r "$epoch" +%F 2>/dev/null || date -u -d "@$epoch" +%F 2>/dev/null)" '
        {kind:"cert", name:$n, value:$d,
         status:(if $d>0 then "ok" else "nok" end),
         message:(if $d>0 then "expires in \($d) days (\($until))" else "expired \(-$d) days ago (\($until))" end)}'
    done
  done
}

# Directories/files to watch (backups, uploads...). Own interval (default 1 h); only measured paths are sent.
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
    tf=$(mktemp "${TMPDIR:-/tmp}/infra-path.XXXXXX")
    if [ -f "$p" ]; then
      stat -f '%z %m' "$p" > "$tf" 2>/dev/null; rc=0
    else
      tmo "$t" find -H "$p" -type f -exec stat -f '%z %m' {} + >"$tf" 2>/dev/null; rc=$?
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

# Custom checks: a command from config.json. Exit 0 = ok. type "number": the last output line is the value.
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
# macOS/BSD: no journald, so no failed-login count; no sshd/fail2ban unless installed.
collect_security() {
  [ "$(cfgb '.security' true)" = "true" ] || { echo null; return; }
  local inst=false run=false banned="" jails j b fw="none" fwactive=false
  local ports_tsv="" prev_ports sshd_out rootlogin pw who_n hasports=false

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

  if [ "$FAMILY" = "macos" ]; then
    if /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -qi 'enabled'; then fw=macos-alf; fwactive=true; fi
  elif have pfctl && tmo 5 pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; then fw=pf; fwactive=true
  elif have ipfw && [ "$(sysctl -n net.inet.ip.fw.enable 2>/dev/null)" = "1" ]; then fw=ipfw; fwactive=true
  fi

  # listening TCP sockets reachable from outside (not loopback)
  if have lsof; then
    hasports=true
    ports_tsv=$(lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1{n=split($9,a,":"); port=a[n]; addr=substr($9,1,length($9)-length(port)-1)
      if (addr ~ /^127\./ || addr ~ /^\[?::1\]?$/) next; print "tcp:"port"\t"$1}' | sort -u)
  fi
  prev_ports=$(jq -c '.ports // null' <<<"$STATE")
  if [ "$hasports" = true ]; then
    st_ok "$(jq -nc --arg t "$ports_tsv" '{ports:($t|split("\n")|map(select(length>0)|split("\t")[0])|unique)}')"
  fi

  sshd_out=$(tmo 5 sshd -T 2>/dev/null)
  rootlogin=$(awk '$1=="permitrootlogin"{print $2; exit}' <<<"$sshd_out")
  pw=$(awk '$1=="passwordauthentication"{print $2; exit}' <<<"$sshd_out")
  who_n=$(who 2>/dev/null | wc -l | tr -d ' ')

  jq -nc --argjson inst "$inst" --argjson run "$run" --arg banned "$banned" \
    --arg fw "$fw" --argjson fwa "$fwactive" --arg who "$who_n" --arg rl "${rootlogin:-}" --arg pw "${pw:-}" \
    --arg tsv "$ports_tsv" --argjson hass "$hasports" --argjson prev "${prev_ports:-null}" '
    ($tsv|split("\n")|map(select(length>0)|split("\t")|{port:.[0], process:(.[1]//"")})) as $now |
    {ssh_failed_logins:null,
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
    sz=""; [ -n "$lp" ] && [ -f "$lp" ] && sz=$(fsize "$lp")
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
dbg "collecting ($OS_NAME)"
start_dstats
CPU=$(collect_cpu)
[ -n "${DSTATS_PID:-}" ] && wait "$DSTATS_PID" 2>/dev/null
MEM=$(collect_memory)
DISKS=$(collect_disks)
OSINFO=$(collect_os)
DOCKER=$(collect_docker)
SERVICES=$(collect_services | jq -s .)
PATHS=$(collect_paths | jq -s .)

NET=$(collect_network); REBOOT=$(collect_reboot); TOP=$(collect_top)
BOOT=$(boot_epoch); UPTIME=0; [ -n "$BOOT" ] && UPTIME=$((NOW - BOOT))
CERTS=''
if slow_due certs; then
  CERTS=$(collect_certs | jq -s . 2>/dev/null)
  st_ok "$(jq -nc --argjson n "$NOW" '{slow:{certs:$n}}')"
fi
CHECKS=$( { [ -n "$CERTS" ] && jq -c '.[]' <<<"$CERTS"; collect_checks; } | jq -s . )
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
  --argjson cpu "$CPU" --argjson docker "$DOCKER" '
  {server:{name:$name, hostname:$host}, os:$os, cpu:{model:$cpu.model, cores:$cpu.cores},
   docker:{installed:($docker.installed // null), version:($docker.version // null)}, cloud:null}')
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
  --argjson up "$(num "$UPTIME")" --argjson net "$NET" --argjson reboot "$REBOOT" --argjson top "$TOP" '
  ([ ($disks[]|select(.status=="nok")|"disk \(.path)"),
     (if $docker.status=="nok" then "docker" else empty end),
     ($services[]|select(.status=="nok")|"service \(.name)"),
     ($paths[]|select(.status=="nok")|"path \(.path)"),
     ($checks[]|select(.status=="nok")|"\(if .kind=="cert" then "cert" else "check" end) \(.name)") ]) as $bad |
  {schema_version:$schema, system_id:$system,
   status:(if ($bad|length)>0 then "nok" else "ok" end),
   message:(if ($bad|length)>0 then "not ok: \($bad|join(", "))" else "" end),
   agent_version:$agent, collected_at:$ts}
  + (if $incref then {system:$sys} else {} end)
  + {cpu:($cpu|del(.model)), memory:$mem.memory, swap:$mem.swap, disks:$disks, docker:$docker, services:$services,
     health:{uptime_seconds:$up, rebooted:$reboot, oom_kills:null, time_sync:{ntp_synced:null}, failed_units:null,
             pressure:{cpu_avg10:null, memory_avg10:null, io_avg10:null}, io:{util_percent:null},
             network:$net, top_processes:$top},
     paths:$paths, checks:$checks}
  + (if $security!=null then {security:$security} else {} end)') || { log "failed to build payload"; exit 1; }

if [ "$DRY_RUN" = 1 ]; then echo "$PAYLOAD" | jq .; exit 0; fi

BODY=$(mktemp "${TMPDIR:-/tmp}/infra-body.XXXXXX") || exit 1
printf '%s' "$PAYLOAD" > "$BODY"

attempt=0
while :; do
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
