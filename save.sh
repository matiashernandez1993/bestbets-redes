#!/usr/bin/env bash
# Commits what was posted (state.tsv) and the Instagram images, then prints the commit for the image links.
set -euo pipefail
for p in state.tsv img; do [ -e "$p" ] && git add "$p"; done
if ! git diff --cached --quiet; then
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git commit -q -m "$1"
  git push -q
fi
echo "sha=$(git rev-parse HEAD)" >> "$GITHUB_OUTPUT"
