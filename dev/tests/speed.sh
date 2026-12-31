# shellcheck shell=bash disable=SC2034,SC2154
# A change that makes agOS slower to work with does not get into main.
tests() {
  expect S1.4 "not 10% slower than the base of the pull request" env PAIRS=5 dev/compare
  grep -E '^(before|change)' "$state/out" || true
}
