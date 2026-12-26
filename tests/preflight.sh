#!/usr/bin/env bash
# A1: preflight and ownership checks against the real Docker daemon. Creates no
# cluster. Fixtures use a random name and a temporary state directory. The many
# failure cases that need a simulated daemon are in tests/safety.sh. A failure,
# Ctrl-C, SIGTERM or a closed terminal (SIGHUP) removes the fixtures.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/kubelet-csr.sh
source "$KYRN_ROOT/scripts/kubelet-csr.sh"
require_local_docker

FX=fx$(printf '%04x%04x' $RANDOM $RANDOM)
WORK=$(mktemp -d)
export KYRN_STATE_HOME=$WORK/state INSTANCE=$FX PROFILE=full HTTP_PORT=$((20000 + RANDOM % 9000))
PORT2=$((HTTP_PORT + 1)) LISTENER=''
cleanup() {
  local rc=$? id ids
  trap '' HUP INT TERM
  [[ -z $LISTENER ]] || kill "$LISTENER" 2>/dev/null || true
  # Found by the random name of this run in a label, so that a fixture is also removed
  # when the interruption came between its creation and the next line. The Docker client
  # reacts to signals even if they are ignored here. Its own session keeps a repeated
  # Ctrl-C from ending the cleanup.
  ids=$(setsid -w docker ps -aq --no-trunc --filter "label=$LABEL_PREFIX/fixture=$FX") || rc=1
  for id in $ids; do setsid -w docker rm -f -v "$id" >/dev/null || rc=1; done
  ids=$(setsid -w docker network ls -q --no-trunc --filter "label=$LABEL_PREFIX/fixture=$FX") || rc=1
  for id in $ids; do setsid -w docker network rm "$id" >/dev/null || rc=1; done
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT
# Without a terminal there is nobody to tell, and writing to it could fail.
trap 'trap "" HUP INT TERM; exit 129' HUP

# fixture <docker arguments...>: creates one labelled object and prints its ID. The
# daemon completes a creation even if its client dies, possibly after the cleanup has
# looked. A signal to the process group therefore does not reach the client, and this
# script waits for it before it cleans up.
fixture() (
  trap '' HUP INT TERM
  exec setsid -w docker "$@"
)
"$KYRN_ROOT/bootstrap/tools.sh"
"$KYRN_ROOT/tests/snapshot.sh" save "$WORK/before"

doctor=("$KYRN_ROOT/bootstrap/preflight.sh") up=("$KYRN_ROOT/bootstrap/up.sh") down=("$KYRN_ROOT/bootstrap/down.sh")

accepts() { "${doctor[@]}" >"$WORK/out" 2>&1 || { cat "$WORK/out"; return 1; }; echo "$(grep -c '^ok' "$WORK/out") checks ok"; }
check A1 "preflight accepts this host" accepts
check A1 "malformed range is rejected" refuses "invalid IPv4 range" env POD_CIDR=10.300.0.0/16 "${doctor[@]}"
check A1 "overlapping Pod and Service ranges are rejected" refuses "ranges overlap" env POD_CIDR=10.202.0.0/16 "${doctor[@]}"
bridge=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Subnet}}')
check A1 "range used by a Docker network is rejected" refuses "overlaps $bridge" env "POD_CIDR=$bridge" "${doctor[@]}"
openssl s_server -accept "127.0.0.1:$PORT2" -nocert >/dev/null 2>&1 & LISTENER=$!
port_busy() { [[ -n $(ss -Hltn "sport = :$PORT2") ]]; }
eventually 10 port_busy >/dev/null
check A1 "occupied gateway port is rejected" refuses "TCP $PORT2 is already in use" env "HTTP_PORT=$PORT2" "${doctor[@]}"
check A1 "unknown profile is rejected" refuses "unknown profile" env PROFILE=huge "${doctor[@]}"
check A1 "unsafe instance name is rejected" refuses "INSTANCE must be" env "INSTANCE=../x" "${down[@]}"

FXNET=$(fixture network create --label "$LABEL_PREFIX/fixture=$FX" "kyrn-$FX")
check A1 "preflight reports a foreign resource with the same name" refuses "without private state" "${doctor[@]}"
check A1 "creation refuses to adopt it" refuses "refusing to adopt" "${up[@]}"
check A1 "teardown refuses to remove it" refuses "without private state" "${down[@]}"

