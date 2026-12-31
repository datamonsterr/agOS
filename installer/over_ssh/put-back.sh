# shellcheck shell=bash
# On agOS, as root: the files on standard input go into the home folder of agent, and never over a file there.
# It can be stopped at any point and run again: a file appears there only when it is complete.
set -euo pipefail
home=/home/agent new=/home/.agos-files
rm -rf "$new"
mkdir -m 700 "$new"
tar --extract --zstd --directory="$new" --numeric-owner --same-owner --same-permissions --acls --xattrs --xattrs-include='*'
chown --reference="$home" "$new"
chmod --reference="$home" "$new"
cp --archive --link --update=none "$new/." "$home/"
# What got no second name there was there already.
find "$new" ! -type d -links 1 -printf '%P\n' | sort >/var/lib/agos/not-put-back
rm -rf "$new"
wc -l </var/lib/agos/not-put-back
