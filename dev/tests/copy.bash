# shellcheck shell=bash disable=SC2034,SC2154
# Another copy of the repository, as a second agent has one.
copy=$state/copy
make_copy() { # FOLDER
  rm -rf "$1"
  mkdir "$1"
  # There may be no Git here, see dev/remote.
  tar -c --exclude=./.git --exclude=./.agos --exclude=./docs/node_modules --exclude=./docs/dist . | tar -x -C "$1"
}
