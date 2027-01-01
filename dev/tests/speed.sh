# shellcheck shell=bash disable=SC2034,SC2154
# A change that makes agOS slower to work with does not get into main.
tests() {
  # Of 85 pairs in CI for changes that cost nothing, 5 look slower in 5% of the tries. Then 10 in new VMs decide.
  expect S1.4 "not more than 10% slower than the base of the pull request" env PAIRS="5 10" dev/compare
  grep -E '^(before|change|--    once more)' "$state/out" || true
}
