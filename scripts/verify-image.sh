#!/usr/bin/env bash
# Verify a published image against the approved identity. Needs no cluster and no login.
# Usage: scripts/verify-image.sh <image>@sha256:<digest> [identity file]
# Exit status: 0 trusted, 3 refused, anything else: the check itself failed.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
(($# == 1 || $# == 2)) || die "usage: scripts/verify-image.sh <image>@sha256:<digest> [identity file]"
"$KYRN_ROOT/bootstrap/tools.sh" --publish
load_identity "${2:-$KYRN_ROOT/policies/supply-chain/identity.env}"
rc=0; verify_image "$1" || rc=$?
exit "$rc"
