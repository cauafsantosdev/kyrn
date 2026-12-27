#!/usr/bin/env bash
# Digest-verified image archives, shared by all instances of this checkout.
# shellcheck disable=SC2154
IMAGE_CACHE=$KYRN_CACHE/images

# Pull one platform manifest as an OCI layout. crane verifies every digest.
cache_image() {
  local ref=$1 digest out tmp
  digest=$(image_digest "$ref"); out=$IMAGE_CACHE/${digest#sha256:}.tar
  [[ -s $out ]] && return 0
  mkdir -p "$IMAGE_CACHE"
  tmp=$(mktemp -d "$IMAGE_CACHE/.pull.XXXXXX")
  if ! timeout 600 "$KYRN_BIN/crane" pull --format=oci "$(image_repo "$ref")@$digest" "$tmp/layout" 2> "$tmp/err"; then
    tail -3 "$tmp/err" >&2; rm -rf "$tmp"; log "could not pull $ref"; return 1
  fi
  tar -C "$tmp/layout" -cf "$tmp/image.tar" . && mv -f "$tmp/image.tar" "$out"
  rm -rf "$tmp"
  log "cached $ref"
}

cache_images() {
  local ref pids=()
  for ref in "$@"; do cache_image "$ref" & pids+=($!); done
  wait_all "${pids[@]}"
}

node_has_image() { docker exec "$1" crictl inspecti -q "$2" >/dev/null 2>&1; }

load_image_on_node() {
  local node=$1 ref=$2 digest name i
  digest=$(image_digest "$ref"); name=$(image_repo "$ref")@$digest
  node_has_image "$node" "$name" && return 0
  docker exec -i "$node" ctr -n k8s.io images import --digests --base-name "$(image_repo "$ref")" - \
    < "$IMAGE_CACHE/${digest#sha256:}.tar" >/dev/null || { log "import failed on $node: $ref"; return 1; }
  # The CRI image index follows containerd events and lags slightly behind.
  for ((i = 0; i < 50; i++)); do node_has_image "$node" "$name" && return 0; sleep 0.2; done
  log "digest not present on $node after import: $ref"; return 1
}

# load_images <newline-separated nodes> <ref...>
# One import at a time. All nodes share one disk with etcd, which loses its leader
# when a sync takes too long.
load_images() {
  local nodes=$1 node ref; shift
  cache_images "$@" || die "image acquisition failed"
  for ref in "$@"; do
    for node in $nodes; do load_image_on_node "$node" "$ref" || die "image loading failed"; done
  done
}
