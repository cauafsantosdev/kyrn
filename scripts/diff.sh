#!/usr/bin/env bash
# Compare live objects with the desired state.
# Exit status: 0 no drift, 1 drift, 2 the comparison could not be made.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=bootstrap/foundation.sh
source "$KYRN_ROOT/bootstrap/foundation.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
DIE_STATUS=2 VERDICT=2 out=''
trap '[[ -z $out ]] || rm -rf -- "$out"; exit "$VERDICT"' EXIT

open_instance
out=$(mktemp -d "$STATE_DIR/.manifests.XXXXXX")
render_foundation "$out"
if [[ $STACK == reference ]]; then
  reference_image
  render_workload "$out"
fi
rc=0
# Fields that somebody else took over are drift too, hence --force-conflicts.
# This is a server-side dry run and changes nothing.
report=$(KC_TIMEOUT=60s kc diff --server-side --force-conflicts --field-manager=kyrn-bootstrap -f "$out") || rc=$?
[[ -z $report ]] || printf '%s\n' "$report"
if ((rc == 0)) && [[ -z $report ]]; then VERDICT=0; log "no drift"
elif ((rc == 1)) && [[ $report == "diff "* ]]; then VERDICT=1; log "drift found"
else die "diff could not be computed (status $rc)"; fi
