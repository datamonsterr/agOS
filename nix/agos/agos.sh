# One command for everything: "agos NAME ..." runs the program agos-NAME.
name=${1:-}
if [[ -n $name ]]; then
  shift
  if program=$(type -P "agos-$name"); then exec "$program" "$@"; fi
  echo "agos: there is no command \"$name\". These exist:" >&2
fi
compgen -c agos- | sort -u | sed 's/^agos-/agos /' >&2
[[ -z $name ]]
