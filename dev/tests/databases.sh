# shellcheck shell=bash disable=SC2034,SC2154
# Databases (U22): postgres_18 (builtin C.UTF-8 locale, socket + TCP auth, quote-needing names,
# setup-only restart on new DB, data kept on remove/undo/reboot, cut recovery, SIGKILL in initdb,
# undo in S3.3 with connected client) and redis (isolated instances, appendonly, auth, persistence).
builds=(dev-databases)

try=$state/try
farm=
u22_pg=0
u22_auth=0
u22_redis=0
u22_leaks=0
u22_restart=0
u22_undo=0
u22_add=0
u22_remove=0
u22_cuts=0
u22_initdb=0

pg_token=
redis_cache_token=
redis_sess_token=

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-db-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_db_config() { # PARTS_BLOOD (empty for baseline)
  local parts=$1
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PARTS=$parts awk '
    !do_ && /open_ports: / {
      if (ENVIRON["PARTS"] != "") {
        print $0 ", parts: [" ENVIRON["PARTS"] "]"
      } else {
        print $0
      }
      do_=1
      next
    }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_db() { write_db_config "$1" && apply "$try"; }

require_unit_active() { # UNIT
  local unit=$1 state
  state=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $state != active ]]; then
    echo "$unit is not active (ActiveState=${state:-missing})" >&2
    return 1
  fi
}

