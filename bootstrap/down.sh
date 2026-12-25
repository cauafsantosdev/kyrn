#!/usr/bin/env bash
# Remove one verified instance. Safe to repeat. Never removes by name or phase.
#
#   ready      The complete identity must match: network, every node ID, API
#              endpoint, kube-system UID and the marker inside the cluster.
#   creating   An interrupted setup. Each container must be recorded or carry
#              the bind mount with this instance's random ID.
#   removing   An interrupted removal that had passed the checks above. Only
#              containers recorded at that time may remain.
#
# A stopped instance cannot prove its Kubernetes identity. OFFLINE_ID=<instance
# ID> removes it by recorded container IDs, if none of them is running.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"

select_instance
lock_instance
require_local_docker

if ! state_exists; then
  assert_no_state_dir
  collisions=$(name_collisions)
  [[ -z $collisions ]] || die "found resources without private state, not removing: $(tr '\n' ',' <<<"$collisions")"
  log "instance '$INSTANCE' does not exist; nothing to remove"
  exit 0
fi
state_load
assert_owned_docker

list_claims() {
  KC_TIMEOUT=10s kc get pvc -A -o json |
    jq -er 'if .kind=="List" then [.items[] | "\(.metadata.namespace)/\(.metadata.name) (\(.spec.resources.requests.storage))"] | join("\n") else error("unexpected answer") end'
}

# Report data that would be lost. Unknown counts as present.
claims=unknown
if [[ -n ${OFFLINE_ID:-} ]]; then
  [[ $OFFLINE_ID == "$INSTANCE_ID" ]] || die "OFFLINE_ID is not the ID of instance '$INSTANCE'; nothing was removed"
  [[ -n $NODE_IDS ]] || die "no node was recorded for this instance; OFFLINE_ID does not apply"
  ((OWNED_RUNNING == 0)) || die "nodes are running, so their identity must be checked; OFFLINE_ID does not apply"
elif [[ $PHASE == ready ]]; then
  if [[ -n $OWNED_CONTAINER_IDS ]] && ((OWNED_RUNNING == 0)); then
    die "all nodes are stopped, so the cluster identity cannot be checked; nothing was removed. To remove the recorded containers run: make down INSTANCE=$INSTANCE CONFIRM=$INSTANCE OFFLINE_ID=$INSTANCE_ID"
  fi
  assert_owned_cluster
  claims=$(list_claims) || claims=unknown
elif [[ -z $OWNED_CONTAINER_IDS ]]; then claims=''; fi
if [[ -n $claims ]]; then
  log "persistent claims that will be destroyed:"; printf '    %s\n' "${claims//$'\n'/$'\n    '}" >&2
  [[ ${CONFIRM:-} == "$INSTANCE" ]] || die "nothing was removed. To delete this data run: make down INSTANCE=$INSTANCE CONFIRM=$INSTANCE"
fi

# From here on only the recorded IDs may be removed, also by a later run.
[[ -n $NODE_IDS || -z $OWNED_CONTAINER_IDS ]] || NODE_IDS=$(paste -sd, <<<"$OWNED_CONTAINER_IDS")
# shellcheck disable=SC2034  # saved through STATE_KEYS
PHASE=removing
state_save

volumes=$(jq -r '.[].Mounts[]?|select(.Type=="volume")|.Name' <<<"$OWNED_CONTAINERS")
for id in $OWNED_CONTAINER_IDS; do
  [[ ",$NODE_IDS," == *",$id,"* ]] || die "container ${id:0:12} was not recorded; refusing to touch it"
  docker rm -f -v "$id" >/dev/null
  log "removed node $(jq -r --arg id "$id" '.[]|select(.Id==$id)|.Name|ltrimstr("/")' <<<"$OWNED_CONTAINERS")"
done
[[ -z $OWNED_NETWORK_ID ]] || { docker network rm "$OWNED_NETWORK_ID" >/dev/null; log "removed network $NETWORK"; }

remaining=$(docker volume ls -q)
for v in $volumes; do
  ! has_line "$remaining" "$v" || die "node volume $v still exists"
done
assert_owned_docker
[[ -z $OWNED_CONTAINER_IDS && -z $OWNED_NETWORK_ID ]] || die "owned resources remain after teardown"
state_remove
log "instance '$INSTANCE' removed. Kept: image cache in ${KYRN_CACHE/#$HOME/\~}, node image in Docker"
