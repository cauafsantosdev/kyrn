#!/usr/bin/env bash
# Shared helpers. Sourced by every entry point, never executed directly.
# shellcheck disable=SC2034  # variables are consumed by the sourcing scripts

set -Eeuo pipefail
shopt -s inherit_errexit

KYRN_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
KYRN_CACHE=${KYRN_CACHE_DIR:-$KYRN_ROOT/.cache}
KYRN_BIN=$KYRN_CACHE/bin
LABEL_PREFIX=kyrn.local
GATEWAY_NODEPORT=30080
DIE_STATUS=1

# The caller's context is never read or written. Every kubectl, kind and helm
# call receives an explicit file; this default makes an omission harmless.
export KUBECONFIG=/dev/null
# kubectl would otherwise cache API responses in ~/.kube. Selecting an instance
# moves the cache into its private state, which teardown removes.
export KUBECACHEDIR=$KYRN_CACHE/kube

log()  { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
warn() { log "WARN  $*"; }
die()  { log "ERROR $*"; exit "$DIE_STATUS"; }

on_err() {
  local rc=$? line=${BASH_LINENO[0]} src=${BASH_SOURCE[1]:-main}
  log "ERROR ${src#"$KYRN_ROOT"/}:$line exited with status $rc"
}
trap on_err ERR

# Stop background work before leaving. Children that outlive this process keep
# the instance lock (see lock_instance), so nothing can overtake them.
on_signal() {
  local pids
  trap '' INT TERM
  log "interrupted, stopping"
  pids=$(jobs -p)
  # shellcheck disable=SC2086  # one word per process
  [[ -z $pids ]] || kill $pids 2>/dev/null || true
  wait || true
  exit "$1"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# parse_kv <file> <associative array>: read KEY=value lines as data. Nothing is
# evaluated and no shell variable is assigned. A repeated key is an error.
parse_kv() {
  local file=$1 line key; local -n kv=$2
  [[ -f $file && ! -L $file ]] || die "not a regular file: $file"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9_.:/@,+\ -]*)$ ]] || die "malformed line in ${file##*/}"
    key=${BASH_REMATCH[1]}
    [[ ! -v kv[$key] ]] || die "duplicate key '$key' in ${file##*/}"
    # shellcheck disable=SC2004  # an associative array needs the expansion
    kv[$key]=${BASH_REMATCH[2]}
  done < "$file"
}

# The version inventory may only define names of its own kind.
load_versions() {
  local -A versions=(); local k
  parse_kv "$KYRN_ROOT/versions.env" versions
  for k in "${!versions[@]}"; do
    [[ $k =~ ^((IMAGE|CHART)_[A-Z_]+|KIND_NODE_IMAGE|[A-Z_]+_(VERSION|SHA256|URL|COMMIT))$ ]] ||
      die "unexpected key '$k' in versions.env"
    printf -v "$k" '%s' "${versions[$k]}"
  done
}
load_versions

