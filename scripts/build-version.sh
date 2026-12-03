#!/bin/sh
# Prints "<build number> <commit>" for the git checkout whose top folder is the current folder.
# The build number is the number of commits, which only grows on main. A shallow checkout, a folder
# that isn't the top of its own git checkout, or a git error can't be counted, so it prints
# "0 unknown": build 0 reads as older than every real build. A commit with changes on top in the
# app's sources, tracked or not, is marked "-modified".
set -eu
unknown() {
  echo "0 unknown"
  exit 0
}
top="$(git rev-parse --show-toplevel 2>/dev/null)" || unknown
[ "$(cd "$top" && pwd -P)" = "$(pwd -P)" ] || unknown
[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = false ] || unknown
build="$(git rev-list --count HEAD)" || unknown
commit="$(git rev-parse --short=12 HEAD)" || unknown
changes="$(git status --porcelain -- app native clearpath build.sh scripts)" || unknown
[ -z "$changes" ] || commit="$commit-modified"
echo "$build $commit"
