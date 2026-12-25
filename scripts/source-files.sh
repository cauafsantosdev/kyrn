#!/usr/bin/env bash
# List the public source files, one per line, relative to the project root.
# In a Git checkout this includes new, not yet committed files and honours all
# ignore rules. In an exported copy it lists everything except local output.
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
if [[ -e .git ]]; then
  git ls-files --cached --others --exclude-standard | while IFS= read -r f; do [[ ! -f $f ]] || printf '%s\n' "$f"; done
else
  find . -type f -not -path './.cache/*' -not -path './dist/*' -printf '%P\n'
fi | LC_ALL=C sort -u
