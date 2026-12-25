#!/usr/bin/env bash
# Read-only host checks. Mutates nothing and reports every problem at once.
# A check whose inspection command fails, or answers something that cannot be
# interpreted completely, is a failed check. It never counts as "no conflict".
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=clusters/profiles.sh
source "$KYRN_ROOT/clusters/profiles.sh"

FAILS=0
row()  { printf '%-5s %-14s %s\n' "$1" "$2" "$3"; }
ok()   { row ok "$1" "$2"; }
note() { row warn "$1" "$2"; }
bad()  { row FAIL "$1" "$2"; FAILS=$((FAILS + 1)); }

check_tools() {
  local c v missing=()
  for c in docker curl jq tar flock openssl ip ss awk sed sha256sum realpath make; do
    command -v "$c" >/dev/null || missing+=("$c")
  done
  if ((${#missing[@]})); then bad tools "missing: ${missing[*]}"; else ok tools "all host commands present"; fi
  if ((BASH_VERSINFO[0] >= 5)); then ok bash "$BASH_VERSION"; else bad bash "5 or newer required"; fi
  if [[ $(uname -sm) == "Linux x86_64" ]]; then ok platform "Linux amd64"; else bad platform "only Linux amd64 is supported"; fi
  for c in kind kubectl helm crane; do
    if [[ ! -x $KYRN_BIN/$c ]]; then note "$c" "not cached yet; make up downloads the pinned version"; continue; fi
    case $c in
      kind) v=$("$KYRN_BIN/kind" version -q) ;;
      kubectl) v=$("$KYRN_BIN/kubectl" version --client -o json | jq -r .clientVersion.gitVersion) ;;
      helm) v=$("$KYRN_BIN/helm" version --template '{{.Version}}') ;;
      crane) v=$("$KYRN_BIN/crane" version) ;;
    esac || { bad "$c" "the cached tool does not run"; continue; }
    ok "$c" "${v#v} (project cache)"
  done
}

# Returns nonzero when no other question may be put to Docker.
check_docker() {
  local problem cg
  # require_local_docker exits on failure, so it is tried in a subshell first.
  if ! problem=$( (require_local_docker) 2>&1); then bad docker "${problem##*ERROR }"; return 1; fi
  require_local_docker
  ok docker "local server $(jq -r .ServerVersion <<<"$DOCKER_INFO"), $(jq -r .Driver <<<"$DOCKER_INFO")"
  cg=$(jq -r .CgroupVersion <<<"$DOCKER_INFO")
  if [[ $cg == 2 ]]; then ok cgroup "v2"; else bad cgroup "v2 required, found v$cg"; fi
  check_disk docker-disk "$(jq -r .DockerRootDir <<<"$DOCKER_INFO")"
}

