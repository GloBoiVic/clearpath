#!/bin/sh
# Prints "true" when every file changed between two commits is documentation, which no test or
# build reads: docs/ and the Markdown files in the top folder. Prints "false" for anything else,
# including no changes, an unknown commit or a git error, so CI then runs every check.
# It decides whether CI tests a change, so it is kept with the workflows and guarded like them.
# Usage: .github/workflows/docs-only.sh <base> <head>
set -eu
# The changes on head's side since it left base. A moved file counts at both its old and new path.
# Git quotes unusual names, which then match no pattern below.
files="$(git diff --no-ext-diff --no-renames --name-only "$1...$2" --)" || files=
[ -n "$files" ] || { echo false; exit 0; }
printf '%s\n' "$files" | while IFS= read -r file; do
  case "$file" in
    docs/*) ;;
    */*) exit 1 ;;
    *.md) ;;
    *) exit 1 ;;
  esac
done && echo true || echo false
