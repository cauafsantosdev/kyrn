#!/usr/bin/env bash
# List the public source files, one per line, relative to the project root.
# In a Git checkout this includes new, not yet committed files and honours all
# ignore rules. In an exported copy it lists everything except local output.
# Symbolic links are listed as links. Nothing is left out in silence: a link that
# does not lead to a listed file, a special file or a name that a list of lines
# cannot hold is an error. A tracked file that was deleted is reported.
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
fail() { echo "source-files: $*" >&2; exit 1; }
root=$(pwd -P)
if [[ -e .git ]]; then list() { git ls-files -z --cached --others --exclude-standard; }
else list() { find . \( -path ./.cache -o -path ./dist \) -prune -o ! -type d -printf '%P\0'; }; fi
declare -A listed=()
files=() links=()
while IFS= read -r -d '' f; do
  [[ $f != *[[:cntrl:]\\]* ]] || fail "unsupported name: $(printf '%q' "$f")"
  if [[ -L $f ]]; then links+=("$f")
  elif [[ ! -e $f ]]; then echo "source-files: tracked but deleted: $f" >&2; continue
  elif [[ ! -f $f ]]; then fail "neither a regular file nor a link: $f"; fi
  files+=("$f"); listed[$f]=1
done < <(list | LC_ALL=C sort -zu)
wait "$!" || fail "the files could not be listed"
for f in "${links[@]}"; do
  target=$(readlink -- "$f")
  [[ $target != /* ]] || fail "absolute link: $f"
  target=$(realpath -e -- "$f" 2>/dev/null) || fail "the link leads nowhere: $f"
  [[ $target == "$root"/* && -n ${listed[${target#"$root"/}]:-} ]] || fail "the link does not lead to a listed file: $f"
done
((${#files[@]} == 0)) || printf '%s\n' "${files[@]}"