pg_starts_and_settings() {
  local out
  pg_token="pg-row-$((6 * 7))"
  out=$(remote_bash "$farm" "$pg_token" <<'SH'
farm=$1 token=$2

find_bin() {
  local prefix=$1 bin=$2 p
  for p in "$farm"/"$prefix"-*/bin/"$bin"; do
    if [[ -x $p ]]; then echo "$p"; return 0; fi
  done
  echo "missing $bin in $farm" >&2
  return 1
}

psql=$(find_bin postgresql_18 psql)

for unit in postgres-18.service postgres-18-setup.service; do
  st=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $st != active ]]; then
    echo "$unit is not active (ActiveState=${st:-missing})" >&2
    exit 1
  fi
  user=$(systemctl show -P User "$unit")
  slice=$(systemctl show -P Slice "$unit")
  [[ $user == agent ]] || { echo "$unit User=$user, expected agent" >&2; exit 1; }
  [[ $slice == agos.slice ]] || { echo "$unit Slice=$slice, expected agos.slice" >&2; exit 1; }
  if [[ $unit == postgres-18.service ]]; then
    cg=$(systemctl show -P ControlGroup "$unit")
    [[ $cg == /agos.slice/* ]] || { echo "$unit ControlGroup=$cg, expected /agos.slice/*" >&2; exit 1; }
  fi
done

ks=$(systemctl show -P KillSignal postgres-18.service)
km=$(systemctl show -P KillMode postgres-18.service)
to=$(systemctl show -P TimeoutStopUSec postgres-18.service)
[[ $ks == 2 ]] || { echo "postgres-18 KillSignal=$ks, expected 2 (SIGINT)" >&2; exit 1; }
[[ $km == mixed ]] || { echo "postgres-18 KillMode=$km, expected mixed" >&2; exit 1; }
[[ $to == 2min ]] || { echo "postgres-18 TimeoutStopUSec=$to, expected 2min" >&2; exit 1; }

# Must bind loopback only, never wildcard.
listeners=$(ss -Hltn 'sport = :5432')
if [[ -z $listeners ]]; then
  echo "nothing listens on TCP port 5432" >&2
  exit 1
fi
while read -r _ _ _ local_addr _; do
  case $local_addr in
    127.0.0.1:5432 | "[::1]:5432") ;;
    *) echo "postgres-18 listens on non-loopback address: $local_addr" >&2; exit 1 ;;
  esac
done <<<"$listeners"

pg_tcp() {
  local db=$1 user=$2 pwfile=$3 sql=$4 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$user" "$esc" >"$passfile"
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$user" -d "$db" -v ON_ERROR_STOP=1 -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  pwfile=/var/lib/postgres-18/passwords/$db
  if [[ ! -s $pwfile ]]; then
    echo "missing or empty password file $pwfile" >&2
    exit 1
  fi
  meta=$(stat -c '%a %U' "$pwfile")
  [[ $meta == "600 agent" ]] || { echo "$pwfile mode/owner is '$meta', expected '600 agent'" >&2; exit 1; }

  got=$(pg_tcp "$db" "$db" "$pwfile" "SELECT current_database() || ':' || current_user;")
  [[ $got == "$db:$db" ]] || { echo "unexpected identity for $db: $got" >&2; exit 1; }

  pg_tcp "$db" "$db" "$pwfile" "CREATE TABLE IF NOT EXISTS agos_t (v text PRIMARY KEY); INSERT INTO agos_t (v) VALUES ('$token-$db') ON CONFLICT (v) DO NOTHING;" >/dev/null
  read_back=$(pg_tcp "$db" "$db" "$pwfile" "SELECT v FROM agos_t WHERE v = '$token-$db';")
  [[ $read_back == "$token-$db" ]] || { echo "read back mismatch in $db: $read_back" >&2; exit 1; }
done

# Verify builtin C.UTF-8 locale provider on template0 and alpha.
loc=$(pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "SELECT datlocprovider::text || ':' || COALESCE(datlocale, '') FROM pg_database WHERE datname = 'template0';")
[[ $loc == "b:C.UTF-8" ]] || { echo "template0 locale is '$loc', expected 'b:C.UTF-8'" >&2; exit 1; }
loc_a=$(pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "SELECT datlocprovider::text || ':' || COALESCE(datlocale, '') FROM pg_database WHERE datname = 'alpha';")
[[ $loc_a == "b:C.UTF-8" ]] || { echo "alpha locale is '$loc_a', expected 'b:C.UTF-8'" >&2; exit 1; }

# Verify Unix socket exists and accepts local login as agent (superuser for SHOW parameters).
sockpath=$(sudo find /var/lib/postgres-18 /run -maxdepth 3 -name .s.PGSQL.5432 -print -quit 2>/dev/null || true)
if [[ -z $sockpath || ! -S $sockpath ]]; then
  echo "Unix socket .s.PGSQL.5432 missing under /var/lib/postgres-18 or /run" >&2
  exit 1
fi
sockdir=$(dirname "$sockpath")
sock_ok=$("$psql" -w -h "$sockdir" -p 5432 -d postgres -Atc "SELECT 1;")
[[ $sock_ok == "1" ]] || { echo "Unix socket login as agent failed" >&2; exit 1; }

datadir=$("$psql" -w -h "$sockdir" -p 5432 -d postgres -Atc "SHOW data_directory;")
echo "datadir=$datadir"
echo "sockdir=$sockdir"
echo agos-db-pg-start-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-pg-start-ok <<<"$out" || { echo "pg start check ended early" >&2; return 1; }
  u22_pg=1
}

pg_auth_refusals() {
  local out
  out=$(remote_bash "$farm" <<'SH'
farm=$1
psql=
for p in "$farm"/postgresql_18-*/bin/psql; do
  if [[ -x $p ]]; then psql=$p; break; fi
done
[[ -n $psql ]] || { echo "missing psql" >&2; exit 1; }

if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi

run_pw() {
  local db=$1 user=$2 pw=$3 passfile r=0
  passfile=$(mktemp)
  chmod 600 "$passfile"
  if [[ -n $pw ]]; then
    local esc=${pw//\\/\\\\}
    esc=${esc//:/\\:}
    printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$user" "$esc" >"$passfile"
  fi
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$user" -d "$db" -Atc "SELECT 1;" >"$passfile.out" 2>"$passfile.err" || r=$?
  cat "$passfile.err"
  rm -f "$passfile" "$passfile.out" "$passfile.err"
  return "$r"
}

# Opposite: right user and right password must succeed first.
right_alpha=$(cat /var/lib/postgres-18/passwords/alpha)
right_my=$(cat /var/lib/postgres-18/passwords/my-app)
run_pw alpha alpha "$right_alpha" >/dev/null || { echo "valid login for alpha failed" >&2; exit 1; }
run_pw my-app my-app "$right_my" >/dev/null || { echo "valid login for my-app failed" >&2; exit 1; }

# Wrong password must fail with auth failure, not connection error.
err_wrong=
if err_wrong=$(run_pw alpha alpha "definitely-wrong-password-123"); then
  echo "wrong password was accepted for alpha" >&2
  exit 1
fi
if ! grep -qiE 'password authentication failed|authentication failed' <<<"$err_wrong"; then
  echo "wrong password did not fail with auth error: $err_wrong" >&2
  exit 1
fi

# Empty / no password must fail (not trust auth).
if run_pw alpha alpha "" >/dev/null; then
  echo "login without password was accepted for alpha" >&2
  exit 1
fi

# Another valid user with its own valid password must be refused on the other database.
if run_pw alpha my-app "$right_my" >/dev/null; then
  echo "user my-app was allowed to connect to database alpha" >&2
  exit 1
fi
if run_pw my-app alpha "$right_alpha" >/dev/null; then
  echo "user alpha was allowed to connect to database my-app" >&2
  exit 1
fi

echo agos-db-pg-auth-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-pg-auth-ok <<<"$out" || { echo "pg auth check ended early" >&2; return 1; }
  u22_auth=1
}

redis_instances_and_auth() {
  local out
  redis_cache_token="rcache-$((6 * 7))"
  redis_sess_token="rsess-$((7 * 8))"
  out=$(remote_bash "$farm" "$redis_cache_token" "$redis_sess_token" <<'SH'
farm=$1 tok_c=$2 tok_s=$3

cli=
for p in "$farm"/redis-*/bin/redis-cli; do
  if [[ -x $p ]]; then cli=$p; break; fi
done
[[ -n $cli ]] || { echo "missing redis-cli" >&2; exit 1; }

for spec in "cache:6380" "sessions:6381"; do
  name=${spec%%:*}
  port=${spec##*:}
  unit=redis-$name.service
  st=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $st != active ]]; then
    echo "$unit is not active (ActiveState=${st:-missing})" >&2
    exit 1
  fi
  [[ $(systemctl show -P User "$unit") == agent ]] || { echo "$unit User is not agent" >&2; exit 1; }
  [[ $(systemctl show -P ControlGroup "$unit") == /agos.slice/* ]] || { echo "$unit ControlGroup is not in /agos.slice" >&2; exit 1; }

  listeners=$(ss -Hltn "sport = :$port")
  [[ -n $listeners ]] || { echo "nothing listens on TCP port $port for $unit" >&2; exit 1; }
  while read -r _ _ _ local_addr _; do
    case $local_addr in
      "127.0.0.1:$port" | "[::1]:$port") ;;
      *) echo "$unit listens on non-loopback address: $local_addr" >&2; exit 1 ;;
    esac
  done <<<"$listeners"

  pwfile=/var/lib/redis-$name/password
  if [[ ! -s $pwfile ]]; then
    echo "missing or empty password file $pwfile" >&2
    exit 1
  fi
  meta=$(stat -c '%a %U' "$pwfile")
  [[ $meta == "600 agent" ]] || { echo "$pwfile mode/owner is '$meta', expected '600 agent'" >&2; exit 1; }
  if [[ $(wc -l <"$pwfile") -gt 1 ]]; then
    echo "$pwfile has more than one line" >&2
    exit 1
  fi
done

pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
[[ $pw_c != "$pw_s" ]] || { echo "redis-cache and redis-sessions share the same password" >&2; exit 1; }

rcmd() {
  local port=$1 pw=$2 cmd=$3
  if [[ -n $pw ]]; then
    printf 'AUTH %s\n%s\n' "$pw" "$cmd" | "$cli" --raw -h 127.0.0.1 -p "$port" 2>&1
  else
    printf '%s\n' "$cmd" | "$cli" --raw -h 127.0.0.1 -p "$port" 2>&1
  fi
}

# Opposite: right password works and returns PONG.
[[ $(rcmd 6380 "$pw_c" PING | tail -n 1) == PONG ]] || { echo "redis-cache valid auth failed" >&2; exit 1; }
[[ $(rcmd 6381 "$pw_s" PING | tail -n 1) == PONG ]] || { echo "redis-sessions valid auth failed" >&2; exit 1; }

# Unauthenticated, wrong password, and cross-instance password must fail.
if ! rcmd 6380 "" PING | grep -q NOAUTH; then echo "redis-cache accepted unauthenticated PING" >&2; exit 1; fi
if ! rcmd 6380 "wrong-pw-123" PING | grep -q WRONGPASS; then echo "redis-cache accepted wrong password" >&2; exit 1; fi
if ! rcmd 6380 "$pw_s" PING | grep -q WRONGPASS; then echo "redis-cache accepted sessions password" >&2; exit 1; fi
if ! rcmd 6381 "$pw_c" PING | grep -q WRONGPASS; then echo "redis-sessions accepted cache password" >&2; exit 1; fi

# appendonly must be enabled and write AOF state in each instance folder.
aof_c=$(rcmd 6380 "$pw_c" "CONFIG GET appendonly" | tail -n 1)
aof_s=$(rcmd 6381 "$pw_s" "CONFIG GET appendonly" | tail -n 1)
[[ $aof_c == yes ]] || { echo "redis-cache appendonly=$aof_c, expected yes" >&2; exit 1; }
[[ $aof_s == yes ]] || { echo "redis-sessions appendonly=$aof_s, expected yes" >&2; exit 1; }

[[ $(rcmd 6380 "$pw_c" "SET agos_k $tok_c" | tail -n 1) == OK ]] || { echo "SET failed on redis-cache" >&2; exit 1; }
[[ $(rcmd 6381 "$pw_s" "SET agos_k $tok_s" | tail -n 1) == OK ]] || { echo "SET failed on redis-sessions" >&2; exit 1; }
[[ $(rcmd 6380 "$pw_c" "GET agos_k" | tail -n 1) == "$tok_c" ]] || { echo "GET mismatch on redis-cache" >&2; exit 1; }
[[ $(rcmd 6381 "$pw_s" "GET agos_k" | tail -n 1) == "$tok_s" ]] || { echo "GET mismatch on redis-sessions" >&2; exit 1; }

for name in cache sessions; do
  if [[ ! -d /var/lib/redis-$name/appendonlydir && ! -e /var/lib/redis-$name/appendonly.aof ]]; then
    echo "no AOF file or appendonlydir in /var/lib/redis-$name" >&2
    exit 1
  fi
done

echo agos-db-redis-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-redis-ok <<<"$out" || { echo "redis check ended early" >&2; return 1; }
  u22_redis=1
}

no_password_leaks() {
  local out
  out=$(remote_bash "$farm" <<'SH'
farm=$1
strace_bin=
for p in "$farm"/strace-*/bin/strace; do
  if [[ -x $p ]]; then strace_bin=$p; break; fi
done
[[ -n $strace_bin ]] || { echo "missing strace" >&2; exit 1; }

pw_files=(
  /var/lib/postgres-18/passwords/alpha
  /var/lib/postgres-18/passwords/my-app
  /var/lib/postgres-18/passwords/order
  /var/lib/redis-cache/password
  /var/lib/redis-sessions/password
)
for f in "${pw_files[@]}"; do
  if [[ ! -s $f ]]; then
    echo "missing password file $f" >&2
    exit 1
  fi
done

# Trace a full run of postgres-18-setup via a transient drop-in so argv and envp of every child are captured.
trace_dir=$(mktemp -d /tmp/agos-db-trace.XXXXXX)
chmod 700 "$trace_dir"
chown agent:users "$trace_dir"
trace=$trace_dir/setup.trace
dropin=/run/systemd/system/postgres-18-setup.service.d/99-agos-trace.conf
jlog=$trace_dir/journal.log
psfile=$trace_dir/ps.txt
cleanup() {
  sudo rm -f "$dropin"
  sudo rmdir /run/systemd/system/postgres-18-setup.service.d 2>/dev/null || true
  sudo systemctl daemon-reload 2>/dev/null || true
  rm -rf "$trace_dir"
}
trap cleanup EXIT

orig_exec=$(sed -n 's/^ExecStart=//p' /run/current-system/units/postgres-18-setup.service | tail -n 1)
if [[ -z $orig_exec ]]; then
  echo "postgres-18-setup.service has no ExecStart=" >&2
  exit 1
fi
sudo mkdir -p /run/systemd/system/postgres-18-setup.service.d
sudo tee "$dropin" >/dev/null <<EOF
[Service]
ExecStart=
ExecStart=$strace_bin -f -v -s 4096 -e trace=execve -o $trace $orig_exec
EOF
sudo systemctl daemon-reload
sudo systemctl restart postgres-18-setup.service

if [[ ! -s $trace ]]; then
  echo "strace produced no output for postgres-18-setup" >&2
  exit 1
fi
if ! grep -q 'psql' "$trace"; then
  echo "strace did not observe psql during postgres-18-setup" >&2
  exit 1
fi

sudo journalctl -b --no-pager >"$jlog"

check_absent() { # LABEL FILE
  local label=$1 file=$2 f pw rc
  for f in "${pw_files[@]}"; do
    pw=$(cat "$f")
    rc=0
    sudo grep -qF -- "$pw" "$file" || rc=$?
    case $rc in
      1) ;;
      0) echo "password from $f leaked into $label" >&2; exit 1 ;;
      *) echo "grep error $rc checking $label" >&2; exit 1 ;;
    esac
  done
}

check_absent "postgres-18-setup execve argv/envp" "$trace"
check_absent "journal" "$jlog"

# Also confirm PostgreSQL logged no ALTER ROLE statement.
rc=0
grep -qE 'statement:.*ALTER ROLE' "$jlog" || rc=$?
case $rc in
  1) ;;
  0) echo "journal contains logged ALTER ROLE statement" >&2; exit 1 ;;
  *) echo "grep error $rc checking ALTER ROLE in journal" >&2; exit 1 ;;
