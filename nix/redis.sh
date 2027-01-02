#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=nix/db-lib.sh
source "${BASH_SOURCE[0]%/*}/db-lib.sh"

name=${1:?usage: redis NAME PORT}
port=${2:?usage: redis NAME PORT}

if ! valid_redis_name "$name"; then
  echo "redis: invalid instance name" >&2
  exit 1
fi
if ! valid_port "$port"; then
  echo "redis: invalid port" >&2
  exit 1
fi

dir=/var/lib/redis-$name
pwfile=$dir/password
urlfile=$dir/url
conf=$dir/redis.conf

mkdir -p "$dir"
chmod 700 "$dir"

pw=''
if [[ ! -e $pwfile && ! -L $pwfile ]]; then
  generate_password pw
  write_atomic "$pwfile" "$pw"
else
  read_password_file pw "$pwfile"
fi

write_atomic "$urlfile" "redis://:$pw@127.0.0.1:$port/0"

printf -v conf_text 'bind 127.0.0.1\nport %s\ndir %s\nappendonly yes\nsave ""\nsupervised systemd\nrequirepass %s' \
  "$port" "$dir" "$pw"
write_atomic "$conf" "$conf_text"

exec redis-server "$conf"
