#!/usr/bin/env bash
# A1: ownership, path, lock and endpoint guards, tested without infrastructure.
# The real entry points run against a simulated Docker daemon, API server and
# kind (tests/fixtures). Each refusal must give its reason, attempt no change
# at all and leave a sentinel outside the private state intact.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# "openssl s_server -unix" accepts at most 31 bytes for the path of its socket, and a
# socket address at most 107. The paths here are longer than both, as with a long TMPDIR,
# so every run shows that nothing depends on a short one.
TOP=$(mktemp -d); TOP=$(realpath "$TOP")
W=$TOP/$(printf 'deep%.0s' {1..30}); mkdir -m 700 "$W"
SOCKET_PID=''
cleanup() { local rc=$?; [[ -z $SOCKET_PID ]] || kill "$SOCKET_PID" 2>/dev/null || true; touch "$W/world/go" 2>/dev/null || true; rm -rf -- "$TOP"; exit "$rc"; }
trap cleanup EXIT
export WORLD=$W/world
SRC=$W/src HOME_FX=$W/state INST=$W/state/instances/fx OUTSIDE=$W/outside
mkdir -m 700 "$SRC" "$OUTSIDE" "$W/home" "$W/bin" "$W/cache" "$W/cache/bin"
(cd "$KYRN_ROOT" && scripts/source-files.sh | tar -cf - -T -) | tar -xf - -C "$SRC"
echo sentinel > "$OUTSIDE/keep"; mkdir "$OUTSIDE/credentials"; echo secret > "$OUTSIDE/credentials/keep"
cp "$KYRN_ROOT/tests/fixtures/docker" "$W/bin/"
cp "$KYRN_ROOT/tests/fixtures/kubectl" "$KYRN_ROOT/tests/fixtures/kind" "$W/cache/bin/"
for t in ip ss; do
  # shellcheck disable=SC2016  # expanded by the generated script
  printf '#!/usr/bin/env bash\n[[ ! -e $WORLD/%s.out ]] || cat "$WORLD/%s.out"\nexit "$(cat "$WORLD/%s.rc")"\n' $t $t $t > "$W/bin/$t"
done
printf '#!/usr/bin/env bash\nprintf "Avail\\n100G\\n"\n' > "$W/bin/df"
for t in helm crane; do printf '#!/usr/bin/env bash\necho v0.0.0\n' > "$W/cache/bin/$t"; done
chmod +x "$W/bin/"* "$W/cache/bin/"*
# Only what needs a network or a real cluster is replaced.
printf '#!/usr/bin/env bash\n' > "$SRC/bootstrap/tools.sh"
sed -i 's/NEED_MEM_MIB=[0-9]*/NEED_MEM_MIB=64/' "$SRC/clusters/profiles.sh"   # the host's load is not under test
echo 'cache_images() { :; }; load_images() { :; }' > "$SRC/scripts/images.sh"
echo 'remove_kind_storage() { :; }; install_foundation() { :; }; render_foundation() { :; }' > "$SRC/bootstrap/foundation.sh"
cat > "$SRC/bootstrap/workload.sh" <<'STUB'
reference_image() { :; }; render_workload() { :; }
install_workload() { echo "deploy ran" >> "$WORLD/mutations"; hold; }
hold() { [[ -e $WORLD/hold ]] || return 0; touch "$WORLD/held"; bash -c 'until [[ -e $WORLD/go ]]; do sleep 0.05; done; echo "child finished" >> "$WORLD/mutations"'; }
STUB

# --- fixtures -------------------------------------------------------------------
# The relative name keeps the address short. The scripts only test that the socket exists.
(cd "$W" && exec openssl s_server -unix docker.sock -nocert) >/dev/null 2>&1 & SOCKET_PID=$!
has_socket() { [[ -S $W/docker.sock ]]; }
eventually 10 has_socket >/dev/null || die "the test socket could not be created: $W/docker.sock"

