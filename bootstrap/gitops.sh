#!/usr/bin/env bash
# Hand an instance over to Argo CD. Works on a fresh foundation and on an instance
# that "make deploy" set up, and can be repeated.
#   GITOPS_REVISION=<branch, tag or commit>   default main
#   GITOPS_REPOSITORY=<https URL>             default the repository of the approved publisher
#   RECOVERY=<directory>                      sealing key and sealed secrets of a lost instance
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
# shellcheck source=bootstrap/platform.sh
source "$KYRN_ROOT/bootstrap/platform.sh"
START=$SECONDS
open_instance
"$KYRN_ROOT/bootstrap/tools.sh"
select_source
check_source
published_image
BUILD_ID=$(published_build) || die "$IMAGE_PUBLISHED cannot be read without credentials or carries no build identity. Nothing was changed"
FROM=${STACK:-an empty foundation}
SEALING=$STATE_DIR/sealing

# --- local state: nothing in the cluster changes before all of it is valid ------------
if [[ -n ${RECOVERY:-} ]]; then
  [[ $(database_exists) == no ]] || die "RECOVERY applies only to an instance without a database. Nothing was changed"
  problem=$(sealing_problem "$RECOVERY")
  [[ -z $problem ]] || die "the recovery directory is unusable: $problem. Nothing was changed"
  [[ ! -e $SEALING && ! -e $STATE_DIR/credentials ]] || die "this instance already has its own credentials. Nothing was changed"
  new=$(mktemp -d "$STATE_DIR/.sealing.XXXXXX") passwords=$(mktemp -d "$STATE_DIR/.credentials.XXXXXX")
  cp "$RECOVERY"/tls.key "$RECOVERY"/tls.crt "$RECOVERY"/*.json "$new/"; chmod 600 "$new"/*
  credentials_from_sealed "$new" "$passwords"
  problem=$(credential_problem "$passwords")
  [[ -z $problem ]] || die "the recovered credentials are unusable: $problem. Nothing was changed"
  mv -T "$passwords" "$STATE_DIR/credentials"; mv -T "$new" "$SEALING"
  log "ok    sealing key $(sealing_key_id "$SEALING") and database credentials recovered"
fi
[[ ! -e $SEALING.next && ! -e $SEALING.old ]] || die "a key change was interrupted. Run: make rekey INSTANCE=$INSTANCE"
ensure_credentials
if [[ ! -e $SEALING ]]; then
  [[ $STACK != gitops ]] || die "the sealing key of this instance is missing. Copy it back from $(recovery_dir) to $SEALING"
  new=$(mktemp -d "$STATE_DIR/.sealing.XXXXXX")
  new_sealing_key "$new"; seal_credentials "$new" "$STATE_DIR/credentials"
  mv -T "$new" "$SEALING"
fi
seal_credentials "$SEALING" "$STATE_DIR/credentials"
save_recovery "$SEALING"

# --- platform ---------------------------------------------------------------------------
diagnose_gitops() { local rc=$?; ((rc == 0)) || { diagnose; report_applications; }; exit "$rc"; }
trap diagnose_gitops EXIT
out=$(mktemp -d "$STATE_DIR/.manifests.XXXXXX")
render_platform "$out"
load_images "$(expected_workers)" "$IMAGE_SEALED_SECRETS" "$IMAGE_REDIS" "$IMAGE_ARGOCD" "$IMAGE_KYVERNO_INIT" "$IMAGE_KYVERNO" \
  "$IMAGE_ENVOY_GATEWAY" "$IMAGE_ENVOY" "$IMAGE_POSTGRES" "$IMAGE_PUBLISHED"
kapply "$out/50-namespaces.yaml"
kapply "$out/51-namespaces.yaml"
apply_sealing_key "$SEALING"
install_sealed_secrets "$(sealing_key_id "$SEALING")"
adopt_secrets
apply_sealed "$SEALING"
install_argocd "$out"

# From here on two parties could change the workload, so "make deploy" is closed first.
# shellcheck disable=SC2034  # saved through STATE_KEYS
STACK=gitops
state_save
kapply "$out/80-root.yaml"
refresh_applications root
rm -rf "$out"
wait_for "${GITOPS_TIMEOUT:-900}" "all Applications synchronized and healthy" applications_ready ||
  die "Argo CD did not finish. The instance is under its control; correct the cause and run make gitops again"
release_bootstrap_fields
release_secret_fields
remove_bootstrap_migration
wait_for 120 "gateway programmed" gateway_programmed
wait_for 60 "route accepted" route_accepted
wait_for 60 "API answers through 127.0.0.1:$HTTP_PORT with the published build" api_answers
wait_for 180 "all Applications still synchronized" applications_ready
trap - EXIT
log "Argo CD manages instance '$INSTANCE' (before: $FROM) after $((SECONDS - START))s: http://api.kyrn.localhost:$HTTP_PORT"
