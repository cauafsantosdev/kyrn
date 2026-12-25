#!/usr/bin/env bash
# Idempotent installation of the cluster foundation: CNI, storage, metrics.
# shellcheck disable=SC2154

# build_overlay <component> <upstream-manifest> KEY=value...
build_overlay() {
  local dir=$KYRN_ROOT/platform/$1 upstream=$2 work; shift 2
  work=$(mktemp -d "$STATE_DIR/.render.XXXXXX")
  cp "$upstream" "$work/upstream.yaml"
  render "$dir/kustomization.yaml" "$@" > "$work/kustomization.yaml"
  "$KYRN_BIN/kubectl" kustomize "$work"
  rm -rf "$work"
}

ensure_metrics_tls() {
  local d=$STATE_DIR/metrics-tls
  if [[ -s $d/tls.crt ]] && openssl x509 -in "$d/tls.crt" -noout -checkend 2592000 >/dev/null; then return 0; fi
  rm -rf "$d.new"; mkdir -m 700 "$d.new"
  (
    umask 077; cd "$d.new" || exit
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 825 -subj "/CN=kyrn-metrics-ca" \
      -addext basicConstraints=critical,CA:TRUE,pathlen:0 -addext keyUsage=critical,keyCertSign -keyout ca.key -out ca.crt
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=metrics-server.kube-system.svc" \
      -keyout tls.key -out tls.csr
    openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -days 825 -out tls.crt -extfile <(
      printf 'subjectAltName=DNS:metrics-server.kube-system.svc\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n')
    rm -f ca.key tls.csr   # the CA signs exactly one certificate
  ) 2>/dev/null
  rm -rf "$d"; mv "$d.new" "$d"
}

render_foundation() {  # <output-directory>
  local out=$1 tls=$STATE_DIR/metrics-tls
  build_overlay calico "$KYRN_CACHE/manifests/calico-$CALICO_VERSION.yaml" "POD_CIDR=$POD_CIDR" \
    "CALICO_DIGEST=$(image_digest "$IMAGE_CALICO")" "CALICO_NODE_DIGEST=$(image_digest "$IMAGE_CALICO_NODE")" \
    "CALICO_CNI_PLUGINS_DIGEST=$(image_digest "$IMAGE_CALICO_CNI_PLUGINS")" > "$out/10-calico.yaml"
  cp "$KYRN_ROOT/platform/namespaces.yaml" "$out/20-namespaces.yaml"
  render "$KYRN_ROOT/platform/storage/local-path.yaml" "IMAGE_BUSYBOX=$IMAGE_BUSYBOX" \
    "IMAGE_LOCAL_PATH=$IMAGE_LOCAL_PATH" > "$out/30-storage.yaml"
  build_overlay metrics-server "$KYRN_CACHE/manifests/metrics-server-$METRICS_SERVER_VERSION.yaml" \
    "METRICS_SERVER_DIGEST=$(image_digest "$IMAGE_METRICS_SERVER")" "CA_BUNDLE=$(base64 -w0 "$tls/ca.crt")" \
    "CERT_FINGERPRINT=$(sha256sum "$tls/tls.crt" | cut -c1-16)" > "$out/40-metrics-server.yaml"
}

nodes_ready() {
  [[ $(kc get nodes -o json | jq '[.items[].status.conditions[] | select(.type=="Ready" and .status=="True")] | length') \
    -eq $(expected_nodes | wc -l) ]]
}

# kind ships its own provisioner and default class. They are removed only while
# creating a cluster, before anything can depend on them, so that exactly one
# storage controller and one default class exist.
remove_kind_storage() {
  kc delete storageclass standard --ignore-not-found >/dev/null
  kc delete clusterrolebinding local-path-provisioner-bind --ignore-not-found >/dev/null
  kc delete clusterrole local-path-provisioner-role --ignore-not-found >/dev/null
  kc delete namespace local-path-storage --ignore-not-found --wait=false >/dev/null
}

install_foundation() {
  local out nodes; nodes=$(expected_nodes)
  ensure_metrics_tls
  out=$(mktemp -d "$STATE_DIR/.manifests.XXXXXX")
  render_foundation "$out"
  load_images "$nodes" "$IMAGE_CALICO" "$IMAGE_CALICO_NODE" "$IMAGE_CALICO_CNI_PLUGINS" \
    "$IMAGE_LOCAL_PATH" "$IMAGE_BUSYBOX" "$IMAGE_METRICS_SERVER"
  log "ok    pinned images present on all nodes"
  kapply "$out/10-calico.yaml"
  approve_kubelet_csrs
  wait_for 180 "all nodes Ready" nodes_ready
  rollout kube-system daemonset/calico-node
  kapply "$out/20-namespaces.yaml"
  kapply "$out/30-storage.yaml"
  kc -n kube-system create secret tls metrics-server-tls --cert="$STATE_DIR/metrics-tls/tls.crt" \
    --key="$STATE_DIR/metrics-tls/tls.key" --dry-run=client -o yaml | kapply -
  kapply "$out/40-metrics-server.yaml"
  rm -rf "$out"
  rollout kube-system deployment/calico-kube-controllers
  rollout kube-system deployment/coredns
  rollout kyrn-storage deployment/local-path-provisioner
  rollout kube-system deployment/metrics-server
  wait_for 120 "metrics API available" kc wait --for=condition=Available --timeout=1s apiservice/v1beta1.metrics.k8s.io
  wait_for 60 "single storage class" storage_is_exclusive
}

storage_is_exclusive() {
  local classes; classes=$(kc get storageclass -o name) || return 1
  [[ $classes == storageclass.storage.k8s.io/kyrn-local ]] && absent namespace local-path-storage
}