new_world() {
  rm -rf "$WORLD" "$HOME_FX"; mkdir -m 700 "$WORLD" "$HOME_FX"
  echo '[{"Id":"b0","Name":"bridge","Labels":{},"IPAM":{"Config":[{"Subnet":"172.17.0.0/16"}]}},{"Id":"b1","Name":"none","Labels":{},"IPAM":{"Config":null}}]' > "$WORLD/networks"
  echo '[]' > "$WORLD/containers"; echo '{"kind":"List","items":[]}' > "$WORLD/claims"
  echo "unix://$W/docker.sock" > "$WORLD/endpoint"; echo CERTIFICATE > "$WORLD/ca.crt"
  echo 40001 > "$WORLD/api-port"; echo ok > "$WORLD/kind"; echo unrelated-volume > "$WORLD/volumes"
  echo 11111111-1111-1111-1111-111111111111 > "$WORLD/uid"
  printf 'default via 192.0.2.1 dev eth0\n192.0.2.0/24 dev eth0 proto kernel scope link src 192.0.2.7\nlocal 127.0.0.0/8 dev lo table local\nbroadcast 192.0.2.255 dev eth0 table local\n' > "$WORLD/ip.out"
  : > "$WORLD/ss.out"; echo 0 > "$WORLD/ip.rc"; echo 0 > "$WORLD/ss.rc"
  : > "$WORLD/faults"; : > "$WORLD/calls"; : > "$WORLD/mutations"; : > "$WORLD/api"; : > "$WORLD/marker"
}
# A clean environment: nothing of the caller, such as DOCKER_HOST, gets in.
kyrn() {  # [NAME=value...] <entry point> [arguments]
  local vars=(); while [[ $1 == *=* ]]; do vars+=("$1"); shift; done
  env -i HOME="$W/home" PATH="$W/bin:$PATH" WORLD="$WORLD" KYRN_STATE_HOME="$HOME_FX" KYRN_CACHE_DIR="$W/cache" INSTANCE=fx \
    PROFILE= "${vars[@]}" "$SRC/$1" "${@:2}"
}
UP=bootstrap/up.sh DOWN=bootstrap/down.sh DEPLOY=bootstrap/deploy.sh
ready_instance() {  # restored from a copy after the first time
  if [[ ! -d $W/ready ]]; then
    new_world; kyrn $UP >/dev/null 2>"$W/up.log" || { cat "$W/up.log" >&2; return 1; }
    mkdir "$W/ready"; cp -a "$WORLD" "$HOME_FX" "$W/ready/"
  fi
  rm -rf "$WORLD" "$HOME_FX"; cp -a "$W/ready/world" "$W/ready/state" "$W/"
  : > "$WORLD/mutations"; : > "$WORLD/api"; : > "$WORLD/calls"
}
outside_sum() { (cd "$OUTSIDE" && find . -type f -exec sha256sum {} + -o -printf '%p %m\n' | sort) | sha256sum; }
OUTSIDE_SUM=$(outside_sum)
tree_sum() { (cd "$HOME_FX" && find . -path './locks*' -prune -o \( -type f -exec sha256sum {} + -o -printf '%p %y %m %l\n' \) | sort) | sha256sum; }
# refused <expected message> [NAME=value...] <entry point>...
refused() {
  local before out; before=$(tree_sum)
  : > "$WORLD/mutations"
  out=$(refuses "$@") || { echo "$out"; return 1; }
  equals "$(cat "$WORLD/mutations")" "" >/dev/null || { echo "attempted: $(cat "$WORLD/mutations")"; return 1; }
  equals "$(outside_sum)" "$OUTSIDE_SUM" >/dev/null || { echo "sentinel changed"; return 1; }
  equals "$(tree_sum)" "$before" >/dev/null || { echo "private state changed"; return 1; }
  echo "${out:9}"
}
state() { sed -n "s/^$1=//p" "$INST/instance.env"; }
set_state() { sed -i "s|^$1=.*|$1=$2|" "$INST/instance.env"; }
world() { jq "$2" "$WORLD/$1" > "$WORLD/$1.new" && mv "$WORLD/$1.new" "$WORLD/$1"; }

# --- positive control: a complete lifecycle ------------------------------------------
lifecycle() {
  ready_instance
  equals "$(state PHASE) $(tr ',' '\n' <<<"$(state NODE_IDS)" | wc -l) $(stat -c %a "$INST" "$INST/instance.env" "$INST/kubeconfig" | paste -sd' ')" "ready 3 700 600 600" >/dev/null || return 1
  local want; want=$({ jq -r '.[].Id|"docker rm -f -v \(.)"' "$WORLD/containers"; echo "docker network rm $(jq -r '.[]|select(.Name=="kyrn-fx")|.Id' "$WORLD/networks")"; } | sort)
  kyrn $DOWN >/dev/null 2>&1 || return 1
  equals "$(sort "$WORLD/mutations")" "$want" >/dev/null || return 1
  [[ ! -e $INST ]] || return 1
  want=$(kyrn $DOWN 2>&1); [[ $want == *"nothing to remove"* ]] && echo "created, then removed exactly 3 recorded nodes and 1 network; repeated removal is harmless"
}
check A1 "C01/H02 control: an owned instance is created and removed" lifecycle

# --- C01: private state is data and cannot redirect anything --------------------------
bad_state() {  # <expected message> <sed expression>: tried with every mutating entry point
  local e out
  for e in $DOWN $DEPLOY $UP scripts/diff.sh scripts/recover-credentials.sh; do
    ready_instance; sed -i "$2" "$INST/instance.env"
    out=$(refused "$1" kyrn CONFIRM=fx "$e") || { echo "$e: $out"; return 1; }
    [[ ! -s $WORLD/api ]] || { echo "$e contacted the API server"; return 1; }
  done; echo "$out (5 entry points)"
}
for k in STATE_DIR STATE_FILE KYRN_STATE_ROOT KYRN_ROOT KCFG OWNER_DIR PATH; do
  check A1 "C01: state cannot define $k" bad_state "has the unexpected key $k" "\$a $k=$OUTSIDE"
