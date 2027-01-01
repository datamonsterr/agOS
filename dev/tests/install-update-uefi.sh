# shellcheck shell=bash disable=SC2034
# The same as install-update.sh, on a computer with UEFI. dev/vm runs this.
mode=uefi part=update
# shellcheck source=dev/tests/install.bash
. dev/tests/install.bash
