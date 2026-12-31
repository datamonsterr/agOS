# shellcheck shell=bash disable=SC2034,SC2154
# A change that makes agOS slower to work with does not get into main.
tests() {
  # Of 85 pairs in CI for changes that cost nothing, 5 look slower in 5% of the tries, and 15 in 0.2%.
  expect S1.4 "not 10% slower than the base of the pull request" env PAIRS="5 10" dev/compare
  grep -E '^(before|change)' "$state/out" || true
}
