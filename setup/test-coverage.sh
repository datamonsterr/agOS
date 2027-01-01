#!/usr/bin/env bash
# Breaks the coverage tables in a copy, one mistake at a time, and expects dev/coverage to name each one.
set -euo pipefail
cd "$(dirname "$0")/.."
copy=$(mktemp -d)
trap 'rm -rf "$copy"' EXIT
page=docs/src/content/docs/reference/coverage.md
failed=0
fresh() {
  rm -rf "${copy:?}"/*
  mkdir -p "$copy/${page%/*}" "$copy/core/nixos/modules"
  cp "$page" "$copy/$page"
  cp SPEC.md "$copy"
  cp docs/*.tsv "$copy/docs"
  cp core/nixos/modules/module-list.nix "$copy/core/nixos/modules"
  cp -r schema config compose "$copy"
  mkdir -p "$copy/dev"
  cp -r dev/tests "$copy/dev"
}
finds() { # MESSAGE FILE SED-SCRIPT
  fresh
  sed -i "$3" "$copy/$2"
  if out=$(AGOS_ROOT=$copy dev/coverage check) || ! grep -qF -- "$1" <<<"$out"; then
    echo "dev/coverage does not find: $1"
    head -n 5 <<<"$out"
    failed=1
  fi
}
fresh
AGOS_ROOT=$copy dev/coverage check || failed=1
modules=docs/modules.tsv
line() { printf '2s/\\t[^\\t]*\\t[^\\t]*$/\\t%s\\t%s/' "$1" "$2"; }
finds "is not a use case" "$modules" "$(line yes U999)"
finds "is not a use case" "$modules" "$(line yes N1)"
finds "is not a use case" "$modules" "$(line yes S7.99)"
finds "needs a use case" "$modules" "$(line yes '')"
finds "say what breaks without it" "$modules" "$(line base '')"
finds "starts with no reason" "$modules" "$(line no 'nobody uses it')"
finds "name the fact that proves N1" "$modules" "$(line no N1)"
finds "the verdict must be" "$modules" "$(line maybe U1)"
finds "is there twice" "$modules" '3p'
finds "has no line for these modules of core/" "$modules" '/^config\/sysctl.nix\t/d'
finds "and no test names it" "$page" '/^| U1 /a| U999 | no test | 0 | ✅ |'
finds "U1 has a test: mark it" "$page" '/^| U1 /s/✅/⬜/'
finds "has an ID twice: U1" "$page" '/^| U1 /p'
exit "$failed"
