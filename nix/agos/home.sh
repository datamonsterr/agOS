# agos-home check SYSTEM   report every file that would be in the way
# agos-home link SYSTEM    also used on the way back, when one conflict must not stop the rest
[[ $EUID != 0 ]] || exec runuser -u agent -- "$0" "$@"
[[ $(id -un) == agent ]] || { echo "agos-home: run as agent" >&2; exit 2; }
[[ $# == 2 && ( $1 == check || $1 == link ) ]] ||
  { echo "usage: agos-home check|link SYSTEM" >&2; exit 2; }

# Boot and an apply can race. Read the live link only after the other call has finished.
exec 8<"$HOME"
flock 8
target=$(realpath -e "$2")
[[ -d $target ]] || { echo "agos-home: expected a system folder at $target" >&2; exit 2; }
files=$target/home/files
wanted=
if [[ -d $files ]]; then wanted=$(find "$files" -type f -printf '%P\n'); fi
cd "$HOME" || exit
exec python3 -IS "$HOME_LINKS" "$1" <<<"$wanted"
