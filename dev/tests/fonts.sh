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
    <prefer><family>DejaVu Serif</family></prefer>
  </alias>
</fontconfig>
'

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

u34_fonts_in_box() {
  local out default_before default_after emoji_out conf_out
  know "${built[@]}" || return
  trap 'ew_rm_box fontbox; trap - RETURN' RETURN

  # Before change: font family is NOT in pdffonts output from a box.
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

  default_before=$(in_vm 'fc-match -f "%{family}\n" sans-serif' </dev/null 2>&1) || { echo "fc-match failed: $default_before"; return 1; }

  # Add the font package and override the default sans-serif family via /etc/fonts/conf.d.
  config_ew "Part {
    packages: [\"$ew_font_pkg\"]
    files: [File { path: \"/etc/fonts/conf.d/99-agos-sans.conf\", text: $(blood_str "$ew_default_sans_conf") }]
  }" || return

  # Generated fontconfig dir entry must use store paths, never /run/current-system.
  conf_out=$(in_vm 'grep -rn "<dir>" /etc/fonts/conf.d/ || true' </dev/null) || return
  if ! grep -q "/nix/store/.*share/fonts" <<<"$conf_out"; then
    echo "missing store path <dir> in /etc/fonts/conf.d/:"
    printf '%s\n' "$conf_out"
    return 1
  fi
  if grep -q "/run/current-system" <<<"$conf_out"; then
    echo "/etc/fonts/conf.d/ must never reference /run/current-system:"
    printf '%s\n' "$conf_out"
    return 1
  fi

  # In a new box, pdffonts now lists Liberation.
  out=$(font_pdf_fonts fontbox) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out" || ! grep -qi "Liberation" <<<"$out"; then
    echo "expected Liberation in pdffonts output from box after change:"
    printf '%s\n' "$out"
    return 1
  fi

  # Default sans-serif changed to DejaVu Serif.
  default_after=$(in_vm 'fc-match -f "%{family}\n" sans-serif' </dev/null 2>&1) || { echo "fc-match after failed: $default_after"; return 1; }
  if [[ $default_after == "$default_before" ]] || ! grep -qi "DejaVu Serif" <<<"$default_after"; then
    echo "expected sans-serif default to switch from '$default_before' to DejaVu Serif, got '$default_after'"
    return 1
  fi

  # Noto Color Emoji is still present for emoji glyphs.
  emoji_out=$(in_vm 'agos box run --name fontbox -- fc-match -f "%{family}\n" ":charset=1f600" </dev/null' </dev/null 2>&1) || { echo "emoji fc-match failed: $emoji_out"; return 1; }
  if ! grep -qi "Noto Color Emoji" <<<"$emoji_out"; then
    echo "expected Noto Color Emoji for U+1F600 in box, got:"
    printf '%s\n' "$emoji_out"
    return 1
  fi

  # After undo, Liberation is gone again in a new box.
  undo_within 1 || return
  out=$(font_pdf_fonts fontbox) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "FONT_PDF_DONE" <<<"$out" || grep -qi "Liberation" <<<"$out"; then
    echo "expected Liberation to be gone after undo:"
    printf '%s\n' "$out"
    return 1
  fi
}

tests() {
  expect U34 "a font package appears in pdffonts inside a box, default sans-serif changes, and Noto Color Emoji stays" u34_fonts_in_box
}
