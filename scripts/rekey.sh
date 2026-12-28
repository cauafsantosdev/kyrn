#!/usr/bin/env bash
# Replace the sealing key: seal every secret for a new key, let the controller open
# all of them, and only then remove the old key. The passwords themselves stay the
# same. Can be repeated after an interruption.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
# shellcheck source=bootstrap/platform.sh
source "$KYRN_ROOT/bootstrap/platform.sh"
open_instance
[[ $STACK == gitops ]] || die "instance '$INSTANCE' does not use Sealed Secrets. Run: make gitops INSTANCE=$INSTANCE"
"$KYRN_ROOT/bootstrap/tools.sh"
CURRENT=$STATE_DIR/sealing NEXT=$STATE_DIR/sealing.next OLD=$STATE_DIR/sealing.old
usable() {  # <sealing directory> <words for the message>
  local problem; problem=$(sealing_problem "$1")
  [[ -z $problem ]] || die "the $2 sealing key is unusable: $problem. Nothing was changed"
}
diagnose_on_failure

if [[ ! -e $OLD ]]; then
  usable "$CURRENT" current
  problem=$(credential_problem "$STATE_DIR/credentials")
  [[ -z $problem ]] || die "the local credentials are unusable: $problem. Run: make recover-credentials INSTANCE=$INSTANCE"
  if [[ ! -e $NEXT ]]; then
    new=$(mktemp -d "$STATE_DIR/.sealing.XXXXXX")
    new_sealing_key "$new"; seal_credentials "$new" "$STATE_DIR/credentials"
    mv -T "$new" "$NEXT"
  fi
  usable "$NEXT" new
  apply_sealing_key "$NEXT"
  install_sealed_secrets "$(sealing_key_id "$CURRENT")-and-$(sealing_key_id "$NEXT")"
  apply_sealed "$NEXT"
  mv -T "$CURRENT" "$OLD"
fi
[[ ! -e $NEXT ]] || mv -T "$NEXT" "$CURRENT"

# The new key opens everything. The old one goes only after the copy is safe.
usable "$CURRENT" new
save_recovery "$CURRENT"
apply_sealing_key "$CURRENT"
remove_other_keys "$CURRENT"
install_sealed_secrets "$(sealing_key_id "$CURRENT")"
apply_sealed "$CURRENT"
rm -rf -- "$OLD"
log "sealing key $(sealing_key_id "$CURRENT") is the only one of instance '$INSTANCE'. Anything sealed for an older key no longer opens"
log "copies of older keys remain as $(recovery_dir).replaced-*; delete them when no old sealed file is needed"
