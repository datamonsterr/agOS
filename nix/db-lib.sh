#!/usr/bin/env bash
# Shared checks and atomic file helpers for PostgreSQL and Redis scripts.

valid_pg_name() {
  local name=$1
  ((${#name} >= 1 && ${#name} <= 63)) || return 1
  [[ $name =~ ^[a-z0-9_][a-z0-9_-]*$ ]] || return 1
  case $name in
    postgres | template0 | template1 | agent | public | none | pg_*) return 1 ;;
  esac
}

valid_redis_name() {
  local name=$1
  ((${#name} >= 1 && ${#name} <= 20)) && [[ $name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
}

valid_port() {
  local port=$1
  [[ $port =~ ^[0-9]+$ ]] && ((port >= 1024 && port <= 65535))
}

quote_ident() { # VAR VALUE
  printf -v "$1" '"%s"' "${2//\"/\"\"}"
}

quote_literal() { # VAR VALUE
  printf -v "$1" "'%s'" "${2//\'/\'\'}"
}

write_atomic() { # DEST CONTENT
  local dest=$1 content=$2 dir name tmp
  dir=$(dirname "$dest")
  name=$(basename "$dest")
  tmp="$dir/.$name.tmp"
  rm -f "$tmp"
  : >"$tmp"
  chmod 600 "$tmp"
  printf '%s\n' "$content" >"$tmp"
  sync "$tmp"
  mv -fT "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  sync "$dir"
}

generate_password() { # VAR
  local _gen_pw
  _gen_pw=$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')
  printf -v "$1" '%s' "$_gen_pw"
}

# Only accepts a regular non-symlink file, 0600 owned by agent, with 48 lowercase hex chars and a final LF.
read_password_file() { # VAR PATH
  local _r_var=$1 _r_path=$2 _r_meta _r_size _r_raw='' _r_line=''
  if [[ -L $_r_path || ! -f $_r_path ]]; then
    echo "invalid password file: $_r_path" >&2
    return 1
  fi
  _r_meta=$(stat -c '%a %U' "$_r_path" 2>/dev/null || true)
  if [[ $_r_meta != "600 agent" ]]; then
    echo "password file $_r_path must be mode 0600 owned by agent" >&2
    return 1
  fi
  _r_size=$(stat -c '%s' "$_r_path" 2>/dev/null || echo 0)
  if ((_r_size != 49)); then
    echo "invalid password file: $_r_path" >&2
    return 1
  fi
  IFS= read -r -d '' _r_raw <"$_r_path" || true
  if [[ $_r_raw != *$'\n' ]]; then
    echo "invalid password file: $_r_path" >&2
    return 1
  fi
  _r_line=${_r_raw%$'\n'}
  if [[ ! $_r_line =~ ^[0-9a-f]{48}$ ]]; then
    echo "invalid password file: $_r_path" >&2
    return 1
  fi
  printf -v "$_r_var" '%s' "$_r_line"
}
