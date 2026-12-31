#!/bin/bash
# The first program in a box. The box ends when its screen does, so there is never a half of one.
set -eu
"$AGOS_SYSTEM/sw/bin/ln" -s "$AGOS_SYSTEM" /run/current-system
Xvnc :1 -geometry 1440x900 -depth 24 -SecurityTypes None -nolisten tcp -rfbport -1 -rfbunixpath /run/box/vnc &
screen=$!
until [[ -S /tmp/.X11-unix/X1 ]]; do
  kill -0 "$screen"
  sleep 0.01
done
openbox &
systemd-notify --ready
wait "$screen"