done
check A1 "C01: duplicate key refused" bad_state "duplicate key 'INSTANCE_ID'" '/^INSTANCE_ID=/p'
check A1 "C01: missing key refused" bad_state "has no CREATED_AT" '/^CREATED_AT=/d'
check A1 "C01: executable text refused" bad_state "malformed line" "\$a STACK=\$(touch $OUTSIDE/x)"
check A1 "C01: state of another instance refused" bad_state "does not describe instance" 's/^CLUSTER=.*/CLUSTER=kyrn-other/'
check A1 "C01: unknown phase refused" bad_state "unknown phase" 's/^PHASE=.*/PHASE=done/'
check A1 "C01: phase 'creating' with a stack refused" bad_state "combines phase" 's/^PHASE=.*/PHASE=creating/;s/^STACK=.*/STACK=reference/'
check A1 "C01: phase 'ready' without node IDs refused" bad_state "has a cluster UID without nodes" 's/^NODE_IDS=.*/NODE_IDS=/'
check A1 "C01: phase 'ready' without cluster UID refused" bad_state "without a complete identity" 's/^KUBE_SYSTEM_UID=.*/KUBE_SYSTEM_UID=/'
check A1 "C01: phase 'ready' with too few nodes refused" bad_state "without a complete identity" 's/^\(NODE_IDS=[0-9a-f]*\),.*/\1/'
# bad_path <expected message> <command that damages the state directory>
bad_path() {
  local e out
  for e in $DOWN $DEPLOY $UP; do
    ready_instance; "${@:2}"
    out=$(refused "$1" kyrn CONFIRM=fx "$e") || { echo "$e: $out"; return 1; }
  done; echo "$out"
}
link_instance() { mv "$INST" "$OUTSIDE.moved"; ln -s "$OUTSIDE" "$INST"; rm -rf "$OUTSIDE.moved"; }
link_loaded() { rm -rf "$W/elsewhere"; mv "$INST" "$W/elsewhere"; ln -s "$W/elsewhere" "$INST"; }
link_instances() { rm -rf "$W/elsewhere"; mv "$HOME_FX/instances" "$W/elsewhere"; ln -s "$W/elsewhere" "$HOME_FX/instances"; }
link_file() { mv "$INST/instance.env" "$W/elsewhere.env"; ln -s "$W/elsewhere.env" "$INST/instance.env"; }
hard_link() { ln -f "$INST/instance.env" "$W/second-name"; }
check A1 "C01: link to a foreign directory refused" bad_path "unsafe state directory" link_instance
check A1 "C01: link to a valid state refused" bad_path "unsafe state directory" link_loaded
check A1 "C01: linked parent refused" bad_path "symbolic link" link_instances
check A1 "C01: linked state file refused" bad_path "unsafe state file" link_file
check A1 "C01: hard-linked state file refused" bad_path "unsafe state file" hard_link
check A1 "C01: directory open to others refused" bad_path "must have mode 700" chmod 755 "$INST"
check A1 "C01: state file open to others refused" bad_path "unsafe state file" chmod 644 "$INST/instance.env"
ready_instance
for p in relative/state "$W/state/../outside" "$W/./state" / "$W/sta te"; do
  check A1 "C01: state home '${p/#$W/<tmp>}' refused" refused "unsafe state home" kyrn "KYRN_STATE_HOME=$p" $DOWN
done
for i in ../x fx/.. "fx fx" -x X x; do check A1 "C01: instance name '$i' refused" refused "INSTANCE must be" kyrn "INSTANCE=$i" $DOWN; done
ignores_environment() {
  ready_instance
  kyrn "STATE_DIR=$OUTSIDE" "STATE_FILE=$OUTSIDE/keep" "KCFG=$OUTSIDE/keep" "KYRN_STATE_ROOT=$OUTSIDE" "OWNER_DIR=$OUTSIDE" NODE_IDS=x $DOWN >/dev/null 2>&1 || return 1
  equals "$(outside_sum)" "$OUTSIDE_SUM" >/dev/null && [[ ! -e $INST ]] && echo "only the instance's own directory was removed"
}
check A1 "C01: environment cannot redirect removal" ignores_environment
swapped_before_removal() {
  ready_instance
  # shellcheck disable=SC2016  # expanded by the generated script
  printf '#!/usr/bin/env bash\n[[ $1 != "docker network rm"* ]] || { mv %q %q; ln -s %q %q; }\n' "$INST" "$W/swapped" "$OUTSIDE" "$INST" > "$WORLD/hook"; chmod +x "$WORLD/hook"
  rm -rf "$W/swapped"; refuses "unsafe state directory" kyrn $DOWN || return 1
  equals "$(outside_sum)" "$OUTSIDE_SUM" >/dev/null
}
check A1 "C01: directory replaced by a link during teardown is not followed" swapped_before_removal

