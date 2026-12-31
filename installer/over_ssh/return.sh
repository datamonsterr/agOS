# Starts before adoption. Only a verified, detached install may stop it. On failure or lost contact,
# the old system is still the default. The installer has nothing mounted for writing.
set -eu
cd /.agos-remote
touch alive
while [ ! -e erasing ]; do
  if [ -e abort ] || [ "$(($(date +%s) - $(stat -c %Y alive)))" -ge 150 ]; then
    echo b >/proc/sysrq-trigger
  fi
  sleep 2
done
