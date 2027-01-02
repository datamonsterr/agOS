#!/usr/bin/env bash
set -euo pipefail

base=/var/lib/postgres-18
data=$base/data
pwdir=$base/passwords

if [[ ! -e $data && ! -L $data ]]; then
  if [[ -e $pwdir || -L $pwdir ]] && ! rmdir -- "$pwdir" 2>/dev/null; then
    echo "postgres-18: $data is missing while $pwdir exists; restore $data or remove $pwdir to initialize a fresh cluster" >&2
    exit 1
  fi
  shopt -s nullglob
  for stale in "$base"/.initdb-*; do
    rm -rf -- "$stale"
  done
  shopt -u nullglob
  new=$(mktemp -d "$base/.initdb-XXXXXX")
  # Bash forgets a SIGINT that comes while a command in the foreground goes on. Then a stop would hang.
  trap 'exit 1' INT TERM
  initdb -D "$new" \
    --locale-provider=builtin \
    --locale=C.UTF-8 \
    --auth-local=peer \
    --auth-host=scram-sha-256 \
    --encoding=UTF8 &
  wait "$!"
  sync -f "$new"
  mv -T "$new" "$data"
  sync "$base"
fi

chmod 700 /run/postgresql
exec postgres -D "$data" \
  -c listen_addresses=127.0.0.1 \
  -c unix_socket_directories=/run/postgresql