esac

# Check generated system files in the store (units, agos, etc).
for sub in units agos etc; do
  if [[ ! -d /run/current-system/$sub ]]; then continue; fi
  for f in "${pw_files[@]}"; do
    pw=$(cat "$f")
    rc=0
    sudo grep -rqF -- "$pw" "/run/current-system/$sub" || rc=$?
    case $rc in
      1) ;;
      0) echo "password from $f leaked into /run/current-system/$sub" >&2; exit 1 ;;
      *) echo "grep error $rc checking /run/current-system/$sub" >&2; exit 1 ;;
    esac
  done
done

# Check running process cmdlines and environs for postgres and redis.
for unit in postgres-18.service redis-cache.service redis-sessions.service; do
  pid=$(systemctl show -P MainPID "$unit")
  if [[ -z $pid || $pid == 0 ]]; then
    echo "$unit has no running MainPID" >&2
    exit 1
  fi
  for proc_file in "/proc/$pid/cmdline" "/proc/$pid/environ"; do
    for f in "${pw_files[@]}"; do
      pw=$(cat "$f")
      rc=0
      sudo grep -aqF -- "$pw" "$proc_file" || rc=$?
      case $rc in
        1) ;;
        0) echo "password from $f leaked into $unit $proc_file" >&2; exit 1 ;;
        *) echo "grep error $rc checking $unit $proc_file" >&2; exit 1 ;;
      esac
    done
  done
