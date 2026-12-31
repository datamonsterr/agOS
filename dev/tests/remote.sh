# shellcheck shell=bash disable=SC2034,SC2154
# dev/vm test remote. A stock Linux guest, twice, plus the unhappy paths. Run by name.
builds=(remote-system remote-test-tools)

disk_tests() (
  export AGOS_REMOTE_SYSTEM=$4 PATH=$5/bin:$PATH
  python3 -B dev/tests/remote.py "$5"
)
