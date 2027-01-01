# shellcheck shell=dash
# The way back while the disk is untouched. It starts before anything that can fail, and restarts the machine
# when nobody has been here for 150 seconds. The old Linux is still the default, and nothing is mounted for writing.
# The link "decided" says "return" or "erase". Only one side can make it, see claim() in live.py, and the other
# one then does nothing. The seconds are those since the start: the clock can be wrong by hours, and be corrected.
cd /.agos-remote || exit 1
seconds() { read -r up _ </proc/uptime && echo "${up%.*}"; }
[ -e alive ] || seconds >alive
while :; do
  decided=$(readlink decided) || decided=
  if [ -z "$decided" ] && [ "$(($(seconds) - $(cat alive)))" -ge 150 ] && ln -sT return decided 2>/dev/null; then
    decided='return'
  fi
  case $decided in
    erase) exit 0 ;;
    return)
      echo "<3>agOS installer: back to the old Linux" >/dev/kmsg
      echo b >/proc/sysrq-trigger
      ;;
  esac
  sleep 2
done
