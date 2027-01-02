#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=nix/db-lib.sh
source "${BASH_SOURCE[0]%/*}/db-lib.sh"

base=/var/lib/postgres-18
pwdir=$base/passwords
urldir=$base/urls

mkdir -p "$pwdir" "$urldir"
chmod 700 "$pwdir" "$urldir"

exec 9>"$base/.setup.lock"
flock 9

pg() {
  psql -X -w -h /run/postgresql -p 5432 -d postgres -v ON_ERROR_STOP=1 "$@" 9>&-
}

# Preflight all names, existing password files, role provenance and database ownership before mutating anything.
for db in "$@"; do
  if ! valid_pg_name "$db"; then
    echo "postgres-setup: invalid database name" >&2
    exit 1
  fi
  pwfile=$pwdir/$db
  if [[ -e $pwfile || -L $pwfile ]]; then
    _pw_check=''
    read_password_file _pw_check "$pwfile"
  fi
  if [[ -d $urldir/$db ]]; then
    echo "postgres-setup: $urldir/$db is a directory" >&2
    exit 1
  fi
  qlit=''
  quote_literal qlit "$db"
  role_ok=$(pg -Atc "SELECT 1 FROM pg_roles WHERE rolname = $qlit;")
  if [[ $role_ok == 1 && ! -e $pwfile && ! -L $pwfile ]]; then
    echo "postgres-setup: role \"$db\" already exists without password file $pwfile" >&2
    exit 1
  fi
  db_owner=$(pg -Atc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = $qlit;")
  if [[ -n $db_owner && $db_owner != "$db" ]]; then
    echo "postgres-setup: database \"$db\" is owned by \"$db_owner\", not \"$db\"" >&2
    exit 1
  fi
done

for db in "$@"; do
  pwfile=$pwdir/$db
  urlfile=$urldir/$db
  marker=$urldir/.$db.creating
  pw=''
  if [[ ! -e $pwfile && ! -L $pwfile ]]; then
    generate_password pw
    write_atomic "$pwfile" "$pw"
  else
    read_password_file pw "$pwfile"
  fi
  write_atomic "$urlfile" "postgresql://$db:$pw@127.0.0.1:5432/$db"

  qident='' qlit='' qpw=''
  quote_ident qident "$db"
  quote_literal qlit "$db"
  quote_literal qpw "$pw"

  role_ok=$(pg -Atc "SELECT 1 FROM pg_roles WHERE rolname = $qlit;")
  if [[ $role_ok != 1 ]]; then
    pg -q -c "CREATE ROLE $qident WITH LOGIN CREATEDB;"
  fi

  {
    printf "SET log_statement = 'none';\n"
    printf "SET log_min_duration_statement = -1;\n"
    printf "SET log_min_duration_sample = -1;\n"
    printf "SET log_statement_sample_rate = 0;\n"
    printf "SET log_transaction_sample_rate = 0;\n"
    printf "SET log_min_error_statement = 'panic';\n"
    printf 'ALTER ROLE %s WITH LOGIN CREATEDB PASSWORD %s;\n' "$qident" "$qpw"
  } | pg -q

  db_ok=$(pg -Atc "SELECT 1 FROM pg_database WHERE datname = $qlit;")
  if [[ $db_ok != 1 ]]; then
    write_atomic "$marker" "creating"
    pg -q -c "CREATE DATABASE $qident OWNER $qident ALLOW_CONNECTIONS false;"
  fi
  pg -q -c "REVOKE ALL ON DATABASE $qident FROM PUBLIC;"
  if [[ -e $marker ]]; then
    pg -q -c "ALTER DATABASE $qident ALLOW_CONNECTIONS true;"
    rm -f "$marker"
    sync "$urldir"
  fi

  privs=$(pg -Atc "SELECT has_database_privilege($qlit, $qlit, 'CONNECT')::text || ':' || has_database_privilege('public', $qlit, 'CONNECT')::text || ':' || datallowconn::text FROM pg_database WHERE datname = $qlit;")
  if [[ $privs != "true:false:true" ]]; then
    echo "postgres-setup: unexpected access grants on database \"$db\"" >&2
    exit 1
  fi
done