# --- H01: the endpoint is bound before any Kubernetes call -----------------------------
create_refused() {  # <expected message>
  local out; out=$(refuses "$1" kyrn $UP) || { echo "$out"; return 1; }
  equals "$(cat "$WORLD/api")" "" >/dev/null || { echo "API calls: $(cat "$WORLD/api")"; return 1; }
  equals "$(state PHASE)" creating >/dev/null && echo "${out:9}; no API call"
}
new_world; echo 40002 > "$WORLD/api-port"; check A1 "H01: creation refuses a foreign endpoint" create_refused "is not the owned control plane"
new_world; echo 'docker exec .*ca.crt|0|OTHER CA' > "$WORLD/faults"; check A1 "H01: creation refuses a foreign certificate authority" create_refused "does not trust the certificate authority"
new_world; echo 'docker exec .*ca.crt|1|' > "$WORLD/faults"; check A1 "H01: creation refuses an unreadable control plane" create_refused "exited with status 1"
marked() { local out; out=$(refuses "already carries an ownership marker" kyrn $UP) || { echo "$out"; return 1; }; ! grep -q 'kubectl' "$WORLD/mutations" && echo "${out:9}"; }
new_world; echo "$(< /proc/sys/kernel/random/uuid) full" > "$WORLD/marker"; check A1 "H01: creation refuses a cluster that is marked already" marked
unknown_marker() { local out; out=$(refuses "$1" kyrn $UP) || { echo "$out"; return 1; }; ! grep -q 'kubectl' "$WORLD/mutations" && echo "no write"; }
new_world; echo 'get -n kube-system configmap|1|Unable to connect to the server: timeout' > "$WORLD/faults"
check A1 "H01: an unanswered marker lookup is not absence" unknown_marker "already carries an ownership marker"
first_write() {
  ready_instance; cp "$W/ready/world/mutations" "$W/m"; cp "$W/ready/world/api" "$W/a"
  equals "$(grep -c kubectl "$W/m")" 1 >/dev/null || return 1
  equals "$(grep -vE ' get ' "$W/a" | grep -c 'create configmap kyrn-instance')" "$(grep -cvE ' get ' "$W/a")" >/dev/null || return 1
  [[ $(grep -A3 'create configmap' "$W/a") == *'get configmap kyrn-instance'* ]] && echo "the marker is the only write and is read back at once"
}
check A1 "H01 control: identity is established once and verified" first_write
bad_config() {  # <expected message> <jq edit>
  local e out
  for e in $DEPLOY $DOWN $UP scripts/diff.sh tests/verify.sh; do
    ready_instance; jq "$2" "$INST/kubeconfig" > "$W/k"; cat "$W/k" > "$INST/kubeconfig"
    out=$(refused "$1" kyrn CONFIRM=fx "$e") || { echo "$e: $out"; return 1; }
    [[ ! -s $WORLD/api ]] || { echo "$e contacted the API server"; return 1; }
  done; echo "$out; no API call (5 entry points)"
}
check A1 "H01: other endpoint refused" bad_config "is not the owned control plane" '.clusters[0].cluster.server="https://127.0.0.1:1"'
check A1 "H01: remote endpoint refused" bad_config "is not the owned control plane" '.clusters[0].cluster.server="https://prod.test:40001"'
check A1 "H01: other context name refused" bad_config "single, plain context" '.contexts[0].name="prod"'
check A1 "H01: second cluster refused" bad_config "single, plain context" '.clusters+=[.clusters[0]]'
check A1 "H01: disabled TLS verification refused" bad_config "single, plain context" '.clusters[0].cluster["insecure-skip-tls-verify"]=true'
check A1 "H01: other TLS server name refused" bad_config "single, plain context" '.clusters[0].cluster["tls-server-name"]="x"'
check A1 "H01: other certificate authority refused" bad_config "does not trust" '.clusters[0].cluster["certificate-authority-data"]="eA=="'

