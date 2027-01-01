# shellcheck shell=bash disable=SC2034,SC2154
# Fonts in a box and on the machine (U34).
builds=(dev-poppler dev-liberation)
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

ew_font_family="Liberation Serif"
ew_font_pkg="liberation_ttf"
ew_default_sans_conf='<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <alias>
    <family>sans-serif</family>
    <prefer><family>Liberation Sans</family></prefer>
  </alias>
</fontconfig>
'
ew_default_before=""
ew_pdf_after=""

# Render a minimal HTML page to PDF inside a fresh box and inspect pdffonts.
font_pdf_fonts() { # BOX_NAME
  local box=$1 pdffonts_bin=${built[0]}/bin/pdffonts
  in_vm "bash -se" <<SH
set -euo pipefail
agos box rm --name $box >/dev/null 2>&1 || true
agos box run --name $box -- sh -c '
  printf "%s\n" \
    "<!doctype html><html><body>" \
    "<p style=\"font-family: '\''$ew_font_family'\'', serif\">Font test text</p>" \
    "<p style=\"font-family: sans-serif\">Default sans text</p>" \
    "<p style=\"font-family: '\''Noto Color Emoji'\''\">&#x1F600;</p>" \
    "</body></html>" >/tmp/font-test.html
  AGOS_CDP_PORT=0 chromium --headless --disable-gpu --no-pdf-header-footer --print-to-pdf=/tmp/font-test.pdf file:///tmp/font-test.html >/dev/null 2>&1
  $pdffonts_bin /tmp/font-test.pdf
  echo FONT_PDF_DONE
' </dev/null
SH
}

u34_missing_before() {
  local out
  know "${built[@]}" || return
  out=$(font_pdf_fonts fontbox) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out"; then
    echo "font_pdf_fonts did not finish before change:"
    printf '%s\n' "$out"
    return 1
  fi
  if grep -qi "Liberation" <<<"$out"; then
    echo "expected Liberation NOT to be present before adding font package:"
    printf '%s\n' "$out"
    return 1
  fi
  ew_default_before=$(in_vm 'fc-match -f "%{family}\n" sans-serif' </dev/null 2>&1) || { echo "fc-match failed: $ew_default_before"; return 1; }
}

font_pdf_after() {
  if [[ -z $ew_pdf_after ]]; then
    ew_pdf_after=$(font_pdf_fonts fontbox) || return 1
  fi
  printf '%s\n' "$ew_pdf_after"
}

u34_family_in_box() {
  local out conf_out lib_path=${built[1]}
  ew_pdf_after=""
  config_ew "Part {
    packages: [\"$ew_font_pkg\"]
    files: [File { path: \"/etc/fonts/conf.d/50-agos-sans.conf\", text: $(blood_str "$ew_default_sans_conf") }]
  }" || return

  # Use grep -Rn so symlinks under /etc/fonts/conf.d/ are followed; require exact Liberation store path.
  conf_out=$(in_vm 'grep -Rn "<dir>" /etc/fonts/conf.d/ || true' </dev/null) || return
  if ! grep -Fq "<dir>${lib_path}/share/fonts" <<<"$conf_out"; then
    echo "missing <dir>${lib_path}/share/fonts in /etc/fonts/conf.d/:"
    printf '%s\n' "$conf_out"
    return 1
  fi
  if grep -q "/run/current-system" <<<"$conf_out"; then
    echo "/etc/fonts/conf.d/ must never reference /run/current-system:"
    printf '%s\n' "$conf_out"
    return 1
  fi

  out=$(font_pdf_after) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out" || ! grep -qiE "Liberation[- ]?Serif" <<<"$out"; then
    echo "expected Liberation Serif in pdffonts output from box after change:"
    printf '%s\n' "$out"
    return 1
  fi
}

u34_default_sans() {
  local default_after out
  default_after=$(in_vm 'fc-match -f "%{family}\n" sans-serif' </dev/null 2>&1) || { echo "fc-match after failed: $default_after"; return 1; }
  if [[ $default_after == "$ew_default_before" ]] || ! grep -qi "Liberation Sans" <<<"$default_after"; then
    echo "expected sans-serif default to switch from '$ew_default_before' to Liberation Sans, got '$default_after'"
    return 1
  fi

  out=$(font_pdf_after) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out"; then
    echo "font_pdf_fonts did not finish:"
    printf '%s\n' "$out"
    return 1
  fi
  if ! grep -qiE "Liberation[- ]?Sans" <<<"$out"; then
    echo "expected Liberation Sans in pdffonts output for sans-serif line:"
    printf '%s\n' "$out"
    return 1
  fi
  if grep -qiE "DejaVu[- ]?Sans" <<<"$out"; then
    echo "expected DejaVu Sans to be replaced by Liberation Sans in PDF:"
    printf '%s\n' "$out"
    return 1
  fi
}

u34_emoji() {
  local emoji_out out
  emoji_out=$(in_vm 'agos box run --name fontbox -- fc-match -f "%{family}\n" ":charset=1f600" </dev/null' </dev/null 2>&1) || { echo "emoji fc-match failed: $emoji_out"; return 1; }
  if ! grep -qi "Noto Color Emoji" <<<"$emoji_out"; then
    echo "expected Noto Color Emoji for U+1F600 in box, got:"
    printf '%s\n' "$emoji_out"
    return 1
  fi
  out=$(font_pdf_after) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out" || ! grep -qiE "NotoColorEmoji|Noto Color Emoji" <<<"$out"; then
    echo "expected Noto Color Emoji in pdffonts output from box:"
    printf '%s\n' "$out"
    return 1
  fi
}

u34_undo() {
  local out
  undo_within 1 || return
  out=$(font_pdf_fonts fontbox) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out" || grep -qi "Liberation" <<<"$out"; then
    echo "expected Liberation to be gone after undo:"
    printf '%s\n' "$out"
    return 1
  fi
}

tests() {
  ew_id_failed=0
  trap 'ew_rm_box fontbox; trap - RETURN' RETURN
  expect - "the family is missing before" ew_track u34_missing_before
  expect - "the family in a PDF from a box" ew_track u34_family_in_box
  expect - "the default for sans-serif" ew_track u34_default_sans
  expect - "an emoji" ew_track u34_emoji
  expect - "undo" ew_track u34_undo
  expect U34 "a font package appears in pdffonts inside a box, default sans-serif changes to Liberation Sans, Noto Color Emoji stays, and undo removes it" id_ok
}