done

# Check ps output across all processes.
ps -eo args >"$psfile"
check_absent "ps args" "$psfile"

echo agos-db-noleak-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-noleak-ok <<<"$out" || { echo "leak check ended early" >&2; return 1; }
  u22_leaks=1
}

data_survives_restart() {
  halt || return
  up "$(<"$state/vm")" || return
  local out
  out=$(remote_bash "$farm" "$pg_token" "$redis_cache_token" "$redis_sess_token" <<'SH'
farm=$1 pg_tok=$2 tok_c=$3 tok_s=$4

for unit in postgres-18.service postgres-18-setup.service redis-cache.service redis-sessions.service; do
  st=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $st != active ]]; then
    echo "$unit is not active after restart (ActiveState=${st:-missing})" >&2
    exit 1
  fi
done

psql= cli=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done
for p in "$farm"/redis-*/bin/redis-cli; do if [[ -x $p ]]; then cli=$p; break; fi; done
[[ -n $psql && -n $cli ]] || { echo "missing psql or redis-cli" >&2; exit 1; }

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  got=$(pg_tcp "$db" "SELECT v FROM agos_t WHERE v = '$pg_tok-$db';")
  [[ $got == "$pg_tok-$db" ]] || { echo "row lost in $db after restart: '$got'" >&2; exit 1; }