# --- H02: teardown needs a complete identity ------------------------------------------
down_refused() {  # <case> <expected message> <setup command...>
  local what=$1 want=$2; shift 2
  ready_instance; "$@"
  check A1 "H02: $what" refused "$want" kyrn CONFIRM=fx $DOWN
}
fault() { echo "$1" >> "$WORLD/faults"; }
new_id() { world containers '.[1].Id=("f"*64)'; }
extra_node() { world containers '.+[.[1]|.Id=("e"*64)|.Name="/kyrn-fx-worker3"]'; }
stranger() { world containers '.+[.[1]|.Id=("e"*64)|.Name="/db"|.Config.Labels={}]'; }
lost_node() { world containers '.[0:2]'; }
relabel() { world networks 'map(if .Name=="kyrn-fx" then .Labels={} else . end)'; }
second_network() { world containers '.[1].NetworkSettings.Networks.other={NetworkID:"b0"}'; }
stop_nodes() { world containers 'map(.State.Status="exited")'; }
write() { echo "$2" > "$WORLD/$1"; }
down_refused "replaced node" "is not the one recorded" new_id
down_refused "additional node" "unexpected container 'kyrn-fx-worker3'" extra_node
down_refused "foreign container in the network" "uses the owned network but is not a node" stranger
down_refused "missing node" "expected number of nodes" lost_node
down_refused "network without the instance ID" "does not carry this instance ID" relabel
down_refused "node attached to a second network" "not attached exclusively" second_network
down_refused "marker of another instance" "marker does not match" write marker "22222222-2222-2222-2222-222222222222 full"
down_refused "removed marker" "marker does not match" write marker ""
down_refused "unreadable marker" "marker cannot be read" fault 'get configmap kyrn-instance -o jsonpath|1|Unauthorized'
down_refused "other cluster UID" "cluster identity does not match" write uid 22222222-2222-2222-2222-222222222222
down_refused "unreachable API server" "API server is unreachable" fault 'get namespace kube-system|1|connection refused'
down_refused "container listing fails" "exited with status" fault 'docker ps -aq|1|'
down_refused "network listing fails" "exited with status" fault 'docker network ls|1|'
down_refused "container inspection fails" "exited with status" fault 'docker inspect|1|'
down_refused "container inspection is incomplete" "incomplete inspection" fault 'docker inspect|0|[]'
down_refused "container inspection is malformed" "incomplete inspection" fault 'docker inspect|0|{'
down_refused "stopped nodes, although confirmed" "cluster identity cannot be checked" stop_nodes
ready_instance; check A1 "H02: OFFLINE_ID does not bypass checks of a running instance" refused "nodes are running" kyrn CONFIRM=fx "OFFLINE_ID=$(state INSTANCE_ID)" $DOWN
ready_instance; stop_nodes; check A1 "H02: wrong OFFLINE_ID" refused "is not the ID of instance" kyrn CONFIRM=fx OFFLINE_ID=22222222-2222-2222-2222-222222222222 $DOWN
check A1 "H02: OFFLINE_ID without confirmation" refused "nothing was removed" kyrn "OFFLINE_ID=$(state INSTANCE_ID)" $DOWN
removes() { local n; n=$(jq length "$WORLD/containers"); kyrn "$@" $DOWN >/dev/null 2>&1 || return 1; equals "$(jq length "$WORLD/containers") $(jq length "$WORLD/networks")" "0 2" >/dev/null && [[ ! -e $INST ]] && echo "$n recorded containers removed"; }
check A1 "H02 control: a stopped instance is removed with OFFLINE_ID and confirmation" removes CONFIRM=fx "OFFLINE_ID=$(state INSTANCE_ID)"
CLAIM='{"kind":"List","items":[{"metadata":{"namespace":"a","name":"data"},"spec":{"resources":{"requests":{"storage":"1Gi"}}}}]}'
ready_instance; write claims "$CLAIM"; check A1 "H02: persistent data needs confirmation" refused "nothing was removed" kyrn $DOWN
check A1 "H02: confirmation must name the instance" refused "nothing was removed" kyrn CONFIRM=yes $DOWN
for bad in '{"kind":"Status"}' '' '{'; do
  ready_instance; write claims "$bad"; check A1 "H02: unusable claim listing '$bad' counts as data" refused "nothing was removed" kyrn $DOWN
done
ready_instance; fault 'get pvc|1|timeout'; check A1 "H02: failed claim listing counts as data" refused "nothing was removed" kyrn $DOWN
write claims "$CLAIM"; check A1 "H02 control: confirmed data is removed" removes CONFIRM=fx

interrupted() { new_world; echo partial > "$WORLD/kind"; ! kyrn $UP >/dev/null 2>&1; }
interrupted; check A1 "H02: interrupted creation needs confirmation" refused "nothing was removed" kyrn $DOWN
check A1 "H02: up does not continue an interrupted creation" refused "is in phase 'creating'" kyrn $UP
check A1 "H02: deploy refuses an interrupted creation" refused "is in phase 'creating'" kyrn $DEPLOY
world containers '.[0].Mounts[0].Source="/elsewhere"'
check A1 "H02: interrupted creation: a node without this instance's mount" refused "cannot be attributed" kyrn CONFIRM=fx $DOWN
interrupted; world containers '.+[.[0]|.Id=("e"*64)|.Name="/kyrn-fx-worker"|.Mounts=[]]'
check A1 "H02: interrupted creation: name and label alone do not grant removal" refused "cannot be attributed" kyrn CONFIRM=fx $DOWN
interrupted; check A1 "H02 control: interrupted creation is removed after confirmation" removes CONFIRM=fx
half_removed() {
  ready_instance; fault "docker rm -f -v $(jq -r '.[1].Id' "$WORLD/containers")|1|"
  ! kyrn $DOWN >/dev/null 2>&1 && equals "$(state PHASE) $(jq length "$WORLD/containers")" "removing 2" && : > "$WORLD/faults"
}
check A1 "H02: failed teardown is remembered" half_removed
check A1 "H02: resumed teardown needs confirmation" refused "nothing was removed" kyrn $DOWN
cp "$WORLD/containers" "$W/c"; new_id
check A1 "H02: resumed teardown refuses a new container of the same name" refused "is not the one recorded" kyrn CONFIRM=fx $DOWN
cp "$W/c" "$WORLD/containers"; check A1 "H02 control: resumed teardown finishes" removes CONFIRM=fx
ready_instance; rm -rf "$INST"
for e in $DOWN $UP; do check A1 "H02: $e refuses resources without private state" refused "without private state" kyrn CONFIRM=fx "$e"; done
ready_instance; rm "$INST/instance.env"
for e in $DOWN $UP; do check A1 "H02: $e refuses a directory without a state file" refused "exists without a valid state" kyrn CONFIRM=fx "$e"; done
new_world; fault 'docker ps|1|'; check A1 "H02: failed lookup is not absence" refuses "exited with status" kyrn $DOWN