(umask 077; mkdir -p "$KYRN_STATE_HOME/instances/$FX")
printf '%s\n' "INSTANCE=$FX" PROFILE=full "CLUSTER=kyrn-$FX" "INSTANCE_ID=$(< /proc/sys/kernel/random/uuid)" "NETWORK=kyrn-$FX" \
  "HTTP_PORT=$HTTP_PORT" POD_CIDR=10.201.0.0/16 SERVICE_CIDR=10.202.0.0/16 PHASE=creating NODE_IDS= KUBE_SYSTEM_UID= \
  "CREATED_AT=$(date -u +%FT%TZ)" STACK= > "$KYRN_STATE_HOME/instances/$FX/instance.env"
chmod 600 "$KYRN_STATE_HOME/instances/$FX/instance.env"
check A1 "forged state with another ID does not grant ownership" refuses "does not carry this instance ID" env CONFIRM="$FX" "${down[@]}"
check A1 "profile mismatch is refused" refuses "has profile 'full', not 'lite'" env PROFILE=lite "${down[@]}"
FXCT=$(fixture create --network none --label "$LABEL_PREFIX/fixture=$FX" --label "io.x-k8s.kind.cluster=kyrn-$FX" --name "kyrn-$FX-control-plane" "$KIND_NODE_IMAGE")
docker network rm "$FXNET" >/dev/null
check A1 "forged state does not grant a foreign container" refuses "without the owned network" env CONFIRM="$FX" "${down[@]}"
check A1 "foreign container still exists" docker inspect -f '{{.State.Status}}' "$FXCT"
docker rm "$FXCT" >/dev/null

mv "$KYRN_STATE_HOME/instances/$FX" "$WORK/elsewhere"; ln -s "$WORK/elsewhere" "$KYRN_STATE_HOME/instances/$FX"
check A1 "symbolic link as state directory is refused" refuses "unsafe state directory" "${down[@]}"
rm "$KYRN_STATE_HOME/instances/$FX"
exec 7> "$KYRN_STATE_HOME/locks/$FX.lock"; flock 7
check A1 "concurrent operation is refused" refuses "another operation is running" "${down[@]}"
exec 7>&-
check A1 "teardown of an absent instance is harmless" "${down[@]}"

# A wrong checksum must stop acquisition. Other downloads come from the cache.
mkdir -p "$WORK/src" "$WORK/cache"
cp -R "$KYRN_ROOT/bootstrap" "$KYRN_ROOT/scripts" "$WORK/src/"
sed "s/^METRICS_SERVER_MANIFEST_SHA256=.*/METRICS_SERVER_MANIFEST_SHA256=$(printf '0%.0s' {1..64})/" "$KYRN_ROOT/versions.env" > "$WORK/src/versions.env"
cp -R "$KYRN_CACHE/downloads" "$KYRN_CACHE/manifests" "$WORK/cache/"
check A1 "artifact with a wrong checksum is rejected" refuses "checksum mismatch" env KYRN_CACHE_DIR="$WORK/cache" "$WORK/src/bootstrap/tools.sh"

# Kubelet certificate requests: one valid shape, each deviation refused.
csr() {  # <node in CN> <san> <username> <usages json>
  local req
  req=$(openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null -subj "/O=system:nodes/CN=system:node:$1" \
    -addext "subjectAltName=$2" 2>/dev/null | base64 -w0)
  jq -cn --arg r "$req" --arg u "$3" --argjson us "$4" '{spec:{signerName:"kubernetes.io/kubelet-serving",username:$u,groups:["system:nodes","system:authenticated"],usages:$us,request:$r}}'
}
SRV='["digital signature","server auth"]'
csr_is() { equals "$(csr_problem "$1" n1 10.0.0.2)" "$2"; }
check A1 "valid kubelet CSR is accepted" csr_is "$(csr n1 DNS:n1,IP:10.0.0.2 system:node:n1 "$SRV")" ""
check A1 "CSR with an extra address is refused" csr_is "$(csr n1 DNS:n1,IP:10.0.0.2,IP:10.0.0.9 system:node:n1 "$SRV")" "unexpected SANs: DNS:n1,IPAddress:10.0.0.2,IPAddress:10.0.0.9"
check A1 "CSR from another requester is refused" csr_is "$(csr n1 DNS:n1,IP:10.0.0.2 system:node:n2 "$SRV")" "unexpected requester"
check A1 "CSR for another subject is refused" csr_is "$(csr n2 DNS:n1,IP:10.0.0.2 system:node:n1 "$SRV")" "unexpected subject"
check A1 "CSR with client usage is refused" csr_is "$(csr n1 DNS:n1,IP:10.0.0.2 system:node:n1 '["client auth","server auth"]')" "unexpected key usages"

kill "$LISTENER"; LISTENER=''
check A1 "unrelated Docker objects and kubeconfig unchanged" "$KYRN_ROOT/tests/snapshot.sh" compare "$WORK/before"
