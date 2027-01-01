# shellcheck shell=bash disable=SC2034
# A new release on a machine from the installer. dev/vm runs this.
mode=bios part=update
# shellcheck source=dev/tests/install.bash
. dev/tests/install.bash