done

pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
got_c=$(printf 'AUTH %s\nGET agos_k\n' "$pw_c" | "$cli" --raw -h 127.0.0.1 -p 6380 | tail -n 1)
got_s=$(printf 'AUTH %s\nGET agos_k\n' "$pw_s" | "$cli" --raw -h 127.0.0.1 -p 6381 | tail -n 1)
[[ $got_c == "$tok_c" ]] || { echo "redis-cache key lost after restart: '$got_c'" >&2; exit 1; }
[[ $got_s == "$tok_s" ]] || { echo "redis-sessions key lost after restart: '$got_s'" >&2; exit 1; }

echo agos-db-restart-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-restart-ok <<<"$out" || { echo "restart check ended early" >&2; return 1; }
  u22_restart=1
}

undo_with_client_and_keeps_data() {
  local out
  # First start a background TCP client holding an open transaction/sleep on postgres-18.
  out=$(remote_bash "$farm" <<'SH'
farm=$1
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi
psql=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done
[[ -n $psql ]] || { echo "missing psql" >&2; exit 1; }

pw=$(cat /var/lib/postgres-18/passwords/alpha)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp /tmp/agos-db-client.XXXXXX)
chmod 600 "$passfile"
printf '127.0.0.1:5432:alpha:alpha:%s\n' "$esc" >"$passfile"

rm -f /tmp/agos-db-client.pid /tmp/agos-db-client.rc
nohup bash -c 'PGPASSFILE="$1" "$2" -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -v ON_ERROR_STOP=1 -Atc "BEGIN; SELECT pg_sleep(60);" >/dev/null 2>&1; echo $? >/tmp/agos-db-client.rc; rm -f "$1"' _ "$passfile" "$psql" </dev/null >/dev/null 2>&1 &
echo $! >/tmp/agos-db-client.pid

for ((i = 0; i < 50; i++)); do
  seen=$(PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc "SELECT count(*) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(60)%';")
  if [[ $seen -ge 1 ]]; then
    echo agos-db-client-connected
    exit 0
  fi
  sleep 0.1
done
echo "background psql client did not appear in pg_stat_activity" >&2
exit 1
SH
) || { echo "$out"; return 1; }
  grep -qx agos-db-client-connected <<<"$out" || { echo "client setup ended early" >&2; return 1; }

  # S3.3: undo must finish in 1 s even with the client connected.
  undo_within 1 || return

  out=$(remote_bash <<'SH'
for unit in postgres-18.service postgres-18-setup.service redis-cache.service redis-sessions.service; do
  st=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $st == active ]]; then
    echo "$unit is still active after undo" >&2
    exit 1
  fi
done
# Data folders must remain after undo.
for dir in /var/lib/postgres-18 /var/lib/redis-cache /var/lib/redis-sessions; do
  if [[ ! -d $dir ]]; then
    echo "$dir disappeared on undo" >&2
    exit 1
  fi