# --- H03: one operation at a time, across processes and failures -----------------------
exists() { [[ -e $WORLD/$1 ]]; }
# The entry point runs in the background; its exit status ends up in holder.rc.
launch() {
  { trap - ERR; set +e; kyrn "$@" > "$W/held.log" 2>&1; echo $? > "$WORLD/holder.rc"; } & HOLDER=$!
}
entry_pid() { pgrep -P "$HOLDER"; }
hold_with() {  # <entry point...>: start it and wait until it is inside its work
  touch "$WORLD/hold"; launch "$@"
  eventually 20 exists held >/dev/null || { cat "$W/held.log"; return 1; }
}
busy() {
  local e out; : > "$WORLD/mutations"
  for e in "$@"; do
    out=$(refuses "another operation is running" kyrn CONFIRM=fx "$e") || { echo "$e: $out"; return 1; }
  done
  equals "$(cat "$WORLD/mutations")" "" >/dev/null && echo "$# entry points refused, no change attempted"
}
ALL=("$DOWN" "$UP" "$DEPLOY" tests/verify.sh tests/repeatability.sh scripts/diff.sh scripts/recover-credentials.sh scripts/kubectl.sh)
ended_with() { equals "$(cat "$WORLD/holder.rc")" "$1"; }
finish() { touch "$WORLD/go"; eventually 20 ended_with 0 >/dev/null || { cat "$W/held.log"; return 1; }; echo "finished normally"; }
ready_instance; hold_with $DEPLOY; check A1 "H03: during deploy every other operation is refused" busy "${ALL[@]}"
check A1 "H03 control: the deploy itself completes" finish
for g in foundation/network foundation/storage foundation/metrics; do
  # shellcheck disable=SC2016  # expanded by the generated script
  printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/../../scripts/lib.sh"\nopen_instance\nsource "$KYRN_ROOT/bootstrap/workload.sh"\necho "$0 $*" >> "$WORLD/groups"\nhold\n' > "$SRC/tests/$g.sh"
done
ready_instance; hold_with tests/verify.sh; check A1 "H03: during verify every other operation is refused" busy "${ALL[@]}"
check A1 "H03 control: nested groups share the lock without deadlock" finish
new_world; echo slow > "$WORLD/kind"; launch $UP
eventually 20 exists creating >/dev/null
check A1 "H03: during creation every other operation is refused" busy "${ALL[@]}"
check A1 "H03 control: the creation completes" finish
ready_instance; hold_with $DEPLOY
kill -KILL "$(entry_pid)"; check A1 "H03: the parent operation is killed" eventually 10 ended_with 137
check A1 "H03: a child that outlives its killed parent keeps the lock" busy $DOWN $DEPLOY
touch "$WORLD/go"
free() { grep -q 'child finished' "$WORLD/mutations" && kyrn scripts/diff.sh 2>&1; }
check A1 "H03: the lock is released when that child ends" eventually 10 free
ready_instance; hold_with tests/verify.sh
kill -TERM "$(entry_pid)"; check A1 "H03: a terminated verify stops its groups and reports it" eventually 15 ended_with 143
touch "$WORLD/go"; check A1 "H03: after termination the instance can be used again" eventually 10 kyrn scripts/diff.sh
ready_instance; hold_with $DEPLOY
exec 9>> "$W/other-file"
for fd in 99 9 x; do check A1 "H03: KYRN_LOCK_FD=$fd does not bypass the lock" refuses "another operation is running" kyrn "KYRN_LOCK_FD=$fd" CONFIRM=fx $DOWN; done
exec 9>&-; finish >/dev/null
ready_instance; ln -sf "$OUTSIDE/keep" "$HOME_FX/locks/fx.lock"; check A1 "H03: linked lock file refused" refused "unsafe lock file" kyrn $DOWN
ready_instance; rm -rf "$HOME_FX/locks"; ln -s "$OUTSIDE" "$HOME_FX/locks"; check A1 "H03: linked lock directory refused" refused "symbolic link" kyrn $DOWN
locked_first() {
  local e
  for e in $DOWN $DEPLOY $UP tests/verify.sh scripts/diff.sh; do
    ready_instance
    printf '#!/usr/bin/env bash\nif flock -n %q true; then echo free >> %q; else echo held >> %q; fi\n' "$HOME_FX/locks/fx.lock" "$W/lock-seen" "$W/lock-seen" > "$WORLD/hook"; chmod +x "$WORLD/hook"
    : > "$W/lock-seen"; kyrn "$e" >/dev/null 2>&1 || return 1
    equals "$(sort -u "$W/lock-seen")" held || { echo "$e"; return 1; }
  done | sort -u
}
check A1 "H03: identity is examined under the lock, from the first to the last Docker call" locked_first

