#!/usr/bin/env bash
# G10: rebuild an instance from the sealing key of a lost one. First the sealed files
# meet a controller with another key and must stay closed. Then "make gitops" with
# the key opens them and installs everything on the empty foundation.
# Usage: INSTANCE=<name> restore.sh <recovery directory>
# The instance must be disposable and fresh from "make up".
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
for f in scripts/images.sh scripts/supply.sh bootstrap/workload.sh bootstrap/platform.sh; do
  # shellcheck disable=SC1090
  source "$KYRN_ROOT/$f"
done
LOST=$(realpath -e -- "${1:?usage: INSTANCE=<name> restore.sh <recovery directory>}")
unset EVIDENCE_DIR
evidence_open "restore-$INSTANCE" "experiments/restore.sh"
OUT=$EVIDENCE_DIR RC=1; unset EVIDENCE_DIR
W=$(mktemp -d)
trap 'rm -rf -- "$W"; EVIDENCE_DIR=$OUT evidence_close "$RC"; exit "$EVIDENCE_STATUS"' EXIT
export EVIDENCE_DIR=$OUT

# In a subshell, because the lock of the instance has to be free for "make gitops".
closed() (
  open_instance
  [[ -z $STACK && $(database_exists) == no ]] || { echo "the instance is not an empty foundation"; exit "$INCONCLUSIVE"; }
  problem=$(sealing_problem "$LOST"); [[ -z $problem ]] || { echo "the recovery directory is unusable: $problem"; exit "$INCONCLUSIVE"; }
  chmod 700 "$W"; new_sealing_key "$W"; id=$(sealing_key_id "$W")
  load_images "$(expected_workers)" "$IMAGE_SEALED_SECRETS"
  kapply "$KYRN_ROOT/policies/namespaces.yaml"; kapply "$KYRN_ROOT/platform/argocd/namespaces.yaml"
  apply_sealing_key "$W"; install_sealed_secrets "$id"
  # shellcheck disable=SC2329  # called by eventually
  stays_closed() {
    local m; m=$(kc -n "${1%/*}" get sealedsecrets.bitnami.com "${1#*/}" -o json | jq -er '.status.conditions[]|select(.type=="Synced" and .status=="False").message')
    [[ $m == *"no key could decrypt secret"* ]] && absent -n "${1%/*}" secret "${1#*/}" >/dev/null
  }
  for s in "${SEALED_SECRETS[@]}"; do kapply "$LOST/$(sealed_file "$s")"; done
  for s in "${SEALED_SECRETS[@]}"; do eventually 60 stays_closed "$s" || { echo "$s did not stay closed"; exit 1; }; done
  # Back to the empty foundation.
  render_sealed_secrets "$id" > "$W/controller.yaml"
  KC_TIMEOUT=0 kc delete -f "$W/controller.yaml" --wait=true --timeout=120s >/dev/null
  KC_TIMEOUT=0 kc delete -f "$KYRN_ROOT/platform/argocd/namespaces.yaml" -f "$KYRN_ROOT/policies/namespaces.yaml" --wait=true --timeout=120s >/dev/null
  echo "${#SEALED_SECRETS[@]} sealed secrets stayed closed: no key could decrypt secret"
)
fingerprints() {  # of the passwords, never the values
  local s; for s in "${SEALED_SECRETS[@]}"; do unseal "$1" < "$1/$(sealed_file "$s")" | secret_data; done | sha256sum
}
live() (view_instance; for s in "${SEALED_SECRETS[@]}"; do kc -n "${s%/*}" get secret "${s#*/}" -o json | secret_data; done | sha256sum)

check G10 "with another key the sealed secrets of the lost instance stay closed" quietly "$OUT/closed.log" closed
check G10 "make gitops with the key succeeds on the empty foundation" quietly "$OUT/gitops.log" env RECOVERY="$LOST" "$KYRN_ROOT/bootstrap/gitops.sh"
check G10 "the cluster holds the passwords of the lost instance" yields "$(fingerprints "$LOST")" live
again() { refuses "RECOVERY applies only to an instance without a database" env RECOVERY="$LOST" "$KYRN_ROOT/bootstrap/gitops.sh"; }
check G10 "a second recovery into the same instance is refused" again
RC=0