require_cmd() {
  local c missing=()
  for c in "$@"; do command -v "$c" >/dev/null || missing+=("$c"); done
  ((${#missing[@]} == 0)) || die "missing required commands: ${missing[*]}"
}

# Milliseconds of a clock that is never adjusted. Use it for every duration.
mono_ms() { local up _; read -r up _ < /proc/uptime; echo $((10#${up/./} * 10)); }

# wait_for <seconds> <description> <command...>: bounded polling.
wait_for() {
  local limit=$1 what=$2 start=$SECONDS; shift 2
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS - start >= limit)); then
      log "timed out after ${limit}s waiting for $what"
      return 1
    fi
    sleep 1
  done
  log "ok    $what ($((SECONDS - start))s)"
}

# Run background jobs and fail if any of them failed.
wait_all() {
  local pid rc=0
  for pid in "$@"; do wait "$pid" || rc=1; done
  return "$rc"
}

# has_line <text> <line>: exact match without a pipeline whose status could lie.
has_line() { [[ $'\n'$1$'\n' == *$'\n'"$2"$'\n'* ]]; }

# --- IPv4 ranges --------------------------------------------------------------

ip_to_int() {
  local IFS=. a b c d; read -r a b c d <<<"$1"
  echo $(((10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d))
}
# valid_cidr <range> [shortest prefix] [longest prefix]
valid_cidr() {
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] || return 1
  local i; for i in 1 2 3 4; do ((10#${BASH_REMATCH[i]} <= 255)) || return 1; done
  ((10#${BASH_REMATCH[5]} >= ${2:-8} && 10#${BASH_REMATCH[5]} <= ${3:-24}))
}
cidr_overlap() {
  local n1=$((10#${1#*/})) n2=$((10#${2#*/})) n mask a b
  n=$((n1 < n2 ? n1 : n2))
  mask=$((n == 0 ? 0 : (0xffffffff << (32 - n)) & 0xffffffff))
  a=$(ip_to_int "${1%/*}") b=$(ip_to_int "${2%/*}")
  (((a & mask) == (b & mask)))
}

# --- local Docker daemon --------------------------------------------------------

# Resolve the endpoint Docker would really use (DOCKER_HOST, DOCKER_CONTEXT or
# the selected context), require it to be this machine, and pin it so that every
# later command and child process talks to the daemon that was checked.
require_local_docker() {
  local endpoint info problem
  endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) ||
    die "the selected Docker context cannot be inspected"
  [[ $endpoint == unix:///* && $endpoint != *$'\n'* && -S ${endpoint#unix://} ]] ||
    die "the Docker endpoint is not a local socket (${endpoint%%:*}); refusing to use it"
  export DOCKER_HOST=$endpoint BUILDX_BUILDER=default KIND_EXPERIMENTAL_PROVIDER=docker
  unset DOCKER_CONTEXT
  info=$(timeout 15 docker info --format '{{json .}}' 2>/dev/null) || die "the Docker daemon is not reachable by this user"
  problem=$(jq -rn --arg host "$(uname -n)" --arg kernel "$(uname -r)" 'input |
    if (.ServerVersion // "") == "" or ((.ServerErrors // []) | length > 0) then "the Docker daemon is not reachable by this user"
    elif .Name != $host or .KernelVersion != $kernel then "the Docker daemon does not run on this machine; refusing to use it"
    else "" end' <<<"$info") || die "the Docker daemon returned an unusable description"
  [[ -z $problem ]] || die "$problem"
  DOCKER_INFO=$info
}

# --- instance identity and state ---------------------------------------------

# The only keys a state file may contain, all of them required. Paths are not
# among them: they are derived from the instance name and cannot be changed.
STATE_KEYS=(INSTANCE PROFILE CLUSTER INSTANCE_ID NETWORK HTTP_PORT POD_CIDR SERVICE_CIDR
  PHASE NODE_IDS KUBE_SYSTEM_UID CREATED_AT STACK)
UUID_RE='^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$'

# Parents of the state root may be symbolic links (some systems link /home),
# so they are resolved once. The root itself must be a real directory.
resolve_state_root() {
  local p=${KYRN_STATE_HOME:-${XDG_STATE_HOME:-$HOME/.local/state}/kyrn}
  [[ $p =~ ^/[A-Za-z0-9._@+-]+(/[A-Za-z0-9._@+-]+)+$ && $p/ != */../* && $p/ != */./* ]] ||
    die "unsafe state home: an absolute, normalized path without special characters is required"
  KYRN_STATE_ROOT=$(realpath -m -- "${p%/*}")/${p##*/}
}
resolve_state_root

select_instance() {
  REQUESTED_PROFILE=${PROFILE:-}
  INSTANCE=${INSTANCE:-dev}
  [[ $INSTANCE =~ ^[a-z][a-z0-9-]{0,18}[a-z0-9]$ ]] ||
    die "INSTANCE must be 2-20 characters of a-z, 0-9 and '-', starting with a letter"
  CLUSTER=kyrn-$INSTANCE
  NETWORK=kyrn-$INSTANCE
  STATE_DIR=$KYRN_STATE_ROOT/instances/$INSTANCE
  STATE_FILE=$STATE_DIR/instance.env
  KCFG=$STATE_DIR/kubeconfig
  KCTX=kind-$CLUSTER
  export KUBECACHEDIR=$STATE_DIR/kube-cache
  readonly INSTANCE CLUSTER NETWORK KYRN_STATE_ROOT STATE_DIR STATE_FILE KCFG KCTX
}

# Real, private directory of this user. Nothing is created here.
assert_private_dir() {
  [[ -d $1 && ! -L $1 && -O $1 ]] || die "unsafe state directory: $1"
  [[ $(stat -c %a -- "$1") == 700 ]] || die "unsafe state directory: $1 must have mode 700"
}

assert_state_dir() {
  assert_private_dir "$KYRN_STATE_ROOT"
  assert_private_dir "$KYRN_STATE_ROOT/instances"
  assert_private_dir "$STATE_DIR"
  [[ $(realpath -- "$STATE_DIR") == "$KYRN_STATE_ROOT/instances/$INSTANCE" ]] || die "unsafe state directory: $STATE_DIR"
}

prepare_state_root() {
  local d
  for d in "$KYRN_STATE_ROOT" "$KYRN_STATE_ROOT/instances" "$KYRN_STATE_ROOT/locks"; do
    [[ ! -L $d ]] || die "refusing to use a symbolic link as state directory: $d"
    (umask 077; mkdir -p "$d")
    assert_private_dir "$d"
  done
}

# One mutating operation per instance. The lock belongs to an open file that
# children inherit on purpose: a nested entry point recognizes it and continues,
# and a child that survives an interrupted parent keeps everyone else out until
# it has finished. Locking an inherited descriptor again is a no-op for its
# holders and fails for anybody else, so the variable itself is not trusted.
lock_instance() {
  local path=$KYRN_STATE_ROOT/locks/$INSTANCE.lock
  prepare_state_root
  if ! [[ ${KYRN_LOCK_FD:-} =~ ^[0-9]+$ && $(readlink "/proc/self/fd/$KYRN_LOCK_FD" || true) == "$path" ]]; then
    [[ ! -L $path && (! -e $path || (-f $path && -O $path)) ]] || die "unsafe lock file: $path"
    exec {KYRN_LOCK_FD}>> "$path"
  fi
  flock -n "$KYRN_LOCK_FD" || die "another operation is running on instance '$INSTANCE'"
  [[ /proc/self/fd/$KYRN_LOCK_FD -ef $path ]] || die "unsafe lock file: $path was replaced"
  export KYRN_LOCK_FD
}

state_exists() { [[ -e $STATE_FILE || -L $STATE_FILE ]]; }
# Without a state file there must be no directory either, not even a dead link.
assert_no_state_dir() {
  [[ ! -e $STATE_DIR && ! -L $STATE_DIR ]] || die "unsafe state directory: $STATE_DIR exists without a valid state"
}

# Validate every field and the combinations a phase allows. Prints the problem.
state_problem() {  # <associative array>
  local -n s=$1; local k ids nodes
  for k in "${STATE_KEYS[@]}"; do [[ -v s[$k] ]] || { echo "has no $k"; return; }; done
  for k in "${!s[@]}"; do [[ " ${STATE_KEYS[*]} " == *" $k "* ]] || { echo "has the unexpected key $k"; return; }; done
  [[ ${s[INSTANCE]} == "$INSTANCE" && ${s[CLUSTER]} == "$CLUSTER" && ${s[NETWORK]} == "$NETWORK" ]] ||
    { echo "does not describe instance '$INSTANCE'"; return; }
  [[ ${s[INSTANCE_ID]} =~ $UUID_RE ]] || { echo "has no valid instance ID"; return; }
  [[ ${s[PROFILE]} == lite || ${s[PROFILE]} == full ]] || { echo "has an unknown profile"; return; }
  [[ ${s[HTTP_PORT]} =~ ^[1-9][0-9]{3,4}$ && ${s[HTTP_PORT]} -ge 1024 && ${s[HTTP_PORT]} -le 65535 ]] || { echo "has an invalid port"; return; }
  for k in POD_CIDR SERVICE_CIDR; do valid_cidr "${s[$k]}" || { echo "has an invalid $k"; return; }; done
  [[ ${s[CREATED_AT]} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] || { echo "has an invalid creation time"; return; }
  [[ ${s[NODE_IDS]} =~ ^([0-9a-f]{64}(,[0-9a-f]{64})*)?$ ]] || { echo "has invalid node IDs"; return; }
  [[ -z ${s[KUBE_SYSTEM_UID]} || ${s[KUBE_SYSTEM_UID]} =~ $UUID_RE ]] || { echo "has an invalid cluster UID"; return; }
  [[ -z ${s[STACK]} || ${s[STACK]} == reference || ${s[STACK]} == gitops ]] || { echo "names an unknown stack"; return; }
  ids=$(tr ',' '\n' <<<"${s[NODE_IDS]}" | sort | uniq | sed '/^$/d' | wc -l)
  [[ -z ${s[NODE_IDS]} ]] || (($(tr -cd ',' <<<"${s[NODE_IDS]}" | wc -c) + 1 == ids)) || { echo "repeats a node ID"; return; }
  nodes=2; [[ ${s[PROFILE]} == lite ]] || nodes=3
  ((ids <= nodes)) || { echo "lists too many nodes"; return; }
  [[ -z ${s[KUBE_SYSTEM_UID]} || $ids -gt 0 ]] || { echo "has a cluster UID without nodes"; return; }
  case ${s[PHASE]} in
    creating) [[ -z ${s[STACK]} ]] || echo "combines phase 'creating' with a deployed stack" ;;
    ready) [[ $ids -eq $nodes && -n ${s[KUBE_SYSTEM_UID]} ]] || echo "claims phase 'ready' without a complete identity" ;;
    removing) ;;
    *) echo "has an unknown phase" ;;
  esac
}

state_load() {
  local -A st=(); local k problem
  assert_state_dir
  [[ -f $STATE_FILE && ! -L $STATE_FILE && -O $STATE_FILE && $(stat -c '%a %h' -- "$STATE_FILE") == "600 1" ]] ||
    die "unsafe state file: $STATE_FILE"
  parse_kv "$STATE_FILE" st
  problem=$(state_problem st)
  [[ -z $problem ]] || die "state file $problem"
  for k in PROFILE INSTANCE_ID HTTP_PORT POD_CIDR SERVICE_CIDR PHASE NODE_IDS KUBE_SYSTEM_UID CREATED_AT STACK; do
    printf -v "$k" '%s' "${st[$k]}"
  done
  # Bind-mounted into every node when it is created, see bootstrap/up.sh.
  OWNER_DIR=$STATE_DIR/owner-$INSTANCE_ID
  if [[ -n $REQUESTED_PROFILE && $REQUESTED_PROFILE != "$PROFILE" ]]; then
    die "instance '$INSTANCE' has profile '$PROFILE', not '$REQUESTED_PROFILE'"
  fi
}

write_state_file() {  # <directory>
  local -A st=(); local tmp k problem
  for k in "${STATE_KEYS[@]}"; do st[$k]=${!k:-}; done
  problem=$(state_problem st)
  [[ -z $problem ]] || die "refusing to save a state that $problem"
  tmp=$(mktemp "$1/.instance.XXXXXX")
  for k in "${STATE_KEYS[@]}"; do printf '%s=%s\n' "$k" "${st[$k]}"; done > "$tmp"
  chmod 600 "$tmp"
  mv -fT "$tmp" "$1/instance.env"
}

# The directory appears together with a valid state file, or not at all.
state_create() {
  local new
  assert_no_state_dir
  new=$(mktemp -d "$KYRN_STATE_ROOT/instances/.new.XXXXXX")
  write_state_file "$new"
  mv -T "$new" "$STATE_DIR"
  OWNER_DIR=$STATE_DIR/owner-$INSTANCE_ID
  assert_state_dir
}

state_save() { assert_state_dir; write_state_file "$STATE_DIR"; }

# The destination is validated again and removed relative to its real parent.
state_remove() {
  assert_state_dir
  (
    cd -P -- "$KYRN_STATE_ROOT/instances"
    [[ $PWD == "$KYRN_STATE_ROOT/instances" && -d $INSTANCE && ! -L $INSTANCE ]] || exit 1
    rm -rf --one-file-system -- "./$INSTANCE"
  ) || die "private state could not be removed safely: $STATE_DIR"
}

expected_nodes() {
  printf '%s\n' "$CLUSTER-control-plane" "$CLUSTER-worker"
  if [[ $PROFILE == full ]]; then printf '%s\n' "$CLUSTER-worker2"; fi
}
expected_count() { if [[ $PROFILE == full ]]; then echo 3; else echo 2; fi; }
is_expected_node() { local n; for n in $(expected_nodes); do [[ $n == "$1" ]] && return 0; done; return 1; }
expected_workers() { expected_nodes | tail -n +2; }

# --- ownership ----------------------------------------------------------------
# A resource name proves nothing. Ownership is established by the random
# instance ID that Kyrn stored in private state before creating anything and
# attached to the Docker network, plus the recorded node container IDs. Until
# the IDs are recorded, a node is recognized by a read-only bind mount of a
# directory whose path contains that random ID.
# Always assign these results to a variable before testing them: a failed Docker
# command must stop the caller and never read as "nothing found".

cluster_containers() {
  docker ps -aq --no-trunc --filter "label=io.x-k8s.kind.cluster=$CLUSTER"
}

owned_network_id() {
  docker network ls -q --no-trunc --filter "label=$LABEL_PREFIX/instance-id=$INSTANCE_ID"
}

network_names() {
  local names; names=$(docker network ls --format '{{.Name}}')
  # Docker always has its built-in networks.
  [[ -n $names ]] || die "Docker reported no networks at all; its answers cannot be trusted"
  printf '%s\n' "$names"
}

name_collisions() {
  local nets names ids n
  nets=$(network_names)
  names=$(docker ps -a --format '{{.Names}}')
  ids=$(cluster_containers)
  if has_line "$nets" "$NETWORK"; then echo "network $NETWORK"; fi
  for n in $names; do [[ ! $n =~ ^$CLUSTER-(control-plane|worker)[0-9]*$ ]] || echo "container $n"; done
  for n in $ids; do echo "kind container $n"; done
}

# Print why a set of inspected containers may not be treated as nodes of this
# instance. Input is the JSON of docker inspect.
node_problem() {  # <network ID>
  jq -r --arg names "$(expected_nodes)" --arg net "$NETWORK" --arg netid "$1" --arg ids "$NODE_IDS" --arg owner "$OWNER_DIR" --arg cluster "$CLUSTER" '
    ($names|split("\n")) as $want | ($ids|if .=="" then [] else split(",") end) as $recorded
    | [.[] | .Id as $id | (.Name|ltrimstr("/")) as $n
      | if ($want|index($n))==null then "unexpected container \u0027\($n)\u0027 in cluster \($cluster)"
        elif .Config.Labels["io.x-k8s.kind.cluster"]!=$cluster then "container \u0027\($n)\u0027 is not a node of \($cluster)"
        elif (.NetworkSettings.Networks|keys)!=[$net] or .HostConfig.NetworkMode!=$net
          or ((.NetworkSettings.Networks[$net].NetworkID // "") as $x | $x!="" and $x!=$netid)
          then "container \u0027\($n)\u0027 is not attached exclusively to the owned network"
        elif ($recorded|length)>0 then (if ($recorded|index($id)) then empty else "container \u0027\($n)\u0027 is not the one recorded for this instance" end)
        elif any(.Mounts[]?; .Type=="bind" and .Source==$owner and .Destination=="/kyrn-owner") then empty
        else "container \u0027\($n)\u0027 cannot be attributed to this instance" end]
    | first // ""'
}

assert_owned_docker() {
  local net name ids attached json='[]' id problem names
  net=$(owned_network_id)
  (($(wc -w <<<"$net") <= 1)) || die "more than one network carries this instance ID"
  ids=$(cluster_containers)
  if [[ -n $net ]]; then
    name=$(docker network inspect "$net" | jq -er '.[0].Name')
    [[ $name == "$NETWORK" ]] || die "owned network has an unexpected name: $name"
    attached=$(docker ps -aq --no-trunc --filter "network=$net")
    for id in $attached; do
      has_line "$ids" "$id" || die "container ${id:0:12} uses the owned network but is not a node; refusing to touch it"
    done
  else
    names=$(network_names)
    ! has_line "$names" "$NETWORK" ||
      die "network '$NETWORK' exists but does not carry this instance ID; refusing to touch it"
    [[ -z $ids ]] || die "containers of $CLUSTER exist without the owned network; refusing to touch them"
  fi
  if [[ -n $ids ]]; then
    # shellcheck disable=SC2086  # one word per container
    json=$(docker inspect $ids)
    [[ $(jq -r 'length' <<<"$json") == $(wc -w <<<"$ids") ]] || die "Docker returned an incomplete inspection"
    problem=$(node_problem "$net" <<<"$json")
    [[ -z $problem ]] || die "$problem; refusing to touch it"
  fi
  OWNED_NETWORK_ID=$net
  OWNED_CONTAINER_IDS=$ids
  OWNED_CONTAINERS=$json
  OWNED_RUNNING=$(jq -r '[.[]|select(.State.Status!="exited" and .State.Status!="created" and .State.Status!="dead")]|length' <<<"$json")
}

kc() {
  "$KYRN_BIN/kubectl" --kubeconfig="$KCFG" --context="$KCTX" --request-timeout="${KC_TIMEOUT:-30s}" "$@"
}
# "kubectl wait" fails at once if a definition is so new that it has no conditions yet.
crds_established() { KC_TIMEOUT=0 wait_for 60 "$# resource definitions established" kc wait --for=condition=Established --timeout=5s "$@"; }

# absent <kubectl get arguments>: succeed only if the API server itself answers
# NotFound. An unreachable server, an expired login or an empty answer fails.
absent() {
  local out rc=0
  out=$(kc get "$@" -o name 2>&1) || rc=$?
  ((rc != 0)) || { echo "not absent: '$out'"; return 1; }
  [[ $out =~ ^Error\ from\ server\ \(NotFound\):\ [a-z0-9.]+\ \"[^\"]+\"\ not\ found$ ]] || { echo "lookup failed: $out"; return 2; }
  echo "NotFound"
}

# Bind the kubeconfig to the recorded control-plane container: one cluster, one
# context, the loopback port of that container and the CA inside it.
assert_endpoint() {
  local config server port cp state ca
  [[ -f $KCFG && ! -L $KCFG && -O $KCFG ]] || die "private kubeconfig is missing or unsafe: $KCFG"
  [[ $(stat -c '%a %h' -- "$KCFG") == "600 1" ]] || die "private kubeconfig must have mode 600"
  config=$("$KYRN_BIN/kubectl" --kubeconfig="$KCFG" config view --raw -o json)
  server=$(jq -r --arg c "$KCTX" '
    if (.clusters|length)==1 and (.contexts|length)==1 and (.users|length)==1 and .contexts[0].name==$c
      and .contexts[0].context.cluster==.clusters[0].name and .contexts[0].context.user==.users[0].name
      and (.clusters[0].cluster|keys)==["certificate-authority-data","server"]
      and (.users[0].user|keys)==["client-certificate-data","client-key-data"]
    then .clusters[0].cluster.server else "" end' <<<"$config")
  [[ -n $server ]] || die "kubeconfig does not have the single, plain context $KCTX"
  cp=$(docker ps -q --no-trunc --filter "name=^/$CLUSTER-control-plane$")
  [[ $cp =~ ^[0-9a-f]{64}$ && ",$NODE_IDS," == *",$cp,"* ]] || die "recorded control plane is not running"
  state=$(docker inspect "$cp")
  port=$(jq -r '.[0].NetworkSettings.Ports["6443/tcp"] | if length==1 and .[0].HostIp=="127.0.0.1" then .[0].HostPort else "" end' <<<"$state")
  [[ $port =~ ^[0-9]+$ && $server == "https://127.0.0.1:$port" ]] ||
    die "kubeconfig endpoint '$server' is not the owned control plane (127.0.0.1:$port)"
  ca=$(docker exec "$cp" cat /etc/kubernetes/pki/ca.crt)
  [[ -n $ca && $ca == "$(jq -r '.clusters[0].cluster["certificate-authority-data"]|@base64d' <<<"$config")" ]] ||
    die "kubeconfig does not trust the certificate authority of the owned control plane"
}

assert_owned_cluster() {
  local uid marker
  assert_owned_docker
  [[ $(wc -w <<<"$OWNED_CONTAINER_IDS") -eq $(expected_count) ]] ||
    die "instance '$INSTANCE' does not have the expected number of nodes"
  assert_endpoint
  uid=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}') || die "API server is unreachable"
  [[ -n $KUBE_SYSTEM_UID && $uid == "$KUBE_SYSTEM_UID" ]] || die "cluster identity does not match private state"
  marker=$(kc -n kube-system get configmap kyrn-instance -o jsonpath='{.data.instance-id} {.data.profile}') ||
    die "in-cluster ownership marker cannot be read"
  [[ $marker == "$INSTANCE_ID $PROFILE" ]] || die "in-cluster ownership marker does not match private state"
}

require_ready() {
  state_exists || assert_no_state_dir
  state_exists || die "instance '$INSTANCE' does not exist (no private state). Run: make up INSTANCE=$INSTANCE"
  state_load
  [[ $PHASE == ready ]] || die "instance '$INSTANCE' is in phase '$PHASE'. Run: make down INSTANCE=$INSTANCE"
  assert_owned_cluster
}

# Common start of every operation on an existing instance. The lock comes first,
# so the identity that is verified is the one that is used.
open_instance() {
  select_instance
  lock_instance
  require_local_docker
  require_ready
}

# The same checks without the lock, for commands that only read.
view_instance() {
  select_instance
  require_local_docker
  require_ready
}

# --- rendering and applying ---------------------------------------------------

# render <template> KEY=value...: replace @@KEY@@ and reject leftovers.
render() {
  local text pair; text=$(< "$1"); shift
  for pair in "$@"; do text=${text//"@@${pair%%=*}@@"/"${pair#*=}"}; done
  [[ $text != *@@[A-Z]* ]] || die "unresolved placeholder in template"
  printf '%s\n' "$text"
}

image_repo()   { local r=${1%@*}; printf '%s' "${r%:*}"; }
image_digest() { printf '%s' "${1#*@}"; }

# render_pinned <file> KEY=value...: like render, and @@NAME@@, @@NAME_REGISTRY@@,
# @@NAME_REPOSITORY@@ and @@NAME_TAG@@ stand for the image NAME of versions.env.
render_pinned() {
  local file=$1 name ref path pairs=(); shift
  while IFS='=' read -r name ref; do
    [[ $name == IMAGE_* ]] || continue
    path=$(image_repo "$ref")
    pairs+=("$name=$ref" "${name}_REGISTRY=${path%%/*}" "${name}_REPOSITORY=${path#*/}" "${name}_TAG=${ref#"$path":}")
  done < "$KYRN_ROOT/versions.env"
  render "$file" "${pairs[@]}" "$@"
}

helm_template() {
  HELM_CACHE_HOME=$KYRN_CACHE/helm HELM_CONFIG_HOME=$KYRN_CACHE/helm HELM_DATA_HOME=$KYRN_CACHE/helm \
    "$KYRN_BIN/helm" template --kube-version "$KUBERNETES_VERSION" "$@"
}

kapply() { KC_TIMEOUT=60s kc apply --server-side --field-manager=kyrn-bootstrap -f "$@" >/dev/null; }

rollout() { KC_TIMEOUT=0 kc -n "$1" rollout status "$2" --timeout="${3:-180s}" >/dev/null && log "ok    $1/$2 rolled out"; }

# One line for each source file: "<mode> <SHA-256> <path>", with the modes of Git. For a
# link (120000) the target is hashed, not the content behind it.
source_manifest() {
  local files
  # Explicit, because errexit is off when a caller tests the status.
  files=$("$KYRN_ROOT/scripts/source-files.sh") && [[ -n $files ]] || return 1
  (
    cd "$KYRN_ROOT"
    declare -A git_mode=(); local flags path sum plain=()
    while read -r flags path; do
      case $flags in l*) git_mode[$path]=120000; continue ;; ???x*) git_mode[$path]=100755 ;; *) git_mode[$path]=100644 ;; esac
      plain+=("$path")
    done < <(tr '\n' '\0' <<<"$files" | xargs -0 stat -c '%A %n' --)
    {
      sha256sum -- "${plain[@]}"
      for path in "${!git_mode[@]}"; do [[ ${git_mode[$path]} != 120000 ]] || { sum=$(readlink -n -- "$path" | sha256sum); echo "${sum%% *}  $path"; }; done
    } | while read -r sum path; do echo "${git_mode[$path]} $sum $path"; done | LC_ALL=C sort -k3
  )
}
# Fingerprint of everything that affects behaviour. Prose is left out.
functional() { sed '/\.md$/d'; }
source_fingerprint() { source_manifest | functional | sha256sum | cut -d' ' -f1; }

# Print diagnostics when a script fails after arming this. A trap is used because
# "function || handler" would silently disable errexit inside the function.
diagnose_on_failure() { trap 'rc=$?; ((rc == 0)) || diagnose; exit "$rc"' EXIT; }

# Sanitized diagnostics: object states and events, never secrets or environment.
diagnose() {
  log "--- diagnostics for $CLUSTER"
  kc get nodes -o wide >&2 || true
  kc get pods -A -o wide 2>/dev/null | awk 'NR==1 || ($4!="Running" && $4!="Completed") {print; next} {split($3,r,"/"); if (r[1]!=r[2] && $4!="Completed") print}' |
    head -40 >&2 || true
  kc get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -15 >&2 || true
}