# --- M01: effective endpoint and failing producers -------------------------------------
endpoint_refused() {  # <expected message> [NAME=value...]
  local e out
  for e in $UP $DOWN $DEPLOY scripts/status.sh tests/verify.sh bootstrap/preflight.sh; do
    out=$(refused "$1" kyrn "${@:2}" "$e") || { echo "$e: $out"; return 1; }
    ! grep -vE 'context inspect|docker info' "$WORLD/calls" || { echo "$e asked an unverified daemon"; return 1; }
  done; echo "$out (6 entry points)"
}
ready_instance; check A1 "M01: DOCKER_HOST over TCP refused" endpoint_refused "not a local socket (tcp)" DOCKER_HOST=tcp://127.0.0.1:2375
check A1 "M01: DOCKER_HOST over SSH refused" endpoint_refused "not a local socket (ssh)" DOCKER_HOST=ssh://host.test
check A1 "M01: remote DOCKER_CONTEXT refused" endpoint_refused "not a local socket (tcp)" DOCKER_CONTEXT=remote
check A1 "M01: DOCKER_HOST takes precedence over a context" endpoint_refused "not a local socket (tcp)" DOCKER_CONTEXT=x DOCKER_HOST=tcp://127.0.0.1:2375
check A1 "M01: missing socket refused" endpoint_refused "not a local socket (unix)" "DOCKER_HOST=unix://$W/none.sock"
write endpoint tcp://remote.test:2376; check A1 "M01: remote selected context refused" endpoint_refused "not a local socket (tcp)"
ready_instance; fault 'context inspect|1|'; check A1 "M01: unknown context refused" endpoint_refused "cannot be inspected"
for f in '1|' '0|' '0|{' '0|{"ServerVersion":"","ServerErrors":["x"]}'; do
  ready_instance; fault "docker info|$f"; check A1 "M01: unusable daemon answer '$f' refused" endpoint_refused "the Docker daemon"
done
ready_instance; fault 'docker info|0|{"ServerVersion":"1","Name":"elsewhere","KernelVersion":"1"}'; check A1 "M01: daemon on another machine refused" endpoint_refused "does not run on this machine"
doctor() { kyrn bootstrap/preflight.sh 2>&1; }
no_problem() { local out; out=$(doctor) || { echo "$out"; return 1; }; grep -F "$1" <<<"$out"; }
new_world; check A1 "M01 control: preflight accepts complete answers; no listener is legitimate" no_problem "is free"
printf 'LISTEN 0 128 127.0.0.1:18081 0.0.0.0:*\nLISTEN 0 128 [::1]:631 [::]:*\n' > "$WORLD/ss.out"; check A1 "M01 control: unrelated listeners accepted" no_problem "127.0.0.1:18080 is free"
printf 'LISTEN 0 128 0.0.0.0:18080 0.0.0.0:*\n' > "$WORLD/ss.out"; check A1 "M01: busy port detected" refuses "TCP 18080 is already in use" kyrn bootstrap/preflight.sh
produced() {  # <file> <status> <text> <expected message>
  new_world; printf '%b' "$3" > "$WORLD/$1.out"; echo "$2" > "$WORLD/$1.rc"
  refuses "$4" kyrn bootstrap/preflight.sh
}
check A1 "M01: ss fails" produced ss 1 '' "listening sockets could not be determined"
check A1 "M01: ss fails after partial output" produced ss 1 'LISTEN 0 128 127.0.0.1:1 0.0.0.0:*\n' "listening sockets could not be determined"
check A1 "M01: ss output malformed" produced ss 0 'garbage\n' "listening sockets could not be determined"
NO_RANGES="address ranges in use could not be determined"
check A1 "M01: ip fails" produced ip 1 '' "$NO_RANGES"
check A1 "M01: ip fails after partial output" produced ip 1 '192.0.2.0/24 dev eth0\n' "$NO_RANGES"
check A1 "M01: ip prints nothing" produced ip 0 '' "$NO_RANGES"
check A1 "M01: ip output malformed" produced ip 0 '192.0.2.0/24 dev eth0\nError: x\n' "$NO_RANGES"
check A1 "M01: overlapping route detected" produced ip 0 'default via 192.0.2.1 dev eth0\n10.201.64.0/18 via 192.0.2.9 dev tun0\n' "10.201.0.0/16 overlaps 10.201.64.0/18 (host route via tun0)"
for f in 'network ls -q|1|' 'network ls -q|0|' 'network inspect|1|' 'network inspect|0|[]' 'network inspect|0|{' 'network inspect|0|[{"Name":"a","IPAM":{"Config":[{}]}},{"Name":"b"}]'; do
  new_world; fault "docker $f"; check A1 "M01: docker answers '$f'" refuses "$NO_RANGES" kyrn bootstrap/preflight.sh
done
new_world; world networks '.[0].IPAM.Config[0].Subnet="10.202.9.0/24"'
check A1 "M01: overlapping Docker network detected" refuses "10.202.0.0/16 overlaps 10.202.9.0/24 (Docker network bridge)" kyrn bootstrap/preflight.sh
new_world; world networks '.[0].IPAM.Config[0].Subnet="10.202.9.0/24"'; kyrn $DOWN 2>/dev/null; check A1 "M01: creation stops on a failed preflight" refused "preflight found" kyrn $UP

