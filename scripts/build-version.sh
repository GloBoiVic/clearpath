#!/bin/sh
# Prints "<build number> <commit>" for the checkout in the current folder. The build number is
# the number of commits, which only grows on main. A shallow or non-git checkout can't count them,
# so it prints "0 unknown": build 0 reads as older than every real build. A commit with tracked
# changes on top is marked "-modified".
set -eu
if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" != false ]; then
  echo "0 unknown"
  exit 0
fi
build="$(git rev-list --count HEAD)"
commit="$(git rev-parse --short=12 HEAD)"
[ -z "$(git status --porcelain --untracked-files=no)" ] || commit="$commit-modified"
echo "$build $commit"
