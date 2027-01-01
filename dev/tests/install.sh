# shellcheck shell=bash disable=SC2034
# What the installer puts on a disk, and who gets in. install-update.sh has the rest. dev/vm runs this.
mode=bios part=access
# shellcheck source=dev/tests/install.bash
. dev/tests/install.bash