# --- M04: a failed comparison is neither drift nor its absence ----------------------------
diff_status() {  # <expected status> <kubectl status> <kubectl output> [damage command...]
  local rc=0 out; ready_instance; "${@:4}"
  printf '%b' "$3" > "$WORLD/diff.out"; echo "$2" > "$WORLD/diff.rc"
  out=$(kyrn scripts/diff.sh 2>&1) || rc=$?
  equals "$rc" "$1" >/dev/null || { echo "status $rc: $out"; return 1; }
  echo "status $rc: ${out##*:?? }"
}
check A1 "M04 control: no difference is status 0" diff_status 0 0 ''
check A1 "M04 control: a reported difference is status 1" diff_status 1 1 'diff -u -N a b\n-  replicas: 1\n+  replicas: 2\n'
check A1 "M04: status 1 without a report is an error" diff_status 2 1 ''
check A1 "M04: status 1 with an unrelated message is an error" diff_status 2 1 'error: conflict\n'
check A1 "M04: status 0 with output is an error" diff_status 2 0 'x\n'
check A1 "M04: kubectl failure is an error" diff_status 2 2 ''
check A1 "M04: timeout is an error" diff_status 2 124 'diff -u -N a b\n'
check A1 "M04: unreachable API server is an error" diff_status 2 1 'diff -u -N a b\n' fault 'get namespace kube-system|1|refused'
check A1 "M04: missing private state is an error" diff_status 2 1 'diff -u -N a b\n' rm "$INST/instance.env"

# --- M05: interruption is chosen on the command line only -------------------------------
SAFE_PLAN=foundation/network,foundation/storage,foundation/metrics,workload/gateway,workload/isolation,workload/e2e
plan_is() { equals "$(kyrn "${@:2}" | paste -sd,)" "$1"; }
for v in DISRUPTIVE=1 DISRUPTIVE=true MODE=disruptive REPLACE_DATABASE=1; do
  check A1 "M05: inherited $v does not change the plan" plan_is "$SAFE_PLAN" "$v" tests/verify.sh --plan default reference
done
check A1 "M05 control: the disruptive plan needs its own mode" plan_is "workload/e2e --replace-database,workload/reliability --interrupt,workload/release --interrupt" tests/verify.sh --plan disruptive reference
check A1 "M05: the interrupting group cannot be selected as a normal group" refused "unknown group: workload/reliability" kyrn tests/verify.sh workload/reliability
direct() { ready_instance; set_state STACK reference; refused "interrupts the workload" kyrn DISRUPTIVE=1 tests/workload/reliability.sh; }
check A1 "M05: the interrupting group refuses to run without its argument" direct
managed() { ready_instance; set_state STACK gitops; refused "Argo CD manages the workload of instance 'fx'. Nothing was changed" kyrn bootstrap/deploy.sh; }
check A1 "make deploy refuses an instance that Argo CD manages" managed
unmanaged() { ready_instance; set_state STACK reference; refused "does not use Sealed Secrets" kyrn scripts/rekey.sh; }
check A1 "make rekey refuses an instance without Sealed Secrets" unmanaged
GITOPS_PLAN=$SAFE_PLAN,gitops/projects,gitops/admission,gitops/drift
check A1 "make verify adds the GitOps groups on such an instance" plan_is "$GITOPS_PLAN" tests/verify.sh --plan default gitops
check A1 "make resilience replaces the release group on such an instance" plan_is \
  "workload/e2e --replace-database,workload/reliability --interrupt,gitops/release --interrupt,gitops/failure --interrupt,gitops/recovery --interrupt,gitops/rekey --interrupt" tests/verify.sh --plan disruptive gitops
for g in gateway isolation e2e reliability release; do cp "$SRC/tests/foundation/network.sh" "$SRC/tests/workload/$g.sh"; done
executed() {  # <expected groups> <make target> [NAME=value...]
  ready_instance; set_state STACK reference
  env -i HOME="$W/home" PATH="$W/bin:$PATH" WORLD="$WORLD" KYRN_STATE_HOME="$HOME_FX" KYRN_CACHE_DIR="$W/cache" EVIDENCE_DIR="$WORLD/ev" DISRUPTIVE=1 \
    make -C "$SRC" INSTANCE=fx "${@:2}" >/dev/null 2>&1 || return 1
  equals "$(sed "s|$SRC/tests/||;s|\.sh||;s| *$||" "$WORLD/groups" | sort | paste -sd,)" "$1" >/dev/null || { cat "$WORLD/groups"; return 1; }
  jq -er .command "$WORLD/ev/run.json"
}
check A1 "M05: make verify with DISRUPTIVE=1 runs and records only undisturbing groups" executed \
  "$(tr ',' '\n' <<<"$SAFE_PLAN" | sort | paste -sd,)" verify DISRUPTIVE=1
check A1 "M05 control: make resilience runs and records the interrupting groups" executed "workload/e2e --replace-database,workload/release --interrupt,workload/reliability --interrupt" resilience
