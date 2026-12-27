#!/usr/bin/env bash
# Deploy the gateway and the reference workload to an existing instance.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
START=$SECONDS
open_instance
[[ $STACK != gitops ]] || die "Argo CD manages the workload of instance '$INSTANCE'. Nothing was changed. Change Git instead, or run: make gitops INSTANCE=$INSTANCE"
"$KYRN_ROOT/bootstrap/tools.sh"
diagnose_on_failure
install_workload
# shellcheck disable=SC2034  # saved through STATE_KEYS
STACK=reference
state_save
log "reference workload is ready on instance '$INSTANCE' after $((SECONDS - START))s: http://api.kyrn.localhost:$HTTP_PORT"
