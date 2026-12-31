#!/bin/bash
# The first program in a box. The box ends when its screen does, so there is never a half of one.
set -eu
"$AGOS_SYSTEM/sw/bin/ln" -s "$AGOS_SYSTEM" /run/current-system
# A viewer cannot change the size, and does not close the others.
Xvnc :1 -geometry 1440x900 -depth 24 -SecurityTypes None -nolisten tcp -rfbport -1 -rfbunixpath /run/box/vnc \
  -AlwaysShared -AcceptSetDesktopSize=0 &
screen=$!
until [[ -S /tmp/.X11-unix/X1 && -S /run/box/vnc ]]; do
  kill -0 "$screen"
  sleep 0.01
done
# Without a viewer, Xvnc draws one picture a second, and no option changes that. So this one is always
# there. It says hello and that it knows other sizes, and never asks for a picture.
{ printf 'RFB 003.008\n\1\1\2\0\0\1\377\377\377\41'; exec sleep infinity; } | socat - UNIX-CONNECT:/run/box/vnc >/dev/null &
openbox &
systemd-notify --ready
wait "$screen"
