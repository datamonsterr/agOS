# shellcheck shell=bash disable=SC2034,SC2154
# Boxes as agents use them: apps from everywhere, and two agents in one project. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

# --- S8.3

# Each installs an app as an agent would, and starts it. The commands run in the box.
from_nixpkgs() { as_agent 'agos box add galculator; agos box run --detach -- galculator'; }
from_npm() {
  as_agent 'mkdir -p window; echo "{\"main\": \"main.js\"}" >window/package.json
    echo "const {app, BrowserWindow} = require(\"electron\")
      app.whenReady().then(() => new BrowserWindow().loadURL(\"data:text/html,<title>an app from npm</title>\"))" >window/main.js
    agos box run -- npm install --global --no-fund electron </dev/null
    agos box run --detach -- electron window'
}
from_pip() {
  as_agent 'echo "from PySide6.QtWidgets import QApplication, QLabel
app = QApplication([]); window = QLabel(\"hello\"); window.setWindowTitle(\"an app from pip\"); window.show(); app.exec()" >window.py
    agos box run -- pip install --quiet PySide6-Essentials </dev/null
    agos box run --detach -- python3 window.py'
}
from_appimage() {
  as_agent 'agos box run -- sh -c "cd && curl -fsSL --retry 3 -o app https://github.com/sqlitebrowser/sqlitebrowser/releases/download/v3.13.1/DB.Browser.for.SQLite-v3.13.1-x86.64-v2.AppImage && chmod +x app" </dev/null
    agos box run --detach -- /home/box/app'
}
# Waits for what "from_..." does in the background, and then for its window.
declare -A installs
shows() { # FROM TITLE
  wait "${installs[$1]}" || { cat "$state/$1.log"; return 1; }
  as_agent 'for _ in $(seq 300); do agos box windows | grep -F "'"$2"'" && exit; sleep 0.2; done
    echo "no window:"; agos box windows; tail -n 15 ~/.local/share/agos-box/live/*/*.log; exit 1'
}
# As the machine sees it: the parts of the browser that read pages have a process space of their own, and
# one more filter for system calls than the browser itself. Podman gives the first one to the whole box.
chromium_has_its_sandbox() {
  as_agent 'agos box open "data:text/html,<title>a page</title>"
    for _ in $(seq 50); do agos box windows | grep "a page" && break; sleep 0.1; done
    sudo bash' <<'EOF'
    browser='' pages=()
    for process in /proc/[0-9]*; do
      [[ $(readlink "$process/exe") == */chromium ]] || continue
      command=$(tr '\0' ' ' <"$process/cmdline")
      [[ $command != *--no-sandbox* ]] || { echo "$command"; exit 1; }
      state="$(awk '/^Seccomp_filters:/ {print $2}' "$process/status") $(readlink "$process/ns/pid")"
      case $command in
        *--type=renderer*) pages+=("$state") ;;
        *--type=*) ;;
        *) browser=$state ;;
      esac
    done
    echo "browser: $browser"
    printf 'page: %s\n' "${pages[@]}"
    [[ -n $browser && ${#pages[@]} -gt 0 ]] || exit 1
    for page in "${pages[@]}"; do ((${page% *} > ${browser% *})) && [[ ${page#* } != "${browser#* }" ]] || exit 1; done
EOF
}
# Deletes the app from the store, if nothing needs it. Its profile goes first, because it names the app.
delete_app() {
  as_agent 'app=$(cut -f 1,2 /run/current-system/agos/packages | grep "^galculator" | cut -f 2)
    ls -d "$app"; nix-store --delete $(nix-store --query --referrers-closure "$app")'
}
cleanup_keeps_the_app() {
  local said
  said=$(delete_app 2>&1) && { echo "it deleted an app that a box has: $said"; return 1; }
  grep "still alive" <<<"$said"
}
machine_is_the_same() { ! nothing_left >/dev/null && as_agent 'agos box rm; rm -r window window.py' && nothing_left && delete_app; }

# --- S8.4

two_servers() {
  as_agent 'for app in app app-two; do
      cd ~/dev/$app; echo "this is $app" >who
      agos box run --detach -- python3 -m http.server 3000
    done
    for app in app app-two; do
      cd ~/dev/$app; agos box run -- curl -fsS --retry 9 --retry-connrefused --retry-delay 1 http://localhost:3000/who </dev/null | tee /dev/stderr | grep -qx "this is $app"
    done'
}
two_mice() {
  as_agent 'work() { cd ~/dev/$1; for i in 1 2 3 4 5; do agos box move $((i * 10)) $((i * 10)); agos box click $2 $3; done; }
    work app 100 200 & work app-two 700 500 & wait
    for at in "app x:100 y:200" "app-two x:700 y:500"; do
      cd ~/dev/${at%% *}; agos box run -- xdotool getmouselocation </dev/null | tee /dev/stderr | grep -q "^${at#* } "
    done'
}
commit_in_a_box() {
  # The first one has its .git, and the second one uses the .git of the first.
  as_agent 'for app in app app-two; do
      cd ~/dev/$app
      agos box run -- sh -c "echo new >file-$app && git add . && git commit -qm \"from $app\"" </dev/null
      git log -1 --format="%an <%ae>: %s" | tee /dev/stderr | grep -qx "An Agent <agent@example.org>: from $app"
      echo more >>file-$app; git commit -qam "and from outside"
      [[ -z $(git status --porcelain) ]]
    done
    git fsck --no-dangling; ! find ~/dev ! -user agent | grep .'
}

tests() {
  make_project
  as_agent 'git worktree add -q ../app-two; agos box run -- true </dev/null; agos box rm'
  trace "$state/before"
  local from
  for from in nixpkgs npm pip appimage; do
    "from_$from" >"$state/$from.log" 2>&1 &
    installs[$from]=$!
  done
  expect S8.3 "an app from nixpkgs shows its window (from the internet)" shows nixpkgs galculator
  expect S8.3 "an app from npm shows its window (from the internet)" shows npm "an app from npm"
  expect S8.3 "an app from pip shows its window (from the internet)" shows pip "an app from pip"
  expect S8.3 "an AppImage shows its window (from the internet)" shows appimage "DB Browser for SQLite"
  expect S8.3 "Chromium keeps its sandbox" chromium_has_its_sandbox
  expect S8.3 "a cleanup of the store keeps the app of a box" cleanup_keeps_the_app
  expect S8.3 "the machine is the same as before" machine_is_the_same
  timed "apps"
  expect S8.4 "two boxes of one project both use port 3000" two_servers
  expect S8.4 "each moves only its own mouse" two_mice
  expect S8.4 "git commit works in a box, and the files belong to the agent" commit_in_a_box
  timed "two agents"
}