done
# Background client must have been terminated, not left hanging for 60 s.
if [[ -s /tmp/agos-db-client.pid ]]; then
  cpid=$(cat /tmp/agos-db-client.pid)
  for ((i = 0; i < 50; i++)); do
    if ! kill -0 "$cpid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    echo "background psql client was still alive 5 s after undo" >&2
    exit 1
  fi
fi
rc=$(cat /tmp/agos-db-client.rc 2>/dev/null || echo missing)
rm -f /tmp/agos-db-client.pid /tmp/agos-db-client.rc
if [[ $rc == 0 || $rc == missing ]]; then
  echo "expected terminated psql client to exit nonzero, got $rc" >&2
  exit 1
fi
echo agos-db-undo-stopped-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-undo-stopped-ok <<<"$out" || return 1

  # Re-apply Gen 2 and confirm all data returned.
  apply "$try" || return
  out=$(remote_bash "$farm" "$pg_token" "$redis_cache_token" "$redis_sess_token" <<'SH'
farm=$1 pg_tok=$2 tok_c=$3 tok_s=$4
psql= cli=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done
for p in "$farm"/redis-*/bin/redis-cli; do if [[ -x $p ]]; then cli=$p; break; fi; done

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  got=$(pg_tcp "$db" "SELECT v FROM agos_t WHERE v = '$pg_tok-$db';")
  [[ $got == "$pg_tok-$db" ]] || { echo "data missing in $db after re-apply: '$got'" >&2; exit 1; }
done
pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
[[ $(printf 'AUTH %s\nGET agos_k\n' "$pw_c" | "$cli" --raw -h 127.0.0.1 -p 6380 | tail -n 1) == "$tok_c" ]] || { echo "redis-cache data missing after re-apply" >&2; exit 1; }
[[ $(printf 'AUTH %s\nGET agos_k\n' "$pw_s" | "$cli" --raw -h 127.0.0.1 -p 6381 | tail -n 1) == "$tok_s" ]] || { echo "redis-sessions data missing after re-apply" >&2; exit 1; }
echo agos-db-undo-back-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-undo-back-ok <<<"$out" || return 1
  u22_undo=1
}

