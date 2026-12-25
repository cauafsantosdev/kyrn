#!/usr/bin/env bash
# Read-only record of restarts and leader changes of the Kyrn instances in one
# state home. Used on instances that run next to an experiment.
#   controllers.sh list <state home>            one line per container and lease
#   controllers.sh changes <before> <after>     differences as a JSON array
# A difference says when something happened, not why.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"

list_one() {  # after the same identity checks as every other command, without the lock
  view_instance
  KUBECACHEDIR=$(mktemp -d); export KUBECACHEDIR
  trap 'rm -rf -- "$KUBECACHEDIR"' EXIT
  local pods leases
  pods=$(kc get pods -A -o json) leases=$(kc get leases -A -o json)
  jq -r --arg i "$INSTANCE" '.items[]|select(.metadata.namespace|startswith("kyrn-test-")|not)|.metadata as $m|.status.containerStatuses[]?
    |"\($i) restarts \($m.namespace)/\($m.name)/\(.name)/\($m.uid) \(.restartCount)"' <<<"$pods"
  jq -r --arg i "$INSTANCE" '.items[]|select(.spec.leaseTransitions!=null)|"\($i) leader_changes \(.metadata.namespace)/\(.metadata.name) \(.spec.leaseTransitions)"' <<<"$leases"
}

list() {
  local dir name out
  for dir in "$1"/instances/*/; do
    name=$(basename "$dir")
    [[ -f $dir/instance.env ]] || continue
    # Nothing may be written into the state of the observed instance.
    if out=$(KYRN_STATE_HOME=$1 INSTANCE=$name PROFILE='' "${BASH_SOURCE[0]}" one 2>&1); then echo "$out"
    else echo "$name unobservable $(tail -1 <<<"$out" | tr ' ' '_') 0"; fi
  done | LC_ALL=C sort
}

changes() {
  jq -Rn --rawfile a "$1" --rawfile b "$2" '
    def parse: split("\n")|map(select(length>0)|split(" ")|{key:(.[0:3]|join(" ")),value:(.[3]|tonumber)})|from_entries;
    ($a|parse) as $x|($b|parse) as $y
    |[($x+$y)|keys[]|select($x[.]!=$y[.])|{object:.,before:$x[.],after:$y[.]}]' -c
}

case ${1:-} in
  one) list_one ;;
  list) list "$2" ;;
  changes) changes "$2" "$3" ;;
  *) die "usage: controllers.sh list <state home> | changes <before> <after>" ;;
esac
