# Never stat a service's state through a hard network mount, even via a DynamicUser link.
declare -A network_folders=()
network_type=' - (nfs|cifs|smb|9p |ceph |glusterfs |ncpfs |afs |lustre |fuse\.sshfs)'
if [[ $(</proc/self/mountinfo) =~ $network_type ]]; then
  while read -r _ _ _ _ folder rest; do
    [[ $rest =~ $network_type ]] || continue
    printf -v folder '%b' "$folder"
    network_folders[$folder]=1
  done </proc/self/mountinfo
fi

local_path() {
  ((${#network_folders[@]})) || return 0
  local rest=${1#/}/ prefix='' part link hops=0
  while [[ -n $rest ]]; do
    part=${rest%%/*}
    rest=${rest#*/}
    [[ -n $part && $part != . ]] || continue
    [[ $part != .. && -z ${network_folders[$prefix/$part]-} ]] || return 1
    if [[ -L $prefix/$part ]]; then
      ((++hops <= 40)) && link=$(readlink "$prefix/$part") || return 1
      [[ $link != /* ]] || prefix=
      rest=$link/$rest
    else
      prefix+=/$part
    fi
  done
}
