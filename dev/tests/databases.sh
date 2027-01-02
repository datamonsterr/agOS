# shellcheck shell=bash disable=SC2034,SC2154
# Databases (U22): postgres_18 (builtin C.UTF-8 locale, socket + TCP auth, connection URLs, CREATEDB,
# quote-needing names, setup-only restart on new DB, data kept on remove/undo/reboot, cut recovery,
# .psqlrc immunity, restart with connected client, damaged data safety, SIGKILL in initdb, undo in
# S3.3 with connected client) and redis (isolated instances, appendonly, auth, URLs, persistence).
builds=(dev-databases)

try=$state/try
farm=
u22_pg=0
u22_auth=0
u22_redis=0
u22_restart=0
u22_undo=0
u22_add=0
u22_remove=0
u22_ownership=0
u22_pw_valid=0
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

pg_starts_and_settings() {
  local out
  pg_token="pg-row-$((6 * 7))"
  out=$(remote_bash "$pg_token" <<'SH'
token=$1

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

# Ready for an agent in a login shell via PATH over the Unix socket (no password in argv).
login_user=$(bash -lc 'psql -X -w -q -d alpha -Atc "SET ROLE alpha; SELECT current_user;"')
[[ $login_user == alpha ]] || { echo "login shell socket psql returned '$login_user', expected alpha" >&2; exit 1; }

pg_tcp() {
  local db=$1 user=$2 pwfile=$3 sql=$4 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$user" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$user" -d "$db" -v ON_ERROR_STOP=1 -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  pwfile=/var/lib/postgres-18/passwords/$db
  urlfile=/var/lib/postgres-18/urls/$db
  if [[ ! -s $pwfile ]]; then
    echo "missing or empty password file $pwfile" >&2
    exit 1
  fi
  meta=$(stat -c '%a %U' "$pwfile")
  [[ $meta == "600 agent" ]] || { echo "$pwfile mode/owner is '$meta', expected '600 agent'" >&2; exit 1; }
  if [[ ! -s $urlfile ]]; then
    echo "missing or empty url file $urlfile" >&2
    exit 1
  fi
  umeta=$(stat -c '%a %U' "$urlfile")
  [[ $umeta == "600 agent" ]] || { echo "$urlfile mode/owner is '$umeta', expected '600 agent'" >&2; exit 1; }
  pw=$(cat "$pwfile")
  [[ $(cat "$urlfile") == "postgresql://$db:$pw@127.0.0.1:5432/$db" ]] || {
    echo "unexpected URL content in $urlfile" >&2
    exit 1
  }

  got=$(pg_tcp "$db" "$db" "$pwfile" "SELECT current_database() || ':' || current_user;")
  [[ $got == "$db:$db" ]] || { echo "unexpected identity for $db: $got" >&2; exit 1; }

  pg_tcp "$db" "$db" "$pwfile" "CREATE TABLE IF NOT EXISTS agos_t (v text PRIMARY KEY); INSERT INTO agos_t (v) VALUES ('$token-$db') ON CONFLICT (v) DO NOTHING;" >/dev/null
  read_back=$(pg_tcp "$db" "$db" "$pwfile" "SELECT v FROM agos_t WHERE v = '$token-$db';")
  [[ $read_back == "$token-$db" ]] || { echo "read back mismatch in $db: $read_back" >&2; exit 1; }
done

# Database user must have CREATEDB (e.g. for Django/Rails/Prisma test databases).
pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "CREATE DATABASE test_alpha;" >/dev/null
pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "DROP DATABASE test_alpha;" >/dev/null

# Verify builtin C.UTF-8 locale provider on template0 and alpha.
loc=$(pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "SELECT datlocprovider::text || ':' || COALESCE(datlocale, '') FROM pg_database WHERE datname = 'template0';")
[[ $loc == "b:C.UTF-8" ]] || { echo "template0 locale is '$loc', expected 'b:C.UTF-8'" >&2; exit 1; }
loc_a=$(pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha "SELECT datlocprovider::text || ':' || COALESCE(datlocale, '') FROM pg_database WHERE datname = 'alpha';")
[[ $loc_a == "b:C.UTF-8" ]] || { echo "alpha locale is '$loc_a', expected 'b:C.UTF-8'" >&2; exit 1; }

# Verify default Unix socket in /run/postgresql (mode 0700 owned by agent) works without -h.
[[ $(stat -c '%a %U' /run/postgresql) == "700 agent" ]] || {
  echo "/run/postgresql mode/owner is '$(stat -c '%a %U' /run/postgresql)', expected '700 agent'" >&2
  exit 1
}
[[ -S /run/postgresql/.s.PGSQL.5432 ]] || { echo "Unix socket /run/postgresql/.s.PGSQL.5432 missing" >&2; exit 1; }
sock_ok=$(psql -w -d postgres -Atc "SELECT 1;")
[[ $sock_ok == "1" ]] || { echo "Unix socket login as agent failed" >&2; exit 1; }

datadir=$(psql -w -d postgres -Atc "SHOW data_directory;")
[[ $datadir == /var/lib/postgres-18/data ]] || { echo "data_directory is '$datadir', expected /var/lib/postgres-18/data" >&2; exit 1; }
echo agos-db-pg-start-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-pg-start-ok <<<"$out" || { echo "pg start check ended early" >&2; return 1; }
  u22_pg=1
}

pg_auth_refusals() {
  local out
  out=$(remote_bash <<'SH'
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
  PGPASSFILE="$passfile" psql -w -h 127.0.0.1 -p 5432 -U "$user" -d "$db" -Atc "SELECT 1;" >"$passfile.out" 2>"$passfile.err" || r=$?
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

# Unix socket directory is 0700 owned by agent: another OS user cannot reach it as agent or as a matching role.
err_peer=
if err_peer=$(sudo -u nobody psql -w -d postgres -U agent -Atc "SELECT 1;" 2>&1); then
  echo "nobody was allowed to log in as agent over the Unix socket" >&2
  exit 1
fi
if ! grep -qiE 'Permission denied|Peer authentication failed' <<<"$err_peer"; then
  echo "nobody->agent socket login gave unexpected error: $err_peer" >&2
  exit 1
fi
err_match=
if err_match=$(sudo -u nobody psql -w -d nobody -U nobody -Atc "SELECT 1;" 2>&1); then
  echo "nobody was allowed passwordless socket login to matching project database 'nobody'" >&2
  exit 1
fi
if ! grep -qiE 'Permission denied|Peer authentication failed' <<<"$err_match"; then
  echo "nobody->nobody socket login gave unexpected error: $err_match" >&2
  exit 1
fi
# agent's own passwordless socket login still works.
[[ $(psql -X -w -d postgres -Atc "SELECT 1;") == 1 ]] || { echo "agent socket login failed" >&2; exit 1; }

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
  out=$(remote_bash "$redis_cache_token" "$redis_sess_token" <<'SH'
tok_c=$1 tok_s=$2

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
  urlfile=/var/lib/redis-$name/url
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
  if [[ ! -s $urlfile ]]; then
    echo "missing or empty url file $urlfile" >&2
    exit 1
  fi
  umeta=$(stat -c '%a %U' "$urlfile")
  [[ $umeta == "600 agent" ]] || { echo "$urlfile mode/owner is '$umeta', expected '600 agent'" >&2; exit 1; }
  pw_val=$(cat "$pwfile")
  [[ $(cat "$urlfile") == "redis://:$pw_val@127.0.0.1:$port/0" ]] || {
    echo "unexpected URL content in $urlfile" >&2
    exit 1
  }
done

# Ready for an agent in a login shell via PATH and REDISCLI_AUTH (never a password argument).
# shellcheck disable=SC2016
[[ $(bash -lc 'REDISCLI_AUTH=$(cat /var/lib/redis-cache/password) redis-cli --raw -h 127.0.0.1 -p 6380 ping') == PONG ]] || {
  echo "login shell redis-cli via REDISCLI_AUTH failed for cache" >&2
  exit 1
}
# shellcheck disable=SC2016
[[ $(bash -lc 'REDISCLI_AUTH=$(cat /var/lib/redis-sessions/password) redis-cli --raw -h 127.0.0.1 -p 6381 ping') == PONG ]] || {
  echo "login shell redis-cli via REDISCLI_AUTH failed for sessions" >&2
  exit 1
}

pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
[[ $pw_c != "$pw_s" ]] || { echo "redis-cache and redis-sessions share the same password" >&2; exit 1; }

rcmd() {
  local port=$1 pw=$2 cmd=$3
  if [[ -n $pw ]]; then
    printf 'AUTH %s\n%s\n' "$pw" "$cmd" | redis-cli --raw -h 127.0.0.1 -p "$port" 2>&1
  else
    printf '%s\n' "$cmd" | redis-cli --raw -h 127.0.0.1 -p "$port" 2>&1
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

# Abrupt kill (SIGKILL) after SET + WAITAOF on ONE authenticated connection must keep the durable write.
mapfile -t wait_lines < <(
  printf 'AUTH %s\nSET agos_aof_k durable-%s\nWAITAOF 1 0 5000\n' "$pw_c" "$tok_c" |
    redis-cli --raw -h 127.0.0.1 -p 6380 2>&1
)
[[ ${#wait_lines[@]} == 4 && ${wait_lines[0]} == OK && ${wait_lines[1]} == OK && ${wait_lines[2]} -ge 1 ]] || {
  echo "single-connection SET+WAITAOF failed: ${wait_lines[*]}" >&2
  exit 1
}
rpid=$(systemctl show -P MainPID redis-cache.service)
[[ -n $rpid && $rpid != 0 ]] || { echo "redis-cache has no MainPID" >&2; exit 1; }
sudo kill -9 "$rpid"
for ((i = 0; i < 100; i++)); do
  new_rpid=$(systemctl show -P MainPID redis-cache.service)
  if [[ $(systemctl show -P ActiveState redis-cache.service) == active && -n $new_rpid && $new_rpid != 0 && $new_rpid != "$rpid" ]]; then
    break
  fi
  sleep 0.1
done
[[ $(systemctl show -P ActiveState redis-cache.service) == active ]] || { echo "redis-cache did not restart after SIGKILL" >&2; exit 1; }
[[ $(rcmd 6380 "$pw_c" "GET agos_aof_k" | tail -n 1) == "durable-$tok_c" ]] || { echo "redis-cache lost WAITAOF key after SIGKILL" >&2; exit 1; }

echo agos-db-redis-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-redis-ok <<<"$out" || { echo "redis check ended early" >&2; return 1; }
  u22_redis=1
}

data_survives_restart() {
  halt || return
  up "$(<"$state/vm")" || return
  local out
  out=$(remote_bash "$pg_token" "$redis_cache_token" "$redis_sess_token" <<'SH'
pg_tok=$1 tok_c=$2 tok_s=$3

for unit in postgres-18.service postgres-18-setup.service redis-cache.service redis-sessions.service; do
  st=$(systemctl show -P ActiveState "$unit" 2>/dev/null || true)
  if [[ $st != active ]]; then
    echo "$unit is not active after restart (ActiveState=${st:-missing})" >&2
    exit 1
  fi
done

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  got=$(pg_tcp "$db" "SELECT v FROM agos_t WHERE v = '$pg_tok-$db';")
  [[ $got == "$pg_tok-$db" ]] || { echo "row lost in $db after restart: '$got'" >&2; exit 1; }
done

pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
got_c=$(printf 'AUTH %s\nGET agos_k\n' "$pw_c" | redis-cli --raw -h 127.0.0.1 -p 6380 | tail -n 1)
got_s=$(printf 'AUTH %s\nGET agos_k\n' "$pw_s" | redis-cli --raw -h 127.0.0.1 -p 6381 | tail -n 1)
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
  out=$(remote_bash <<'SH'
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi

pw=$(cat /var/lib/postgres-18/passwords/alpha)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp /tmp/agos-db-client.XXXXXX)
chmod 600 "$passfile"
printf '127.0.0.1:5432:alpha:alpha:%s\n' "$esc" >"$passfile"

app="agos-undo-sleeper-$$"
# Negative control: without a sleeper, the check must report 0 active matching backends.
idle_seen=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc \
  "SELECT count(*) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND application_name = '$app' AND state = 'active' AND query LIKE 'BEGIN; SELECT pg_sleep(%';")
[[ $idle_seen == 0 ]] || { echo "negative control failed: sleeper query matched idle cluster ($idle_seen)" >&2; exit 1; }

rm -f /tmp/agos-db-client.pid /tmp/agos-db-client.rc
nohup bash -c 'PGAPPNAME="$2" PGPASSFILE="$1" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -v ON_ERROR_STOP=1 -Atc "BEGIN; SELECT pg_sleep(60);" >/dev/null 2>&1; echo $? >/tmp/agos-db-client.rc; rm -f "$1"' _ "$passfile" "$app" </dev/null >/dev/null 2>&1 &
cpid=$!
echo "$cpid" >/tmp/agos-db-client.pid

for ((i = 0; i < 50; i++)); do
  seen=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc \
    "SELECT count(*) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND application_name = '$app' AND state = 'active' AND query LIKE 'BEGIN; SELECT pg_sleep(%';")
  if [[ $seen -ge 1 ]]; then
    kill -0 "$cpid" 2>/dev/null || { echo "sleeper process exited before undo" >&2; exit 1; }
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
  out=$(remote_bash "$pg_token" "$redis_cache_token" "$redis_sess_token" <<'SH'
pg_tok=$1 tok_c=$2 tok_s=$3

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

for db in alpha my-app order; do
  got=$(pg_tcp "$db" "SELECT v FROM agos_t WHERE v = '$pg_tok-$db';")
  [[ $got == "$pg_tok-$db" ]] || { echo "data missing in $db after re-apply: '$got'" >&2; exit 1; }
done
pw_c=$(cat /var/lib/redis-cache/password)
pw_s=$(cat /var/lib/redis-sessions/password)
[[ $(printf 'AUTH %s\nGET agos_k\n' "$pw_c" | redis-cli --raw -h 127.0.0.1 -p 6380 | tail -n 1) == "$tok_c" ]] || { echo "redis-cache data missing after re-apply" >&2; exit 1; }
[[ $(printf 'AUTH %s\nGET agos_k\n' "$pw_s" | redis-cli --raw -h 127.0.0.1 -p 6381 | tail -n 1) == "$tok_s" ]] || { echo "redis-sessions data missing after re-apply" >&2; exit 1; }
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

  apply_db 'postgres_18(["alpha", "my-app", "order", "nobody", "extra-db"]), redis("cache", 6380), redis("sessions", 6381)' || return

  out=$(remote_bash "$before_pid" "$before_start" "$pg_token" <<'SH'
before_pid=$1 before_start=$2 pg_tok=$3
now_pid=$(systemctl show -P MainPID postgres-18.service)
now_start=$(systemctl show -P ExecMainStartTimestampMonotonic postgres-18.service)
[[ $now_pid == "$before_pid" ]] || { echo "postgres-18 restarted: MainPID $before_pid -> $now_pid" >&2; exit 1; }
[[ $now_start == "$before_start" ]] || { echo "postgres-18 restarted: start $before_start -> $now_start" >&2; exit 1; }

for f in /var/lib/postgres-18/passwords/extra-db /var/lib/postgres-18/urls/extra-db; do
  [[ -s $f ]] || { echo "missing file $f" >&2; exit 1; }
  [[ $(stat -c '%a %U' "$f") == "600 agent" ]] || { echo "$f wrong mode/owner" >&2; exit 1; }
done

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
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
  local order_hash_before out
  order_hash_before=$(in_vm 'sha256sum /var/lib/postgres-18/passwords/order | cut -d" " -f1' </dev/null) || return
  apply_db 'postgres_18(["alpha", "my-app", "nobody", "extra-db"]), redis("cache", 6380), redis("sessions", 6381)' || return
  out=$(remote_bash "$pg_token" <<'SH'
pg_tok=$1
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi
for f in /var/lib/postgres-18/passwords/order /var/lib/postgres-18/urls/order; do
  [[ -s $f ]] || { echo "file for removed db 'order' was deleted: $f" >&2; exit 1; }
done

pw=$(cat /var/lib/postgres-18/passwords/order)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp)
chmod 600 "$passfile"
printf '127.0.0.1:5432:order:order:%s\n' "$esc" >"$passfile"
got=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U order -d order -Atc "SELECT v FROM agos_t WHERE v = '$pg_tok-order';")
rm -f "$passfile"
[[ $got == "$pg_tok-order" ]] || { echo "removed db 'order' lost its row: '$got'" >&2; exit 1; }
echo agos-db-remove-keep-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-remove-keep-ok <<<"$out" || return 1

  # Re-add 'order' and verify its row, password file and ownership stay intact.
  apply_db 'postgres_18(["alpha", "my-app", "order", "nobody", "extra-db"]), redis("cache", 6380), redis("sessions", 6381)' || return
  out=$(remote_bash "$pg_token" "$order_hash_before" <<'SH'
pg_tok=$1 order_hash_before=$2
order_hash_after=$(sha256sum /var/lib/postgres-18/passwords/order | cut -d' ' -f1)
[[ $order_hash_before == "$order_hash_after" ]] || { echo "re-adding 'order' changed its password file" >&2; exit 1; }
[[ $(psql -X -w -d postgres -Atc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'order';") == order ]] || {
  echo "re-added 'order' has wrong owner" >&2
  exit 1
}
pw=$(cat /var/lib/postgres-18/passwords/order)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp)
chmod 600 "$passfile"
printf '127.0.0.1:5432:order:order:%s\n' "$esc" >"$passfile"
got=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U order -d order -Atc "SELECT v FROM agos_t WHERE v = '$pg_tok-order';")
rm -f "$passfile"
[[ $got == "$pg_tok-order" ]] || { echo "re-added 'order' lost its row: '$got'" >&2; exit 1; }
echo agos-db-readd-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-readd-ok <<<"$out" || return 1
  u22_remove=1
}

pg_ownership_and_provenance() {
  local out
  out=$(remote_bash <<'SH'
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi

pg_tcp() {
  local db=$1 user=$2 pwfile=$3 sql=$4 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$user" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$user" -d "$db" -v ON_ERROR_STOP=1 -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

cleanup_own() {
  psql -X -w -d postgres -c 'DROP DATABASE IF EXISTS "conflict_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP ROLE IF EXISTS "conflict_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP DATABASE IF EXISTS "rogue_role";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP ROLE IF EXISTS "rogue_role";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP DATABASE IF EXISTS "cut_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP ROLE IF EXISTS "cut_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP DATABASE IF EXISTS "par_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP ROLE IF EXISTS "par_db";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP DATABASE IF EXISTS "dirtest";' >/dev/null 2>&1 || true
  psql -X -w -d postgres -c 'DROP ROLE IF EXISTS "dirtest";' >/dev/null 2>&1 || true
  rm -rf /var/lib/postgres-18/urls/dirtest /var/lib/postgres-18/passwords/dirtest
  rm -f /var/lib/postgres-18/passwords/conflict_db /var/lib/postgres-18/urls/conflict_db \
    /var/lib/postgres-18/passwords/rogue_role /var/lib/postgres-18/urls/rogue_role \
    /var/lib/postgres-18/passwords/cut_db /var/lib/postgres-18/urls/cut_db /var/lib/postgres-18/urls/.cut_db.creating \
    /var/lib/postgres-18/passwords/par_db /var/lib/postgres-18/urls/par_db /var/lib/postgres-18/urls/.par_db.creating
}
trap cleanup_own EXIT

# 1. alpha creates conflict_db before conflict_db is declared: setup must refuse and leave DB/grants/data intact.
pg_tcp alpha alpha /var/lib/postgres-18/passwords/alpha 'CREATE DATABASE "conflict_db";' >/dev/null
pg_tcp conflict_db alpha /var/lib/postgres-18/passwords/alpha 'CREATE TABLE keep_t (v text); INSERT INTO keep_t VALUES ('\''stay'\'');' >/dev/null
err_own=
if err_own=$(bash /etc/agos/postgres-setup conflict_db 2>&1); then
  echo "postgres-setup succeeded for database owned by alpha" >&2
  exit 1
fi
grep -qi 'owned by' <<<"$err_own" || { echo "unexpected error for wrong owner: $err_own" >&2; exit 1; }
[[ ! -e /var/lib/postgres-18/passwords/conflict_db && ! -e /var/lib/postgres-18/urls/conflict_db ]] || {
  echo "postgres-setup created files despite ownership conflict" >&2
  exit 1
}
[[ -z $(psql -X -w -d postgres -Atc "SELECT 1 FROM pg_roles WHERE rolname = 'conflict_db';") ]] || {
  echo "postgres-setup created role conflict_db despite ownership conflict" >&2
  exit 1
}
[[ $(psql -X -w -d postgres -Atc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'conflict_db';") == alpha ]] || {
  echo "conflict_db owner changed" >&2
  exit 1
}
[[ $(pg_tcp conflict_db alpha /var/lib/postgres-18/passwords/alpha 'SELECT v FROM keep_t;') == stay ]] || {
  echo "conflict_db data or alpha access lost on refusal" >&2
  exit 1
}

# 2. Pre-existing unrelated role with no managed password file: setup must refuse without mutating role or creating DB.
psql -X -w -d postgres -v ON_ERROR_STOP=1 -c 'CREATE ROLE "rogue_role" NOLOGIN NOCREATEDB;' >/dev/null
err_role=
if err_role=$(bash /etc/agos/postgres-setup rogue_role 2>&1); then
  echo "postgres-setup succeeded for pre-existing unrelated role rogue_role" >&2
  exit 1
fi
grep -qi 'password file' <<<"$err_role" || { echo "unexpected error for unrelated role: $err_role" >&2; exit 1; }
[[ ! -e /var/lib/postgres-18/passwords/rogue_role && ! -e /var/lib/postgres-18/urls/rogue_role ]] || {
  echo "postgres-setup created files for unrelated role" >&2
  exit 1
}
[[ -z $(psql -X -w -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname = 'rogue_role';") ]] || {
  echo "postgres-setup created database for unrelated role" >&2
  exit 1
}
role_flags=$(psql -X -w -d postgres -Atc "SELECT rolcanlogin::text || ':' || rolcreatedb::text || ':' || (rolpassword IS NULL)::text FROM pg_authid WHERE rolname = 'rogue_role';")
[[ $role_flags == "false:false:true" ]] || { echo "unrelated role rogue_role was mutated: $role_flags" >&2; exit 1; }

# 3. Interrupted managed setup (password file + role exist, database missing) still repairs cleanly.
psql -X -w -d postgres -v ON_ERROR_STOP=1 -c 'DROP DATABASE IF EXISTS "extra-db";' >/dev/null
bash /etc/agos/postgres-setup extra-db
privs=$(psql -X -w -d postgres -Atc "SELECT has_database_privilege('extra-db', 'extra-db', 'CONNECT')::text || ':' || has_database_privilege('public', 'extra-db', 'CONNECT')::text;")
[[ $privs == "true:false" ]] || { echo "unexpected extra-db privileges after repair: $privs" >&2; exit 1; }

# 4. Cut between CREATE DATABASE ALLOW_CONNECTIONS false and REVOKE: another role cannot connect, retry repairs.
(umask 077; od -An -tx1 -N24 /dev/urandom | tr -d ' \n' >/var/lib/postgres-18/passwords/cut_db; printf '\n' >>/var/lib/postgres-18/passwords/cut_db)
chmod 600 /var/lib/postgres-18/passwords/cut_db
: >/var/lib/postgres-18/urls/.cut_db.creating
chmod 600 /var/lib/postgres-18/urls/.cut_db.creating
psql -X -w -d postgres -v ON_ERROR_STOP=1 -c 'CREATE ROLE "cut_db" WITH LOGIN CREATEDB;' -c 'CREATE DATABASE "cut_db" OWNER "cut_db" ALLOW_CONNECTIONS false;' >/dev/null
if pg_tcp cut_db alpha /var/lib/postgres-18/passwords/alpha 'SELECT 1;' >/dev/null 2>&1; then
  echo "alpha connected to cut_db while ALLOW_CONNECTIONS was false" >&2
  exit 1
fi
bash /etc/agos/postgres-setup cut_db
[[ ! -e /var/lib/postgres-18/urls/.cut_db.creating ]] || { echo "pending marker .cut_db.creating not cleared" >&2; exit 1; }
[[ $(pg_tcp cut_db cut_db /var/lib/postgres-18/passwords/cut_db 'SELECT current_database();') == cut_db ]] || {
  echo "cut_db login failed after cut recovery" >&2
  exit 1
}
if pg_tcp cut_db alpha /var/lib/postgres-18/passwords/alpha 'SELECT 1;' >/dev/null 2>&1; then
  echo "alpha connected to cut_db after recovery (PUBLIC not revoked)" >&2
  exit 1
fi

# 5. Simultaneous parallel postgres-setup invocations serialize via flock and both succeed cleanly.
bash /etc/agos/postgres-setup par_db &
p1=$!
bash /etc/agos/postgres-setup par_db &
p2=$!
wait "$p1"
wait "$p2"
[[ $(pg_tcp par_db par_db /var/lib/postgres-18/passwords/par_db 'SELECT current_database();') == par_db ]] || {
  echo "par_db login failed after parallel setup" >&2
  exit 1
}

# 6. A directory at urls/dirtest must be preserved and refused (never swallow a temp file via mv).
mkdir -p /var/lib/postgres-18/urls/dirtest
printf 'keep-dir\n' >/var/lib/postgres-18/urls/dirtest/keep
if bash /etc/agos/postgres-setup dirtest >/dev/null 2>&1; then
  echo "postgres-setup succeeded despite urls/dirtest being a directory" >&2
  exit 1
fi
[[ -d /var/lib/postgres-18/urls/dirtest && -f /var/lib/postgres-18/urls/dirtest/keep ]] || {
  echo "urls/dirtest directory or its contents were damaged" >&2
  exit 1
}
[[ ! -e /var/lib/postgres-18/urls/dirtest/.dirtest.tmp ]] || {
  echo "write_atomic swallowed .dirtest.tmp into urls/dirtest directory" >&2
  exit 1
}

echo agos-db-ownership-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-ownership-ok <<<"$out" || return 1
  u22_ownership=1
}

password_files_strictly_validated() {
  local out
  out=$(remote_bash <<'SH'
# Save originals and always restore cleanly on exit.
save_dir=$(mktemp -d /tmp/agos-pw-save.XXXXXX)
chmod 700 "$save_dir"
cp -p /var/lib/redis-cache/password "$save_dir/redis-pw"
cp -p /var/lib/postgres-18/passwords/alpha "$save_dir/pg-pw"

restore_pw() {
  sudo chown agent:users /var/lib/redis-cache/password 2>/dev/null || true
  cp -p "$save_dir/redis-pw" /var/lib/redis-cache/password 2>/dev/null || true
  chmod 600 /var/lib/redis-cache/password 2>/dev/null || true
  sudo chown agent:users /var/lib/postgres-18/passwords/alpha 2>/dev/null || true
  cp -p "$save_dir/pg-pw" /var/lib/postgres-18/passwords/alpha 2>/dev/null || true
  chmod 600 /var/lib/postgres-18/passwords/alpha 2>/dev/null || true
  rm -rf "$save_dir"
  sudo systemctl start redis-cache.service >/dev/null 2>&1 || true
  sudo systemctl start postgres-18-setup.service >/dev/null 2>&1 || true
}
trap restore_pw EXIT

check_bad_pw() { # KIND PWFILE URLFILE CANARY_FILE CMD...
  local kind=$1 pwfile=$2 urlfile=$3 canary_file=$4
  shift 4
  local url_before pw_before err rc=0
  url_before=$(sha256sum "$urlfile" | cut -d' ' -f1)
  pw_before=$(sudo sha256sum "$pwfile" | cut -d' ' -f1)
  err=$("$@" 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "$kind unexpectedly accepted $pwfile" >&2
    return 1
  fi
  # Check for leaks BEFORE any other diagnostic and never echo raw stderr.
  if [[ -n $canary_file ]] && grep -qF -f "$canary_file" <<<"$err"; then
    echo "$kind leaked content of $pwfile into error output!" >&2
    return 1
  fi
  if ! grep -qF -- "$pwfile" <<<"$err"; then
    echo "$kind refusal did not name $pwfile" >&2
    return 1
  fi
  [[ $(sha256sum "$urlfile" | cut -d' ' -f1) == "$url_before" ]] || {
    echo "$kind rewrote $urlfile on refusal" >&2
    return 1
  }
  [[ $(sudo sha256sum "$pwfile" | cut -d' ' -f1) == "$pw_before" ]] || {
    echo "$kind mutated/rotated $pwfile on refusal" >&2
    return 1
  }
}

# Self-test check_bad_pw failure path: synthetic leaky stderr without filename must fail without echoing canary.
rpw=/var/lib/redis-cache/password
rurl=/var/lib/redis-cache/url
printf 'synthetic-secret-canary-777\n' >"$save_dir/c_syn"
syn_out=''
if syn_out=$(check_bad_pw "synthetic" "$rpw" "$rurl" "$save_dir/c_syn" bash -c 'echo synthetic-secret-canary-777 >&2; exit 1' 2>&1); then
  echo "check_bad_pw unexpectedly passed on synthetic leaky stderr" >&2
  exit 1
fi
if grep -qF -f "$save_dir/c_syn" <<<"$syn_out"; then
  echo "check_bad_pw leaked synthetic canary into its own failure output" >&2
  exit 1
fi

# --- Redis password file cases ---
sudo systemctl stop redis-cache.service

printf 'canary-redis-multiword-111 secondword\n' >"$rpw"
chmod 600 "$rpw"
printf 'canary-redis-multiword-111\n' >"$save_dir/c1"
check_bad_pw "redis malformed" "$rpw" "$rurl" "$save_dir/c1" bash /etc/agos/redis cache 6380

: >"$rpw"
chmod 600 "$rpw"
check_bad_pw "redis empty" "$rpw" "$rurl" "" bash /etc/agos/redis cache 6380

printf '%s\ncanary-redis-line2-222\n' "$(cat "$save_dir/redis-pw")" >"$rpw"
chmod 600 "$rpw"
cat "$save_dir/redis-pw" >"$save_dir/c2"
printf 'canary-redis-line2-222\n' >>"$save_dir/c2"
check_bad_pw "redis multiline" "$rpw" "$rurl" "$save_dir/c2" bash /etc/agos/redis cache 6380

printf '%s' "$(cat "$save_dir/redis-pw")" >"$rpw"
chmod 600 "$rpw"
check_bad_pw "redis no-newline" "$rpw" "$rurl" "$save_dir/redis-pw" bash /etc/agos/redis cache 6380

cp -p "$save_dir/redis-pw" "$rpw"
chmod 644 "$rpw"
check_bad_pw "redis 0644" "$rpw" "$rurl" "$save_dir/redis-pw" bash /etc/agos/redis cache 6380

cp -p "$save_dir/redis-pw" "$rpw"
chmod 600 "$rpw"
sudo chown root:root "$rpw"
check_bad_pw "redis wrong-owner" "$rpw" "$rurl" "$save_dir/redis-pw" bash /etc/agos/redis cache 6380
sudo chown agent:users "$rpw"

cp -p "$save_dir/redis-pw" "$rpw"
chmod 600 "$rpw"
sudo systemctl start redis-cache.service

# --- PostgreSQL password file cases ---
ppw=/var/lib/postgres-18/passwords/alpha
purl=/var/lib/postgres-18/urls/alpha

printf 'canary-pg-multiword-333 secondword\n' >"$ppw"
chmod 600 "$ppw"
printf 'canary-pg-multiword-333\n' >"$save_dir/c3"
check_bad_pw "postgres malformed" "$ppw" "$purl" "$save_dir/c3" bash /etc/agos/postgres-setup alpha

: >"$ppw"
chmod 600 "$ppw"
check_bad_pw "postgres empty" "$ppw" "$purl" "" bash /etc/agos/postgres-setup alpha

printf '%s\ncanary-pg-line2-444\n' "$(cat "$save_dir/pg-pw")" >"$ppw"
chmod 600 "$ppw"
cat "$save_dir/pg-pw" >"$save_dir/c4"
printf 'canary-pg-line2-444\n' >>"$save_dir/c4"
check_bad_pw "postgres multiline" "$ppw" "$purl" "$save_dir/c4" bash /etc/agos/postgres-setup alpha

printf '%s' "$(cat "$save_dir/pg-pw")" >"$ppw"
chmod 600 "$ppw"
check_bad_pw "postgres no-newline" "$ppw" "$purl" "$save_dir/pg-pw" bash /etc/agos/postgres-setup alpha

cp -p "$save_dir/pg-pw" "$ppw"
chmod 644 "$ppw"
check_bad_pw "postgres 0644" "$ppw" "$purl" "$save_dir/pg-pw" bash /etc/agos/postgres-setup alpha

cp -p "$save_dir/pg-pw" "$ppw"
chmod 600 "$ppw"
sudo chown root:root "$ppw"
check_bad_pw "postgres wrong-owner" "$ppw" "$purl" "$save_dir/pg-pw" bash /etc/agos/postgres-setup alpha
sudo chown agent:users "$ppw"

cp -p "$save_dir/pg-pw" "$ppw"
chmod 600 "$ppw"
bash /etc/agos/postgres-setup alpha

echo agos-db-pw-valid-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-pw-valid-ok <<<"$out" || return 1
  u22_pw_valid=1
}

pg_setup_repairs_cuts_and_restart() {
  local out
  out=$(remote_bash "$farm" "$pg_token" <<'SH'
farm=$1 pg_tok=$2
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi

strace_bin=
for p in "$farm"/strace-*/bin/strace; do
  if [[ -x $p ]]; then strace_bin=$p; break; fi
done
[[ -n $strace_bin ]] || { echo "missing strace" >&2; exit 1; }

trace_dir=$(mktemp -d /tmp/agos-db-trace.XXXXXX)
chmod 700 "$trace_dir"
chown agent:users "$trace_dir"
trace=$trace_dir/setup.trace
dropin=/run/systemd/system/postgres-18-setup.service.d/99-agos-trace.conf
jlog=$trace_dir/journal.log
psfile=$trace_dir/ps.txt
had_psqlrc=0
[[ ! -e ~/.psqlrc ]] || had_psqlrc=1
cleanup() {
  if ((had_psqlrc == 0)); then rm -f ~/.psqlrc; fi
  psql -X -w -d postgres -c "ALTER SYSTEM RESET ALL;" -c "SELECT pg_reload_conf();" >/dev/null 2>&1 || true
  sudo rm -f "$dropin"
  sudo rmdir /run/systemd/system/postgres-18-setup.service.d 2>/dev/null || true
  sudo systemctl daemon-reload 2>/dev/null || true
  rm -rf "$trace_dir" /tmp/agos-db-restart-client.pid /tmp/agos-db-restart-client.rc
}
trap cleanup EXIT

pg_tcp() {
  local db=$1 pwfile=/var/lib/postgres-18/passwords/$1 sql=$2 pw esc passfile r=0
  pw=$(cat "$pwfile")
  esc=${pw//\\/\\\\}
  esc=${esc//:/\\:}
  passfile=$(mktemp)
  chmod 600 "$passfile"
  printf '127.0.0.1:5432:%s:%s:%s\n' "$db" "$db" "$esc" >"$passfile"
  PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U "$db" -d "$db" -Atc "$sql" || r=$?
  rm -f "$passfile"
  return "$r"
}

# 1. Cut between password file rename and ALTER ROLE: role has no password yet in PG (PASSWORD NULL, no secret in argv).
before_hash=$(sha256sum /var/lib/postgres-18/passwords/alpha | cut -d' ' -f1)
psql -X -w -d postgres -v ON_ERROR_STOP=1 -Atc 'ALTER ROLE "alpha" WITH PASSWORD NULL;' >/dev/null
if pg_tcp alpha "SELECT 1;" >/dev/null 2>&1; then
  echo "alpha login with old file should fail after clearing PG password" >&2
  exit 1
fi

# 2. Fresh creation of extra-db (drop DB, role, password and url files) + leftover temp file + ~/.psqlrc.
psql -X -w -d postgres -v ON_ERROR_STOP=1 -Atc "DROP DATABASE IF EXISTS \"extra-db\";" >/dev/null
psql -X -w -d postgres -v ON_ERROR_STOP=1 -Atc "DROP ROLE IF EXISTS \"extra-db\";" >/dev/null
rm -f /var/lib/postgres-18/passwords/extra-db /var/lib/postgres-18/urls/extra-db
printf 'partial-temp\n' >/var/lib/postgres-18/passwords/.extra-db.tmp
chmod 600 /var/lib/postgres-18/passwords/.extra-db.tmp
printf '\\timing on\n' >~/.psqlrc

# Trace this full creation + repair run so first-run argv/envp of every child are checked for leaks.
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

rm -f ~/.psqlrc
sudo rm -f "$dropin"
sudo rmdir /run/systemd/system/postgres-18-setup.service.d 2>/dev/null || true
sudo systemctl daemon-reload

after_hash=$(sha256sum /var/lib/postgres-18/passwords/alpha | cut -d' ' -f1)
[[ $before_hash == "$after_hash" ]] || { echo "postgres-18-setup overwrote existing alpha password file" >&2; exit 1; }
[[ $(pg_tcp alpha "SELECT 1;") == 1 ]] || { echo "postgres-18-setup failed to repair stale alpha password" >&2; exit 1; }
[[ $(pg_tcp extra-db "SELECT current_database();") == extra-db ]] || { echo "postgres-18-setup failed to create fresh extra-db" >&2; exit 1; }
rm -f /var/lib/postgres-18/passwords/.extra-db.tmp

# 2b. Test both PostgreSQL statement duration sampling and transaction sampling separately.
psql -X -w -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM SET log_min_duration_sample = 0;" \
  -c "ALTER SYSTEM SET log_statement_sample_rate = 1;" \
  -c "SELECT pg_reload_conf();" >/dev/null
sudo systemctl restart postgres-18-setup.service
psql -X -w -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM RESET log_min_duration_sample;" \
  -c "ALTER SYSTEM RESET log_statement_sample_rate;" \
  -c "SELECT pg_reload_conf();" >/dev/null

psql -X -w -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM SET log_transaction_sample_rate = 1;" \
  -c "SELECT pg_reload_conf();" >/dev/null
sudo systemctl restart postgres-18-setup.service
psql -X -w -d postgres -v ON_ERROR_STOP=1 \
  -c "ALTER SYSTEM RESET log_transaction_sample_rate;" \
  -c "SELECT pg_reload_conf();" >/dev/null

# Check no password leaks across first-run strace, journal, running /proc and ps.
if [[ ! -s $trace ]]; then
  echo "strace produced no output for postgres-18-setup" >&2
  exit 1
fi
if ! grep -q 'psql' "$trace"; then
  echo "strace did not observe psql during postgres-18-setup" >&2
  exit 1
fi

pw_files=(
  /var/lib/postgres-18/passwords/alpha
  /var/lib/postgres-18/passwords/my-app
  /var/lib/postgres-18/passwords/order
  /var/lib/postgres-18/passwords/nobody
  /var/lib/postgres-18/passwords/extra-db
  /var/lib/redis-cache/password
  /var/lib/redis-sessions/password
)
patfile=$trace_dir/patterns
: >"$patfile"
chmod 600 "$patfile"
for f in "${pw_files[@]}"; do
  [[ -s $f ]] || { echo "missing password file $f" >&2; exit 1; }
  cat "$f" >>"$patfile"
done

check_absent() { # LABEL FILE
  local label=$1 file=$2 rc=0
  grep -qF -f "$patfile" "$file" || rc=$?
  case $rc in
    1) ;;
    0) echo "a database password leaked into $label" >&2; exit 1 ;;
    *) echo "grep error $rc checking $label" >&2; exit 1 ;;
  esac
}

check_absent "postgres-18-setup execve argv/envp" "$trace"

for unit in postgres-18.service redis-cache.service redis-sessions.service; do
  pid=$(systemctl show -P MainPID "$unit")
  if [[ -z $pid || $pid == 0 ]]; then
    echo "$unit has no running MainPID" >&2
    exit 1
  fi
  for proc_file in "/proc/$pid/cmdline" "/proc/$pid/environ"; do
    rc=0
    sudo grep -aqF -f "$patfile" "$proc_file" || rc=$?
    case $rc in
      1) ;;
      0) echo "a database password leaked into $unit $proc_file" >&2; exit 1 ;;
      *) echo "grep error $rc checking $unit $proc_file" >&2; exit 1 ;;
    esac
  done
done

# 3. Restart with a connected client (using PGPASSFILE, never URL in argv) finishes within 5 s,
# and held-open shell clients expose no password in ps/cmdline.
pw=$(cat /var/lib/postgres-18/passwords/alpha)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$trace_dir/client.pgpass
: >"$passfile"
chmod 600 "$passfile"
printf '127.0.0.1:5432:alpha:alpha:%s\n' "$esc" >"$passfile"

app="agos-restart-sleeper-$$"
# Negative control: idle cluster must report 0 matching sleepers.
idle_seen=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc \
  "SELECT count(*) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND application_name = '$app' AND state = 'active' AND query LIKE 'BEGIN; SELECT pg_sleep(%';")
[[ $idle_seen == 0 ]] || { echo "negative control failed on restart sleeper check ($idle_seen)" >&2; exit 1; }

nohup bash -c 'PGAPPNAME="$2" PGPASSFILE="$1" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -v ON_ERROR_STOP=1 -Atc "BEGIN; SELECT pg_sleep(60);" >/dev/null 2>&1; echo $? >/tmp/agos-db-restart-client.rc' _ "$passfile" "$app" </dev/null >/dev/null 2>&1 &
cpid=$!
echo "$cpid" >/tmp/agos-db-restart-client.pid

# Also hold open a Redis client via REDISCLI_AUTH and check ps args while both clients are alive.
REDISCLI_AUTH=$(cat /var/lib/redis-cache/password) redis-cli -h 127.0.0.1 -p 6380 BLPOP agos_nonexistent 5 >/dev/null 2>&1 &
rcli_pid=$!

for ((i = 0; i < 50; i++)); do
  seen=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc \
    "SELECT count(*) FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND application_name = '$app' AND state = 'active' AND query LIKE 'BEGIN; SELECT pg_sleep(%';")
  if [[ $seen -ge 1 ]]; then break; fi
  sleep 0.1
done
[[ ${seen:-0} -ge 1 ]] || { echo "restart client did not appear in pg_stat_activity" >&2; exit 1; }
kill -0 "$cpid" 2>/dev/null || { echo "restart sleeper exited prematurely" >&2; exit 1; }

ps -eo args >"$psfile"
check_absent "ps args with live psql and redis-cli clients" "$psfile"
kill "$rcli_pid" 2>/dev/null || true
wait "$rcli_pid" 2>/dev/null || true

start_ms=$(date +%s%3N)
sudo systemctl restart postgres-18.service
for ((i = 0; i < 50; i++)); do
  if [[ $(systemctl show -P ActiveState postgres-18-setup.service) == active ]]; then break; fi
  sleep 0.1
done
elapsed_ms=$(($(date +%s%3N) - start_ms))
((elapsed_ms <= 5000)) || { echo "systemctl restart postgres-18.service took ${elapsed_ms} ms (limit 5000 ms)" >&2; exit 1; }

[[ $(systemctl show -P ActiveState postgres-18.service) == active ]] || { echo "postgres-18 not active after restart" >&2; exit 1; }
[[ $(systemctl show -P ActiveState postgres-18-setup.service) == active ]] || { echo "postgres-18-setup not active after postgres-18 restart" >&2; exit 1; }
got=$(pg_tcp alpha "SELECT v FROM agos_t WHERE v = '$pg_tok-alpha';")
[[ $got == "$pg_tok-alpha" ]] || { echo "alpha row lost after postgres-18 restart: '$got'" >&2; exit 1; }

# Take the final journal snapshot AFTER all client runs and sudo checks so any sudo command log is covered too.
sudo journalctl -b --no-pager >"$jlog"
check_absent "journal" "$jlog"

echo agos-db-cuts-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-db-cuts-ok <<<"$out" || return 1
  u22_cuts=1
}

pg_damaged_and_sigkill_initdb() {
  local out
  out=$(remote_bash <<'SH'
if [[ $(systemctl show -P ActiveState postgres-18.service 2>/dev/null || true) != active ]]; then
  echo "postgres-18.service is not active" >&2
  exit 1
fi

datadir=$(psql -w -d postgres -Atc "SHOW data_directory;")
[[ $datadir == /var/lib/postgres-18/data ]] || { echo "unexpected postgres data_directory: '$datadir'" >&2; exit 1; }

# 1. A damaged data folder is never deleted: empty PG_VERSION must fail without touching data.
sudo systemctl stop postgres-18-setup.service postgres-18.service
printf 'keep-this-file\n' >"$datadir/keep-me"
: >"$datadir/PG_VERSION"
if sudo systemctl start postgres-18.service 2>/dev/null; then
  echo "postgres-18 started despite empty PG_VERSION" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
if [[ ! -f $datadir/keep-me ]]; then
  echo "damaged data folder was deleted on start!" >&2
  exit 1
fi

# 2. Staged restore (data.new) and missing data with existing passwords must refuse bootstrap and never erase data.new.
saved_creds=$(mktemp -d /tmp/agos-db-creds.XXXXXX)
probe_dir=$(mktemp -d /tmp/agos-initdb-probe.XXXXXX)
mkdir -p "$probe_dir/bin"
chmod 755 "$probe_dir" "$probe_dir/bin"
pg_dropin=/run/systemd/system/postgres-18.service.d/99-agos-initdb-probe.conf
mount_unit='/run/systemd/system/var-lib-postgres\x2d18.mount'
cleanup_initdb() {
  chmod 700 /var/lib/postgres-18/passwords 2>/dev/null || true
  if [[ -L /var/lib/postgres-18/passwords ]]; then rm -f /var/lib/postgres-18/passwords; fi
  if [[ ! -d /var/lib/postgres-18/passwords && -d $saved_creds/passwords ]]; then
    mv "$saved_creds/passwords" /var/lib/postgres-18/passwords 2>/dev/null || true
  fi
  if [[ ! -d /var/lib/postgres-18/urls && -d $saved_creds/urls ]]; then
    mv "$saved_creds/urls" /var/lib/postgres-18/urls 2>/dev/null || true
  fi
  sudo rm -f "$mount_unit" "$pg_dropin"
  sudo rmdir /run/systemd/system/postgres-18.service.d 2>/dev/null || true
  sudo systemctl daemon-reload 2>/dev/null || true
  rm -rf "$saved_creds" "$probe_dir"
}
trap cleanup_initdb EXIT

sudo rm -rf /var/lib/postgres-18/data.new
mv "$datadir" /var/lib/postgres-18/data.new
printf 'staged-restore-marker\n' >/var/lib/postgres-18/data.new/staged-marker
if sudo systemctl start postgres-18.service 2>/dev/null; then
  echo "postgres-18 started with missing data while passwords exist" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
[[ ! -e $datadir ]] || { echo "postgres-18 created data despite existing passwords" >&2; exit 1; }
[[ -z $(find /var/lib/postgres-18 -maxdepth 1 -name '.initdb-*' -print -quit) ]] || { echo "postgres-18 created .initdb-* despite existing passwords" >&2; exit 1; }
[[ -f /var/lib/postgres-18/data.new/staged-marker ]] || { echo "staged restore data.new was deleted when passwords existed" >&2; exit 1; }

# 2b. Unreadable (mode 000) populated passwords directory must also refuse bootstrap with no new data or staging.
chmod 000 /var/lib/postgres-18/passwords
if sudo systemctl start postgres-18.service 2>/dev/null; then
  chmod 700 /var/lib/postgres-18/passwords
  echo "postgres-18 started despite unreadable mode 000 passwords directory" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
chmod 700 /var/lib/postgres-18/passwords
[[ ! -e $datadir ]] || { echo "postgres-18 created data despite mode 000 passwords" >&2; exit 1; }
[[ -z $(find /var/lib/postgres-18 -maxdepth 1 -name '.initdb-*' -print -quit) ]] || { echo "postgres-18 created .initdb-* despite mode 000 passwords" >&2; exit 1; }
[[ -f /var/lib/postgres-18/data.new/staged-marker ]] || { echo "staged restore marker lost on mode 000 passwords" >&2; exit 1; }

# 2c. Symlinked passwords (both populated target and dangling symlink) must refuse bootstrap.
mv /var/lib/postgres-18/passwords "$saved_creds/passwords"
mv /var/lib/postgres-18/urls "$saved_creds/urls"
ln -s "$saved_creds/passwords" /var/lib/postgres-18/passwords
if sudo systemctl start postgres-18.service 2>/dev/null; then
  echo "postgres-18 started despite symlinked passwords directory" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
[[ ! -e $datadir ]] || { echo "postgres-18 created data despite symlinked passwords" >&2; exit 1; }
[[ -z $(find /var/lib/postgres-18 -maxdepth 1 -name '.initdb-*' -print -quit) ]] || { echo "postgres-18 created .initdb-* despite symlinked passwords" >&2; exit 1; }
[[ -f /var/lib/postgres-18/data.new/staged-marker ]] || { echo "staged restore marker lost on symlinked passwords" >&2; exit 1; }
rm -f /var/lib/postgres-18/passwords

ln -s /var/lib/postgres-18/nonexistent-pw-target /var/lib/postgres-18/passwords
if sudo systemctl start postgres-18.service 2>/dev/null; then
  echo "postgres-18 started despite dangling passwords symlink" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
[[ ! -e $datadir ]] || { echo "postgres-18 created data despite dangling passwords symlink" >&2; exit 1; }
[[ -z $(find /var/lib/postgres-18 -maxdepth 1 -name '.initdb-*' -print -quit) ]] || { echo "postgres-18 created .initdb-* despite dangling passwords symlink" >&2; exit 1; }
[[ -f /var/lib/postgres-18/data.new/staged-marker ]] || { echo "staged restore marker lost on dangling passwords symlink" >&2; exit 1; }
rm -f /var/lib/postgres-18/passwords

# 3. Even on a pristine cluster (no passwords), an unrelated data.new folder is left untouched.
sudo systemctl start postgres-18.service
[[ -f /var/lib/postgres-18/data.new/staged-marker ]] || { echo "staged restore data.new was deleted during fresh initdb" >&2; exit 1; }

real_initdb=$(realpath "$(command -v initdb)")
[[ -x $real_initdb ]] || { echo "missing initdb on PATH" >&2; exit 1; }
cat >"$probe_dir/bin/initdb" <<WRAP
#!/usr/bin/env bash
set -euo pipefail
staging=''
args=("\$@")
for ((i = 0; i < \${#args[@]}; i++)); do
  if [[ \${args[i]} == -D && \$((i + 1)) -lt \${#args[@]} ]]; then
    staging=\${args[i + 1]}
    break
  fi
done
"$real_initdb" "\$@" &
child=\$!
printf '%s %s %s\n' "\${INVOCATION_ID:-}" "\$child" "\$staging" >"$probe_dir/info.tmp"
mv -f "$probe_dir/info.tmp" "$probe_dir/info"
rc=0
wait "\$child" || rc=\$?
printf '%s %s %s\n' "\${INVOCATION_ID:-}" "\$child" "\$rc" >"$probe_dir/status.tmp"
mv -f "$probe_dir/status.tmp" "$probe_dir/status"
exit "\$rc"
WRAP
chmod 755 "$probe_dir/bin/initdb"

kill_initdb_before_publish() { # DATADIR BASE TIMEOUT_S PREV_INV
  sudo python3 - "$1" "$2" "$3" "$probe_dir/info" "$probe_dir/status" "$4" <<'PY'
import os, signal, subprocess, sys, time
datadir, base, timeout_s, info_path, status_path, prev_inv = (
    sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
)

def unit_state():
    out = subprocess.check_output(
        ["systemctl", "show", "-p", "MainPID", "-p", "InvocationID", "postgres-18.service"],
        text=True,
    )
    # systemctl prints them in its own order.
    found = dict(line.split("=", 1) for line in out.splitlines())
    return int(found["MainPID"]), found["InvocationID"]

def is_descendant(pid, ancestor):
    cur = pid
    for _ in range(32):
        if cur == ancestor:
            return True
        if cur <= 1:
            return False
        try:
            with open(f"/proc/{cur}/status") as f:
                ppid = 0
                for line in f:
                    if line.startswith("PPid:"):
                        ppid = int(line.split()[1])
                        break
        except OSError:
            return False
        cur = ppid
    return False

deadline = time.monotonic() + timeout_s
while time.monotonic() < deadline:
    main_pid, inv = unit_state()
    if main_pid <= 0 or not inv or inv == prev_inv:
        time.sleep(0.005)
        continue
    if not os.path.exists(info_path):
        time.sleep(0.005)
        continue
    try:
        parts = open(info_path).read().strip().split(None, 2)
    except OSError:
        time.sleep(0.005)
        continue
    if len(parts) != 3:
        time.sleep(0.005)
        continue
    info_inv, child_s, staging = parts
    if info_inv != inv or not child_s.isdigit():
        time.sleep(0.005)
        continue
    child_pid = int(child_s)
    if not staging.startswith(os.path.join(base, ".initdb-")):
        time.sleep(0.005)
        continue
    try:
        cgroup = open(f"/proc/{child_pid}/cgroup").read()
        argv = open(f"/proc/{child_pid}/cmdline", "rb").read().split(b"\0")
    except OSError:
        time.sleep(0.005)
        continue
    if "/postgres-18.service" not in cgroup or not is_descendant(child_pid, main_pid):
        time.sleep(0.005)
        continue
    argv_s = [a.decode(errors="ignore") for a in argv if a]
    has_exact_d = any(
        argv_s[i] == "-D" and i + 1 < len(argv_s) and argv_s[i + 1] == staging
        for i in range(len(argv_s))
    )
    if not has_exact_d:
        time.sleep(0.005)
        continue
    time.sleep(0.05)
    try:
        os.kill(child_pid, signal.SIGKILL)
    except ProcessLookupError:
        sys.exit(4)
    # Wait for the wrapper to record the child's exact signal exit status (137 = 128 + SIGKILL).
    wait_end = time.monotonic() + 3.0
    got_rc = None
    while time.monotonic() < wait_end:
        if os.path.exists(status_path):
            try:
                sp = open(status_path).read().strip().split()
            except OSError:
                sp = []
            if len(sp) == 3 and sp[0] == inv and sp[1] == str(child_pid):
                got_rc = int(sp[2])
                break
        time.sleep(0.005)
    if got_rc != 137:
        sys.exit(5)
    if os.path.exists(datadir):
        sys.exit(2)
    if not os.path.isdir(staging):
        sys.exit(3)
    print(f"killed initdb pid={child_pid} inv={inv} staging={staging} rc={got_rc}")
    sys.exit(0)
# A crash of this script exits with 1.
sys.exit(10)
PY
}
finds_no_initdb() { # PREV_INV TIMEOUT_S
  local rc=0
  kill_initdb_before_publish "$datadir" /var/lib/postgres-18 "$2" "$1" || rc=$?
  ((rc == 10)) || { echo "the search for initdb ended with $rc, and not with 10" >&2; return 1; }
}

# Negative control A: when initdb has already finished and published data, the killer MUST fail.
done_inv=$(systemctl show -P InvocationID postgres-18.service)
if ! finds_no_initdb "$done_inv" 0.3; then
  echo "negative control A failed: kill_initdb_before_publish succeeded after initdb already finished" >&2
  exit 1
fi

sudo systemctl stop postgres-18.service
sudo rm -rf -- "$datadir" /var/lib/postgres-18/data.new

# Negative control B: an unrelated initdb targeting a different dir with a stale .initdb-* present must NOT be killed.
mkdir -p /var/lib/postgres-18/.initdb-unrelated-ctrl
stopped_inv=$(systemctl show -P InvocationID postgres-18.service)
"$real_initdb" -D "$probe_dir/unrelated-data" --locale-provider=builtin --locale=C.UTF-8 --encoding=UTF8 >"$probe_dir/unrel.log" 2>&1 &
unrel_pid=$!
if ! finds_no_initdb "$stopped_inv" 0.6; then
  echo "negative control B failed: killer matched an unrelated initdb process!" >&2
  exit 1
fi
if ! wait "$unrel_pid"; then
  echo "negative control B failed: unrelated initdb did not complete normally:" >&2
  cat "$probe_dir/unrel.log" >&2
  exit 1
fi
[[ -s $probe_dir/unrelated-data/PG_VERSION ]] || { echo "unrelated initdb did not finish cleanly" >&2; exit 1; }
rm -rf "$probe_dir/unrelated-data" /var/lib/postgres-18/.initdb-unrelated-ctrl

# 4. Absent backing mount blocks start via RequiresMountsFor= and creates nothing.
[[ $(systemctl show -P RequiresMountsFor postgres-18.service) == */var/lib/postgres-18* ]] || {
  echo "postgres-18.service missing RequiresMountsFor=/var/lib/postgres-18" >&2
  exit 1
}
[[ $(systemctl show -P RequiresMountsFor redis-cache.service) == */var/lib/redis-cache* ]] || {
  echo "redis-cache.service missing RequiresMountsFor=/var/lib/redis-cache" >&2
  exit 1
}
sudo tee "$mount_unit" >/dev/null <<'EOF'
# systemd makes the missing source of a bind mount itself. This option cannot be mounted.
[Mount]
What=tmpfs
Where=/var/lib/postgres-18
Type=tmpfs
Options=size=none
TimeoutSec=2
EOF
sudo systemctl daemon-reload
if sudo systemctl start "${mount_unit##*/}" 2>/dev/null; then
  echo "the mount of this test did not fail" >&2
  exit 1
fi
if sudo systemctl start postgres-18.service 2>/dev/null; then
  echo "postgres-18 started despite failed backing mount" >&2
  exit 1
fi
sudo systemctl stop postgres-18.service 2>/dev/null || true
sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
[[ ! -e $datadir ]] || { echo "postgres-18 created data despite missing backing mount" >&2; exit 1; }
sudo rm -f "$mount_unit"
sudo systemctl daemon-reload

# 5. Race SIGKILL against initdb on a pristine state dir, verify unit/invocation/exact staging/rc=137, then recovery.
orig_path=$(sed -n 's/^Environment="PATH=\(.*\)"$/\1/p' /run/current-system/units/postgres-18.service | head -n 1)
[[ -n $orig_path ]] || { echo "postgres-18.service has no Environment=\"PATH=...\"" >&2; exit 1; }
sudo mkdir -p /run/systemd/system/postgres-18.service.d
sudo tee "$pg_dropin" >/dev/null <<EOF
[Service]
Environment="PATH=$probe_dir/bin:$orig_path"
EOF
sudo systemctl daemon-reload

# A stop during initdb, such as an undo right after the apply, ends it. The server must not start afterwards.
sudo systemctl start --no-block postgres-18.service
for ((i = 0; i < 500; i++)); do [[ ! -s $probe_dir/info ]] || break; sleep 0.01; done
[[ -s $probe_dir/info && ! -e $probe_dir/status ]] || { echo "initdb did not run when the stop came" >&2; exit 1; }
if ! timeout 5 sudo systemctl stop postgres-18.service; then
  echo "a stop during initdb took more than 5 s" >&2
  exit 1
fi
[[ ! -e $datadir ]] || { echo "initdb went on after the stop" >&2; exit 1; }

killed=0
for attempt in 1 2 3 4 5; do
  rm -f "$probe_dir/info" "$probe_dir/status"
  prev_inv=$(systemctl show -P InvocationID postgres-18.service)
  sudo systemctl reset-failed postgres-18.service 2>/dev/null || true
  sudo systemctl start --no-block postgres-18.service
  if kill_initdb_before_publish "$datadir" /var/lib/postgres-18 5.0 "$prev_inv"; then
    killed=1
    break
  fi
  sudo systemctl stop postgres-18.service 2>/dev/null || true
  sudo rm -rf -- "$datadir" /var/lib/postgres-18/.initdb-*
done
sudo rm -f "$pg_dropin"
sudo rmdir /run/systemd/system/postgres-18.service.d 2>/dev/null || true
sudo systemctl daemon-reload
if ((killed == 0)); then
  echo "did not kill initdb before publication" >&2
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
mv "$saved_creds/passwords" /var/lib/postgres-18/passwords
mv "$saved_creds/urls" /var/lib/postgres-18/urls
sudo systemctl start postgres-18-setup.service

[[ $(systemctl show -P ActiveState postgres-18.service) == active ]] || { echo "postgres-18 did not recover after SIGKILL in initdb" >&2; exit 1; }
[[ $(systemctl show -P ActiveState postgres-18-setup.service) == active ]] || { echo "postgres-18-setup failed after initdb recovery" >&2; exit 1; }
pg_ver=$(cat "$datadir/PG_VERSION")
[[ $pg_ver == 18* ]] || { echo "unexpected PG_VERSION after recovery: '$pg_ver'" >&2; exit 1; }
[[ -z $(find /var/lib/postgres-18 -maxdepth 1 -name '.initdb-*' -print -quit) ]] || {
  echo "stale .initdb-* folder remained after recovery" >&2
  exit 1
}

pw=$(cat /var/lib/postgres-18/passwords/alpha)
esc=${pw//\\/\\\\}
esc=${esc//:/\\:}
passfile=$(mktemp)
chmod 600 "$passfile"
printf '127.0.0.1:5432:alpha:alpha:%s\n' "$esc" >"$passfile"
ok=$(PGPASSFILE="$passfile" psql -X -w -h 127.0.0.1 -p 5432 -U alpha -d alpha -Atc "SELECT 1;")
rm -f "$passfile"
[[ $ok == 1 ]] || { echo "alpha TCP login failed after initdb recovery" >&2; exit 1; }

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
  ((u22_restart)) || missing+=(restart)
  ((u22_undo)) || missing+=(undo)
  ((u22_add)) || missing+=(add_db)
  ((u22_remove)) || missing+=(remove_db)
  ((u22_ownership)) || missing+=(ownership)
  ((u22_pw_valid)) || missing+=(pw_validation)
  ((u22_cuts)) || missing+=(setup_cuts_leaks_restart)
  ((u22_initdb)) || missing+=(damaged_and_initdb_kill)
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
  apply_db 'postgres_18(["alpha", "my-app", "order", "nobody"]), redis("cache", 6380), redis("sessions", 6381)' || {
    echo "FAIL -     apply database config"
    failed=1
    return
  }

  expect - "postgres-18 starts with builtin C.UTF-8 locale, socket, URLs, CREATEDB and TCP auth" pg_starts_and_settings
  expect - "postgres-18 refuses wrong password, another user, and socket impersonation" pg_auth_refusals
  expect - "redis instances run isolated on 127.0.0.1 with appendonly, URLs and separate password files" redis_instances_and_auth
  expect - "data survives a VM restart for postgres-18 and redis" data_survives_restart
  expect - "undo stops postgres-18 with a connected client in 1 s and keeps all data" undo_with_client_and_keeps_data
  expect - "adding a database starts only postgres-18-setup and keeps server PID" pg_add_db_keeps_pid
  expect - "removing a database keeps its data and password file" pg_remove_db_keeps_data
  expect - "setup refuses wrong DB owner or unrelated role and repairs managed role without DB" pg_ownership_and_provenance
  expect - "malformed, empty, multiline and 0644 password files are refused without leaking or rotating" password_files_strictly_validated
  expect - "setup repairs cuts with .psqlrc, leaks no password on first run, and restart ends in 5 s" pg_setup_repairs_cuts_and_restart
  expect - "postgres-18 keeps damaged data and recovers after SIGKILL during initdb" pg_damaged_and_sigkill_initdb
  expect U22 "database for a project is ready with a user and a password file" expect_u22
}
