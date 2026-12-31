# shellcheck shell=bash
# On agOS, as root: the files on standard input go into the home folder of agent, and never over a file there.
# It can be stopped at any point and run again: a file appears there only when it is complete.
set -euo pipefail
home=/home/agent new=/home/.agos-files list=/var/lib/agos/not-put-back
rm -rf "$new"
mkdir -m 700 "$new"
tar --extract --zstd --directory="$new" --numeric-owner --same-owner --same-permissions --acls --xattrs --xattrs-include='*'
chown --reference="$home" "$new"
chmod --reference="$home" "$new"
cp --archive --link --update=none "$new/." "$home/"
# What is another file there was there already.
while IFS= read -r -d '' path; do
  # An earlier try can have put it there.
  if [[ -L $new/$path ]]; then
    [[ $(readlink "$new/$path") == "$(readlink "$home/$path")" ]] || printf '%s\n' "$path"
  elif [[ ! $new/$path -ef $home/$path ]]; then
    cmp -s "$new/$path" "$home/$path" || printf '%s\n' "$path"
  fi
done < <(find "$new" ! -type d -printf '%P\0') >"$list.rest"
touch "$list"
sort -u "$list" "$list.rest" >"$list.new"
mv "$list.new" "$list"
rm -rf "$new" "$list.rest"
# See newer() in live.py.
touch /var/lib/agos/put-back
