#!/usr/bin/env bash
# Create an instance, or reconcile an existing one that Kyrn owns.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=clusters/profiles.sh
source "$KYRN_ROOT/clusters/profiles.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=scripts/kubelet-csr.sh
source "$KYRN_ROOT/scripts/kubelet-csr.sh"
# shellcheck source=bootstrap/foundation.sh
source "$KYRN_ROOT/bootstrap/foundation.sh"

START=$SECONDS
select_instance
lock_instance
require_local_docker

# Docker assigns the node subnet, which avoids its own networks and host routes.
check_node_subnet() {
  local subnet range
  subnet=$(docker network inspect "$1" | jq -er '[.[0].IPAM.Config[].Subnet|select(contains(":")|not)] | if length==1 then .[0] else error("no single IPv4 subnet") end')
  valid_cidr "$subnet" 8 30 || die "Docker reported an unusable node subnet: $subnet"
  for range in "$POD_CIDR" "$SERVICE_CIDR"; do
    if cidr_overlap "$range" "$subnet"; then die "node subnet $subnet overlaps $range"; fi
  done
}

# The first write to the cluster is the ownership marker. It happens only after
# the kubeconfig was bound to the container that this run created and recorded.
establish_identity() {
  local uid
  assert_owned_docker
  [[ $(wc -w <<<"$OWNED_CONTAINER_IDS") -eq $(expected_count) ]] || die "kind did not create the expected number of nodes"
  NODE_IDS=$(paste -sd, <<<"$OWNED_CONTAINER_IDS")
  state_save
  assert_endpoint
  wait_for 90 "API server" kc get --raw /readyz
  uid=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}')
  absent -n kube-system configmap kyrn-instance >/dev/null || die "the new cluster already carries an ownership marker"
  KUBE_SYSTEM_UID=$uid
  state_save
  assert_owned_docker
  assert_endpoint
  kc -n kube-system create configmap kyrn-instance --from-literal=instance-id="$INSTANCE_ID" \
    --from-literal=profile="$PROFILE" >/dev/null
  assert_owned_cluster
}

create_cluster() {
  local config created confirmed i
  "$KYRN_ROOT/bootstrap/preflight.sh" >&2
  instance_defaults
  profile_settings "$PROFILE"
  INSTANCE_ID=$(< /proc/sys/kernel/random/uuid)
  # shellcheck disable=SC2034  # saved through STATE_KEYS
  NODE_IDS='' KUBE_SYSTEM_UID='' PHASE=creating STACK='' CREATED_AT=$(date -u +%FT%TZ)
  # State is written first: whatever an interruption leaves behind is attributable.
  state_create
  mkdir -m 700 "$OWNER_DIR"

  created=$(docker network create --label "$LABEL_PREFIX/instance-id=$INSTANCE_ID" --label "$LABEL_PREFIX/managed=true" \
    --opt com.docker.network.bridge.enable_ip_masquerade=true "$NETWORK")
  confirmed=$(owned_network_id)
  [[ -n $created && $confirmed == "$created" ]] || die "network ownership could not be confirmed"
  check_node_subnet "$created"

  config=$STATE_DIR/kind.yaml
  render "$KYRN_ROOT/clusters/kind.yaml.tmpl" "CLUSTER=$CLUSTER" "POD_CIDR=$POD_CIDR" "SERVICE_CIDR=$SERVICE_CIDR" \
    "NODE_IMAGE=$KIND_NODE_IMAGE" "GATEWAY_NODEPORT=$GATEWAY_NODEPORT" "HTTP_PORT=$HTTP_PORT" "OWNER_DIR=$OWNER_DIR" > "$config"
  for ((i = 0; i < WORKERS; i++)); do
    printf '  - role: worker\n    image: %s\n    extraMounts:\n      - {hostPath: "%s", containerPath: /kyrn-owner, readOnly: true}\n' \
      "$KIND_NODE_IMAGE" "$OWNER_DIR" >> "$config"
  done
  cache_images "$IMAGE_CALICO" "$IMAGE_CALICO_NODE" "$IMAGE_CALICO_CNI_PLUGINS" "$IMAGE_LOCAL_PATH" \
    "$IMAGE_BUSYBOX" "$IMAGE_METRICS_SERVER" || die "image acquisition failed"

  log "creating $CLUSTER ($PROFILE); nodes stay NotReady until the CNI is installed"
  (umask 077; KIND_EXPERIMENTAL_DOCKER_NETWORK="$NETWORK" "$KYRN_BIN/kind" create cluster \
    --config "$config" --kubeconfig "$KCFG" --wait 0s --retain -q) || {
      log "kind failed. Partial nodes are kept for diagnosis. Remove them with: make down INSTANCE=$INSTANCE CONFIRM=$INSTANCE"; exit 1; }
  establish_identity
  remove_kind_storage
}

if state_exists; then
  require_ready
  "$KYRN_ROOT/bootstrap/tools.sh"
  log "reconciling existing instance '$INSTANCE' ($PROFILE)"
else
  assert_no_state_dir
  collisions=$(name_collisions)
  [[ -z $collisions ]] || die "refusing to adopt resources without private state: $(tr '\n' ',' <<<"$collisions")"
  "$KYRN_ROOT/bootstrap/tools.sh"
  create_cluster
fi

diagnose_on_failure
install_foundation
PHASE=ready
state_save
log "instance '$INSTANCE' ($PROFILE) is ready after $((SECONDS - START))s"
