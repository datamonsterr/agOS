# shellcheck shell=dash
# The way back while the disk is untouched. It starts before anything that can fail, and restarts the machine
# when nobody has been here for 150 seconds. The old Linux is still the default, and nothing is mounted for writing.
cd /.agos-remote || exit 1
[ -e alive ] || touch alive
until [ -e erasing ]; do
  if [ -e abort ] || [ "$(($(date +%s) - $(stat -c %Y alive)))" -ge 150 ]; then
    echo "<3>agOS installer: nobody is here, back to the old Linux" >/dev/kmsg
    echo b >/proc/sysrq-trigger
  fi
  sleep 2
done