pg_add_db_keeps_pid() {
  local before_pid before_start out
  before_pid=$(in_vm 'systemctl show -P MainPID postgres-18.service' </dev/null) || return
  before_start=$(in_vm 'systemctl show -P ExecMainStartTimestampMonotonic postgres-18.service' </dev/null) || return
  if [[ -z $before_pid || $before_pid == 0 ]]; then
    echo "postgres-18.service is not running before adding extra-db (MainPID=${before_pid:-empty})" >&2
    return 1
  fi

  apply_db 'postgres_18(["alpha", "my-app", "order", "extra-db"]), redis("cache", 6380), redis("sessions", 6381)' || return

  out=$(remote_bash "$farm" "$before_pid" "$before_start" "$pg_token" <<'SH'
farm=$1 before_pid=$2 before_start=$3 pg_tok=$4
now_pid=$(systemctl show -P MainPID postgres-18.service)
now_start=$(systemctl show -P ExecMainStartTimestampMonotonic postgres-18.service)
[[ $now_pid == "$before_pid" ]] || { echo "postgres-18 restarted: MainPID $before_pid -> $now_pid" >&2; exit 1; }
[[ $now_start == "$before_start" ]] || { echo "postgres-18 restarted: start $before_start -> $now_start" >&2; exit 1; }

psql=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done

pwfile=/var/lib/postgres-18/passwords/extra-db
[[ -s $pwfile ]] || { echo "missing password file $pwfile" >&2; exit 1; }
[[ $(stat -c '%a %U' "$pwfile") == "600 agent" ]] || { echo "$pwfile wrong mode/owner" >&2; exit 1; }

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

[[ $(pg_tcp extra-db "SELECT current_database();") == extra-db ]] || { echo "cannot log in to extra-db" >&2; exit 1; }
[[ $(pg_tcp alpha "SELECT v FROM agos_t WHERE v = '$pg_tok-alpha';") == "$pg_tok-alpha" ]] || { echo "alpha row lost after adding extra-db" >&2; exit 1; }
echo agos-db-add-pid-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-add-pid-ok <<<"$out" || return 1
  u22_add=1
}

pg_remove_db_keeps_data() {
  apply_db 'postgres_18(["alpha", "my-app", "extra-db"]), redis("cache", 6380), redis("sessions", 6381)' || return
  local out
  out=$(remote_bash "$farm" "$pg_token" <<'SH'
farm=$1 pg_tok=$2
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi
psql=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done
pwfile=/var/lib/postgres-18/passwords/order
[[ -s $pwfile ]] || { echo "password file for removed db 'order' was deleted" >&2; exit 1; }

pw=$(cat "$pwfile")
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp)
chmod 600 "$passfile"
printf '127.0.0.1:5432:order:order:%s\n' "$esc" >"$passfile"
got=$(PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U order -d order -Atc "SELECT v FROM agos_t WHERE v = '$pg_tok-order';")
rm -f "$passfile"
[[ $got == "$pg_tok-order" ]] || { echo "removed db 'order' lost its row: '$got'" >&2; exit 1; }
echo agos-db-remove-keep-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-remove-keep-ok <<<"$out" || return 1
  u22_remove=1
}

pg_setup_repairs_cuts() {
  local out
  out=$(remote_bash "$farm" <<'SH'
farm=$1
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi
psql=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

sockpath=$(sudo find /var/lib/postgres-18 /run -maxdepth 3 -name .s.PGSQL.5432 -print -quit 2>/dev/null || true)
if [[ -z $sockpath || ! -S $sockpath ]]; then
  echo "Unix socket .s.PGSQL.5432 missing under /var/lib/postgres-18 or /run" >&2
  exit 1
fi
sockdir=$(dirname "$sockpath")

# 1. Cut between password file rename and ALTER ROLE: role password in PG is stale relative to file.
before_hash=$(sha256sum /var/lib/postgres-18/passwords/alpha | cut -d' ' -f1)
"$psql" -w -h "$sockdir" -p 5432 -d postgres -v ON_ERROR_STOP=1 -Atc "ALTER ROLE \"alpha\" WITH PASSWORD 'stale-cut-password-456';" >/dev/null
if pg_tcp alpha "SELECT 1;" >/dev/null 2>&1; then
  echo "alpha login with old file should fail after setting stale PG password" >&2
  exit 1
fi

# 2. Cut after CREATE ROLE and before CREATE DATABASE, plus a leftover temp password file.
"$psql" -w -h "$sockdir" -p 5432 -d postgres -v ON_ERROR_STOP=1 -Atc "DROP DATABASE IF EXISTS \"extra-db\";" >/dev/null
printf 'partial-temp\n' >/var/lib/postgres-18/passwords/.extra-db.tmp
chmod 600 /var/lib/postgres-18/passwords/.extra-db.tmp

sudo systemctl restart postgres-18-setup.service

after_hash=$(sha256sum /var/lib/postgres-18/passwords/alpha | cut -d' ' -f1)
[[ $before_hash == "$after_hash" ]] || { echo "postgres-18-setup overwrote existing alpha password file" >&2; exit 1; }
[[ $(pg_tcp alpha "SELECT 1;") == 1 ]] || { echo "postgres-18-setup failed to repair stale alpha password" >&2; exit 1; }
[[ $(pg_tcp extra-db "SELECT current_database();") == extra-db ]] || { echo "postgres-18-setup failed to recreate missing extra-db database" >&2; exit 1; }
rm -f /var/lib/postgres-18/passwords/.extra-db.tmp

echo agos-db-cuts-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-cuts-ok <<<"$out" || return 1
  u22_cuts=1
}

pg_sigkill_initdb() {
  local out
  out=$(remote_bash "$farm" <<'SH'
farm=$1
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi
psql=
for p in "$farm"/postgresql_18-*/bin/psql; do if [[ -x $p ]]; then psql=$p; break; fi; done

sockpath=$(sudo find /var/lib/postgres-18 /run -maxdepth 3 -name .s.PGSQL.5432 -print -quit 2>/dev/null || true)
if [[ -z $sockpath || ! -S $sockpath ]]; then
  echo "Unix socket .s.PGSQL.5432 missing under /var/lib/postgres-18 or /run" >&2
  exit 1
fi
sockdir=$(dirname "$sockpath")
datadir=$("$psql" -w -h "$sockdir" -p 5432 -d postgres -Atc "SHOW data_directory;")

case $datadir in
  /var/lib/postgres-18/*) ;;
  *) echo "unexpected postgres data_directory: '$datadir'" >&2; exit 1 ;;
esac

sudo systemctl stop postgres-18-setup.service postgres-18.service
sudo rm -rf -- "$datadir" "$datadir.tmp"
sudo -u agent mkdir -p "$datadir.tmp"
sudo -u agent sh -c 'printf bogus >"$1/partial"' _ "$datadir.tmp"

# Race SIGKILL against initdb using a fast /proc scanner (avoids slow pgrep fork loops).
killed=0
for attempt in 1 2 3; do
  sudo systemctl start --no-block postgres-18.service
  if sudo python3 -c '
import os, signal, sys, time
deadline = time.monotonic() + 5.0
while time.monotonic() < deadline:
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        try:
            comm = open(f"/proc/{pid}/comm").read().strip()
            raw = open(f"/proc/{pid}/cmdline", "rb").read()
            argv0 = raw.split(b"\0", 1)[0].decode(errors="ignore")
        except OSError:
            continue
        base = os.path.basename(argv0)
        if comm in ("initdb", ".initdb-wrapped") or base in ("initdb", ".initdb-wrapped"):
            # Brief delay so initdb is mid-flight, then SIGKILL before atomic rename.
            time.sleep(0.05)
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            print(f"killed initdb pid={pid} comm={comm}")
            sys.exit(0)
    time.sleep(0.002)
sys.exit(1)
'; then
    killed=1
    break
  fi
  sudo systemctl stop postgres-18.service 2>/dev/null || true
  sudo rm -rf -- "$datadir"
done
if ((killed == 0)); then
  echo "did not catch initdb running to send SIGKILL" >&2
  exit 1
fi

# Wait for postgres-18 to recover (automatically via Restart=always or cleanly on start).
recovered=0
for ((i = 0; i < 100; i++)); do
  if [[ $(systemctl show -P ActiveState postgres-18.service) == active ]]; then
    recovered=1
    break
  fi
  sleep 0.1
done
if ((recovered == 0)); then
  sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
  sudo systemctl start postgres-18.service
fi
sudo systemctl start postgres-18-setup.service

[[ $(systemctl show -P ActiveState postgres-18.service) == active ]] || { echo "postgres-18 did not recover after SIGKILL in initdb" >&2; exit 1; }
[[ $(systemctl show -P ActiveState postgres-18-setup.service) == active ]] || { echo "postgres-18-setup failed after initdb recovery" >&2; exit 1; }
pg_ver=$(cat "$datadir/PG_VERSION")
[[ $pg_ver == 18* ]] || { echo "unexpected PG_VERSION after recovery: '$pg_ver'" >&2; exit 1; }

pw=$(cat /var/lib/postgres-18/passwords/alpha)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp)
chmod 600 "$passfile"
printf '127.0.0.1:5432:alpha:alpha:%s\n' "$esc" >"$passfile"
ok=$(PGPASSFILE="$passfile" "$psql" -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc "SELECT 1;")
rm -f "$passfile"
[[ $ok == 1 ]] || { echo "alpha TCP login failed after initdb recovery" >&2; exit 1; }
sudo rm -rf -- "$datadir.tmp"

echo agos-db-initdb-kill-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-initdb-kill-ok <<<"$out" || return 1
  u22_initdb=1
}

expect_u22() {
  local missing=()
  ((u22_pg)) || missing+=(pg_start)
  ((u22_auth)) || missing+=(pg_auth)
  ((u22_redis)) || missing+=(redis)
  ((u22_leaks)) || missing+=(no_leaks)
  ((u22_restart)) || missing+=(restart)
  ((u22_undo)) || missing+=(undo)
  ((u22_add)) || missing+=(add_db)
  ((u22_remove)) || missing+=(remove_db)
  ((u22_cuts)) || missing+=(setup_cuts)
  ((u22_initdb)) || missing+=(initdb_kill)
  if ((${#missing[@]} > 0)); then
    echo "incomplete U22 coverage, failed steps: ${missing[*]}"
    return 1
  fi
}

tests() {
  farm=${built[0]}
  know "${built[@]}" || { echo "FAIL -     register dev-databases in VM store"; failed=1; return; }
  # Gen 1: clean baseline so undo from Gen 2 removes both postgres-18 and redis cleanly.
  apply_db "" || { echo "FAIL -     apply baseline config"; failed=1; return; }
  # Gen 2: postgres-18 with normal, hyphenated and SQL-keyword databases + two isolated Redis servers.
  apply_db 'postgres_18(["alpha", "my-app", "order"]), redis("cache", 6380), redis("sessions", 6381)' || {
    echo "FAIL -     apply database config"
    failed=1
    return
  }

  expect - "postgres-18 starts with builtin C.UTF-8 locale, socket, TCP and unit settings" pg_starts_and_settings
  expect - "postgres-18 refuses wrong password and another user" pg_auth_refusals
  expect - "redis instances run isolated on 127.0.0.1 with appendonly and separate password files" redis_instances_and_auth
  expect - "no database password appears in the journal, store, unit files, ps, argv or env" no_password_leaks
  expect - "data survives a VM restart for postgres-18 and redis" data_survives_restart
  expect - "undo stops postgres-18 with a connected client in 1 s and keeps all data" undo_with_client_and_keeps_data
  expect - "adding a database starts only postgres-18-setup and keeps server PID" pg_add_db_keeps_pid
  expect - "removing a database keeps its data and password file" pg_remove_db_keeps_data
  expect - "setup repairs a stale role password, leftover temp file and missing database" pg_setup_repairs_cuts
  expect - "postgres-18 recovers after SIGKILL during initdb and ignores leftover temp dir" pg_sigkill_initdb
  expect U22 "database for a project is ready with a user and a password file" expect_u22
}