check_disk() {
  local path=$2 need=${3:-$NEED_DISK_GIB} free
  while [[ ! -e $path && $path == /*/* ]]; do path=${path%/*}; done
  if ! free=$(df -BG --output=avail -- "$path" 2>/dev/null) || ! [[ $free =~ ([0-9]+)G$ ]]; then
    bad "$1" "free space of $path could not be read"; return
  fi
  free=${BASH_REMATCH[1]}
  if ((free >= need)); then ok "$1" "${free} GiB free"; else bad "$1" "${free} GiB free, ${need} GiB required"; fi
}

check_memory() {
  local avail; avail=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)
  if ((avail >= NEED_MEM_MIB)); then ok memory "${avail} MiB available"; else bad memory "${avail} MiB available, profile $PROFILE requires ${NEED_MEM_MIB} MiB"; fi
  local inst; inst=$(< /proc/sys/fs/inotify/max_user_instances)
  if ((inst >= 512)); then ok inotify "max_user_instances=$inst"; else note inotify "max_user_instances=$inst; kind recommends 512 or more"; fi
}

# Print "<range> <origin>" for every IPv4 route and address of the host.
host_ranges() {
  local routes
  routes=$(ip -4 route show table all) || { echo "ip failed" >&2; return 1; }
  awk '
    function cidr(a) { return a ~ /\// ? a : a "/32" }
    $1 ~ /^(default|broadcast|multicast|anycast|unreachable|blackhole|prohibit|throw|nat)$/ { n++; next }
    {
      a = ($1 == "unicast" || $1 == "local") ? $2 : $1
      if (a == "default") { n++; next }
      if (a !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) { print "unexpected route: " $0 > "/dev/stderr"; bad = 1; exit }
      n++
      if (a ~ /^(127|22[4-9]|23[0-9])\./) next
      d = ""; for (i = 1; i < NF; i++) if ($i == "dev") d = $(i + 1)
      print cidr(a), "host route via " d
    }
    END { if (bad) exit 1; if (!n) { print "no routes reported" > "/dev/stderr"; exit 1 } }' <<<"$routes"
}

# Print "<range> <origin>" for every IPv4 network of Docker. A network may
# disappear between listing and inspection, so the pair is tried three times.
docker_ranges() {
  local ids json i
  for i in 1 2 3; do
    ids=$(docker network ls -q --no-trunc) || { echo "docker network ls failed" >&2; return 1; }
    [[ -n $ids ]] || { echo "Docker reported no networks" >&2; return 1; }
    # shellcheck disable=SC2086  # one word per network
    if json=$(docker network inspect $ids 2>/dev/null) && [[ $(jq length <<<"$json" 2>/dev/null) == $(wc -w <<<"$ids") ]]; then
      jq -r '.[] | .Name as $n | (.IPAM.Config // [])[] | (.Subnet // error("network \($n) has no subnet"))
        | select(contains(":")|not) | "\(.) Docker network \($n)"' <<<"$json"
      return
    fi
    ((i == 3)) || sleep 1
  done
  echo "Docker networks could not be inspected completely" >&2
  return 1
}

check_cidrs() {
  local c other what bad_before=$FAILS producer ranges all=''
  for c in "$POD_CIDR" "$SERVICE_CIDR"; do
    valid_cidr "$c" || { bad cidr "invalid IPv4 range: $c"; return; }
  done
  if cidr_overlap "$POD_CIDR" "$SERVICE_CIDR"; then bad cidr "Pod and Service ranges overlap"; fi
  for producer in host_ranges docker_ranges; do
    if ! ranges=$("$producer" 2>&1); then bad cidr "address ranges in use could not be determined: $(tail -1 <<<"$ranges")"; return; fi
    all+=$ranges$'\n'
  done
  all=$(sort -u <<<"$all")
  while read -r other what; do
    [[ -n $other ]] || continue
    valid_cidr "$other" 0 32 || { bad cidr "address ranges in use could not be determined: '$other' ($what)"; return; }
    for c in "$POD_CIDR" "$SERVICE_CIDR"; do
      if cidr_overlap "$c" "$other"; then bad cidr "$c overlaps $other ($what)"; fi
    done
  done <<<"$all"
  ((FAILS > bad_before)) || ok cidr "Pods $POD_CIDR and Services $SERVICE_CIDR are free"
}

check_port() {
  local listeners
  if ! [[ $HTTP_PORT =~ ^[1-9][0-9]{3,4}$ ]] || ((HTTP_PORT < 1024 || HTTP_PORT > 65535)); then
    bad port "HTTP_PORT must be 1024-65535"; return
  fi
  # No listener at all is a legitimate answer; an unreadable line is not.
  if ! listeners=$(ss -Hltn 2>/dev/null); then bad port "listening sockets could not be determined"; return; fi
  if ! awk 'NF && ($1 != "LISTEN" || $4 !~ /:[0-9]+$/) { exit 1 }' <<<"$listeners"; then
    bad port "listening sockets could not be determined"; return
  fi
  if awk -v p=":$HTTP_PORT" 'NF && substr($4, length($4) - length(p) + 1) == p { found = 1 } END { exit !found }' <<<"$listeners"; then
    bad port "TCP $HTTP_PORT is already in use"
  else ok port "127.0.0.1:$HTTP_PORT is free"; fi
}

check_contexts() {
  local f=$HOME/.kube/config
  if [[ -e $f ]]; then ok contexts "$f exists and will not be read or changed"; else ok contexts "no default kubeconfig; none will be created"; fi
}

check_ownership() {
  local c
  if [[ -e $STATE_DIR || -L $STATE_DIR ]]; then bad ownership "$STATE_DIR exists without a valid state"; return; fi
  if ! c=$(name_collisions 2>/dev/null); then bad ownership "existing Docker resources could not be determined"; return; fi
  if [[ -n $c ]]; then
    bad ownership "resources use this name without private state: $(tr '\n' ',' <<<"$c")"
  else ok ownership "no resource is named $CLUSTER"; fi
}

select_instance
if state_exists; then
  state_load
  profile_settings "$PROFILE"
  check_tools; check_contexts
  if check_docker; then
    if [[ $PHASE == ready ]]; then
      # assert_* exits on failure, so evaluate it in a subshell.
      if problem=$( (assert_owned_cluster) 2>&1); then ok ownership "instance '$INSTANCE' ($PROFILE) verified"
      else bad ownership "instance '$INSTANCE' failed verification: ${problem##*ERROR }"; fi
    else note ownership "instance '$INSTANCE' is incomplete ($PHASE); run make down INSTANCE=$INSTANCE"; fi
  fi
else
  instance_defaults
  profile_settings "$PROFILE"
  check_tools; check_disk state-disk "$KYRN_STATE_ROOT" 1; check_disk cache-disk "$KYRN_CACHE"
  check_memory; check_port; check_contexts
  if check_docker; then check_cidrs; check_ownership; fi
fi
((FAILS == 0)) || { log "preflight found $FAILS problem(s); nothing was changed"; exit 1; }
log "preflight passed for instance '$INSTANCE' ($PROFILE)"
