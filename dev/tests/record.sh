# shellcheck shell=bash disable=SC2034,SC2154
# A video of what an agent did. It decodes the video and looks at the pixels: dev/tests/record.py. dev/vm runs this.
# shellcheck source=dev/tests/screen.sh
. dev/tests/screen.sh # its page() and place()
folder='.local/share/agos-box/live/*/record' # in the home folder of the agent

says() { as_agent "if agos box $1 >/tmp/said 2>&1; then exit 1; fi; cat /tmp/said; grep -F '$2' /tmp/said"; }
says_what_to_do() {
  says "record stop" "First: record start" && says "record say hello" "First: record start" && says "look 1 1 9 9" "First: record start" &&
    as_agent 'agos box record start' && says "record start" "First end it" && says "record stop" "there was no step" &&
    as_agent "! ls -d ~/$folder"
}
# Ten steps, one failed action, and two places where no video can be.
ten_steps() {
  as_agent 'agos box open "file://$PWD/record.html"; title start
    # The title comes before the first picture, and a new browser draws its window more than once.
    still() { place ab8012 && mv /tmp/place.ppm /tmp/old.ppm && sleep 0.5 && agos box shot /tmp/place.ppm && cmp /tmp/place.ppm /tmp/old.ppm; }
    for _ in $(seq 20); do ! still >/dev/null 2>&1 || break; sleep 0.2; done
    button=$(place 12ab34) box=($(place 3412ab)) send=$(place ab8012)
    agos box record start "Ten steps"
    agos box open "file://$PWD/record.html?key=hunter1"; sleep 1
    agos box click $button --say "Tiếng Việt"; title clicked
    agos box key Tab --say "To the next field"
    agos box type hunter2-hunter2-hunter2; title typed
    agos box drag ${box[@]} $((box[0] + 400)) $((box[1] + 60)) --say "It follows the mouse"; title dragged
    if agos box click -- -5 1; then exit 1; fi
    agos box scroll 700 600; title scrolled
    agos box key "ctrl+Home p a s s"; title top
    box=($(place 3412ab)); agos box look $((box[0] - 50)) $((box[1] - 50)) 100 100
    agos box click $send --say "Send it"; title "message gone"
    agos box record say "Tieng Viet"' || return
  says "record stop demo.webm" "The recording goes on" && says "record stop no-folder/demo.mp4" "Make it" &&
    says "record stop /demo.mp4" "Permission denied"
}
hides_what_was_typed() {
  # The video is made from this file, so with nothing about the text here, it shows the same for each text.
  as_agent "grep '\"type\"' ~/$folder/steps | jq -c 'del(.before, .after)' | grep -Fx '{\"do\":\"type\",\"say\":\"Type a text\"}'
    cat ~/$folder/steps; grep -c '\"say\"' ~/$folder/steps | grep -x 10; ! grep hunter ~/$folder/steps"
}
# Four plain characters can be a password too. The other keys stay, also in a step with a subtitle of its own.
hides_plain_keys() {
  as_agent "grep '\"key\"' ~/$folder/steps | jq -c '[.say, .keys]' | tee /tmp/keys
    printf '%s\n' '[\"To the next field\",\"Tab\"]' '[\"Press ctrl+Home ••••\",\"ctrl+Home ••••\"]' | diff - /tmp/keys"
}
stop() {
  as_agent 'request() { echo "{\"jsonrpc\": \"2.0\", \"id\": $1, \"method\": \"$2\", \"params\": ${3:-{\}}}"; }
    { request 1 tools/list; request 2 tools/call "{\"name\": \"record\", \"arguments\": {\"do\": \"stop\", \"text\": \"demo.mp4\"}}"; } |
      agos box mcp >/tmp/replies; tail -n 1 /tmp/replies; ls -l demo.mp4'
}
costs_few_tokens() {
  as_agent 'size=$(tail -n 1 /tmp/replies | wc -c); echo "the answer to stop: $size bytes"
    if ((size >= 200)) || tail -n 1 /tmp/replies | grep -oE "image|isError"; then exit 1; fi
    head -n 1 /tmp/replies | jq -c .result.tools >/tmp/tools
    jq -c "map(select(.name != \"record\" and .name != \"look\") | del(.inputSchema.properties.say))" /tmp/tools >/tmp/before
    more=$(($(wc -c </tmp/tools) - $(wc -c </tmp/before))); echo "the list of tools grew by $more bytes"
    ((more > 100 && more <= 1200))'
}
file_is_small() { as_agent 'size=$(stat -c %s demo.mp4); echo "$size bytes"; ((size > 20000 && size <= 2000000))'; }
nothing_stays() { as_agent "! ls -d ~/$folder && ! pgrep -af '[f]fmpeg|[v]ideo.py'"; }
shows() { as_agent "python3 ../record.py $1"; }

tests() {
  in_vm 'mkdir -p ~/dev/app && git -C ~/dev/app init -q && cat >~/dev/app/record.html' <dev/tests/record.html
  in_vm 'cat >~/dev/record.py' <dev/tests/record.py
  expect S8.9 "a wrong use says what to do" says_what_to_do
  expect S8.9 "ten steps are recorded, and a failed one is not" ten_steps
  expect S8.9 "a typed text is in no subtitle" hides_what_was_typed
  expect S8.9 "plain characters of a key step are dots" hides_plain_keys
  total=${EPOCHREALTIME/./}
  expect S8.9 "stop makes the video" stop
  within S8.9 10 "ten steps render"
  expect S8.9 "the video takes 2 MB or less" file_is_small
  expect S8.9 "no picture goes to the agent, and the tools stay short" costs_few_tokens
  expect S8.9 "no picture and no program stays" nothing_stays
  in_vm 'cd ~/dev/app && ffmpeg=$(grep -oE "/nix/store/[^\"]+/bin/ffmpeg" "$(dirname "$(readlink -f "$(type -P agos-box)")")/../lib/agos-box/video.py") &&
    python3 ../record.py read "$ffmpeg" demo.mp4' || failed=1
  expect S8.9 "it plays in a browser, and can jump to each second" shows format
  expect S8.9 "each step has its own subtitle, also in Vietnamese" shows subtitles
  expect S8.9 "the view goes near a click, with the pointer on its place" shows click
  expect S8.9 "a drag leaves a trace" shows drag
  expect S8.9 "a marked area is near, with a frame" shows look
  expect S8.9 "a new message is near, and no step names it" shows message
  expect S8.9 "keys and actions show in the corner before their effect, and fade away" shows badge
  timed "record"
}
