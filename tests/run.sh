#!/usr/bin/env bash
# Run test groups that need no instance, one after the other, with evidence.
# Usage: tests/run.sh <group>...    for example: tests/run.sh static safety app
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=tests/evidence.sh
source "$KYRN_ROOT/tests/evidence.sh"
(($# > 0)) || die "usage: tests/run.sh <group>..."
for g in "$@"; do
  [[ $g =~ ^[a-z-]+$ && $g != run && -x $KYRN_ROOT/tests/$g.sh ]] || die "unknown test group: $g"
done
require_local_docker
evidence_open "$(IFS=-; echo "$*")" "tests/run.sh $*"
end_on_signals
rc=0
for g in "$@"; do run_group "$g" || rc=1; done
evidence_close "$rc"
exit "$EVIDENCE_STATUS"
