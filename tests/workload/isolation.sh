#!/usr/bin/env bash
# B5: traffic matrix, identities, Pod security and permission denials.
# Targets are addressed by IP, so a DNS failure cannot look like a denial, and
# every denied target is shown to be listening by an allowed path.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

APP=kyrn-app DATA=kyrn-data EG=envoy-gateway-system
api=$(pod_of $APP app.kubernetes.io/name=api) worker=$(pod_of $APP app.kubernetes.io/name=worker)
envoy=$(pod_of $EG gateway.envoyproxy.io/owning-gateway-name=kyrn) pg=postgres-0
api_ip=$(pod_ip $APP "$api") worker_ip=$(pod_ip $APP "$worker") pg_ip=$(pod_ip $DATA $pg)
peer=$(kc -n $APP get pods -l app.kubernetes.io/name=api -o json | jq -r --arg a "$api" '[.items[]|select(.metadata.name!=$a and (.metadata.deletionTimestamp|not))][0].status.podIP')
dns_ip=$(kc -n kube-system get service kube-dns -o jsonpath='{.spec.clusterIP}')
kube_ip=$(kc -n default get service kubernetes -o jsonpath='{.spec.clusterIP}')

# Unlabelled clients: outside, inside the application and inside the data namespace.
test_namespace iso
RUN=${TNS##*-}
trap 'rc=$?; kc -n '$APP' delete pod "intruder-$RUN" --ignore-not-found --wait=false >/dev/null; kc -n '$DATA' delete pod "intruder-$RUN" "migrate-$RUN" --ignore-not-found --wait=false >/dev/null; kc delete namespace "$TNS" --wait=false >/dev/null; exit "$rc"' EXIT
node=$(expected_workers | head -1) outside=$TNS
test_pod outsider "$node" idle; test_pod listener "$node" server
# Admission control accepts only approved images here, so these clients use PostgreSQL's.
# shellcheck disable=SC2016  # Perl, not shell
LISTEN='use IO::Socket::INET; my $s = IO::Socket::INET->new(LocalPort => 8080, Listen => 9, ReuseAddr => 1) or die; while (my $c = $s->accept) { close $c }'
stand_in() { jq -cn --arg i "$IMAGE_POSTGRES" --argjson c "$1" '{containers:[{name:"main",image:$i,imagePullPolicy:"IfNotPresent",command:$c,
  resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"64Mi"}},securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,capabilities:{drop:["ALL"]}}}]}'; }
IDLE=$(stand_in '["sleep","infinity"]') SERVER=$(stand_in "$(jq -cn --arg p "$LISTEN" '["perl","-e",$p]')")
TNS=$APP test_pod "intruder-$RUN" "$node" idle "$IDLE"
TNS=$DATA test_pod "intruder-$RUN" "$node" idle "$IDLE"
TNS=$DATA test_pod "migrate-$RUN" "$node" server "$SERVER"
kc -n $DATA label pod "migrate-$RUN" app.kubernetes.io/name=migrate >/dev/null
check B5 "test clients Ready outside" pods_ready outsider listener
TNS=$APP check B5 "test client Ready in $APP" pods_ready "intruder-$RUN"
TNS=$DATA check B5 "test clients Ready in $DATA" pods_ready "intruder-$RUN" "migrate-$RUN"
listen_ip=$(pod_ip "$outside" listener) migrate_ip=$(pod_ip $DATA "migrate-$RUN")

flow() { equals "$(tcp_from "$2" "$3" "$4" "$5")" "$1"; }
# Probes are independent of each other and run in parallel; settle() fails the
# group if any of them failed.
PROBES=()
allowed() { local w=$1; shift; check B5 "allowed: $w" eventually 15 flow OPEN "$@" & PROBES+=($!); }
denied()  { local w=$1; shift; check B5 "denied:  $w" flow TIMEOUT "$@" & PROBES+=($!); }
settle()  { wait_all "${PROBES[@]}" || die "a traffic expectation was not met"; PROBES=(); }

allowed "gateway to API"            $EG "$envoy" "$api_ip" 8080
allowed "gateway to second API Pod" $EG "$envoy" "${peer/null/$api_ip}" 8080
allowed "API to database"           $APP "$api" "$pg_ip" 5432
allowed "worker to database"        $APP "$worker" "$pg_ip" 5432
allowed "migration to database"     $DATA "migrate-$RUN" "$pg_ip" 5432
for who in "$api" "$worker"; do allowed "${who%%-*} to DNS over TCP" $APP "$who" "$dns_ip" 53; done
allowed "migration to DNS over TCP" $DATA "migrate-$RUN" "$dns_ip" 53
# A real query for kube-dns.kube-system from the Pod's namespace. The name avoids
# a 10-byte label: its length byte is a newline, on which bash splits the write.
settle
udp_dns() {
  local node pid n
  read -r node pid < <(pod_process "$1" "$2")
  n=$(docker exec "$node" nsenter -t "$pid" -n timeout 4 bash -c "exec 3<>/dev/udp/$dns_ip/53; printf '\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x08kube-dns\x0bkube-system\x03svc\x07cluster\x05local\x00\x00\x01\x00\x01' >&3; head -c 4 <&3 | od -An -tx1" | tr -d ' \n')
  [[ $n == 12348?80 || $n == 12348?00 ]] && echo "answered NOERROR ($n)"
}
for who in "$api" "$worker"; do check B5 "allowed: ${who%%-*} to DNS over UDP" udp_dns $APP "$who"; done
check B5 "allowed: migration to DNS over UDP" udp_dns $DATA "migrate-$RUN"
probes_work() { equals "$(kc -n $APP get pods -l 'app.kubernetes.io/name in (api,worker)' -o json | jq '[.items[]|select(.metadata.deletionTimestamp|not)|.status.containerStatuses[0].ready]|all')" true; }
check B5 "allowed: kubelet probes from the node" probes_work

check B5 "control: open port on an unrestricted Pod" flow OPEN "$outside" outsider "$listen_ip" 8080
check B5 "control: closed port is REFUSED, not TIMEOUT" flow REFUSED "$outside" outsider "$listen_ip" 9
check B5 "control: Kubernetes API reachable without a policy" flow OPEN "$outside" outsider "$kube_ip" 443
listens() {  # <namespace> <pod> <ip> <port>: seen from the Pod's own node, which policies always admit
  docker exec "$(kc -n "$1" get pod "$2" -o jsonpath='{.spec.nodeName}')" timeout 3 bash -c "exec 3<>/dev/tcp/$3/$4" && echo "listening for its node"
}
check B5 "control: worker probe port is listening" listens $APP "$worker" "$worker_ip" 8081
check B5 "control: migration stand-in is listening" listens $DATA "migrate-$RUN" "$migrate_ip" 8080

# The client is unrestricted, so only the ingress rules of the target can drop this.
denied "ingress rule: other namespace to API"         "$outside" outsider "$api_ip" 8080
denied "ingress rule: other namespace to database"    "$outside" outsider "$pg_ip" 5432
denied "ingress rule: other namespace to worker"      "$outside" outsider "$worker_ip" 8081
denied "ingress rule: other namespace to migration"   "$outside" outsider "$migrate_ip" 8080
# The target accepts everybody, so only the egress rules of the client can drop this.
denied "egress rule: API to an unrestricted Pod"       $APP "$api" "$listen_ip" 8080
denied "egress rule: worker to an unrestricted Pod"    $APP "$worker" "$listen_ip" 8080
denied "egress rule: database to an unrestricted Pod"  $DATA $pg "$listen_ip" 8080
denied "egress rule: migration to an unrestricted Pod" $DATA "migrate-$RUN" "$listen_ip" 8080
denied "egress rule: API to Kubernetes API"            $APP "$api" "$kube_ip" 443
denied "egress rule: worker to Kubernetes API"         $APP "$worker" "$kube_ip" 443
denied "egress rule: migration to Kubernetes API"      $DATA "migrate-$RUN" "$kube_ip" 443
denied "egress rule: database to DNS"                  $DATA $pg "$dns_ip" 53
# Both sides are restricted. These show the resulting matrix, not which side acts.
denied "same namespace to API"          $APP "intruder-$RUN" "$api_ip" 8080
denied "same namespace to worker"       $APP "intruder-$RUN" "$worker_ip" 8081
denied "application namespace to database without an authorized label" $APP "intruder-$RUN" "$pg_ip" 5432
denied "data namespace to database without an authorized label" $DATA "intruder-$RUN" "$pg_ip" 5432
denied "worker to API"                  $APP "$worker" "$api_ip" 8080
denied "API to worker"                  $APP "$api" "$worker_ip" 8081
[[ $peer == null ]] || denied "API to API peer" $APP "$api" "$peer" 8080
denied "gateway to database"            $EG "$envoy" "$pg_ip" 5432
denied "gateway to worker"              $EG "$envoy" "$worker_ip" 8081
denied "database to API"                $DATA $pg "$api_ip" 8080
settle

# --- identities and privileges ------------------------------------------------
distinct() {  # without the disposable services of tests that run at the same time
  local s jobs
  s=$(kc get pods -A -l app.kubernetes.io/part-of=kyrn -o json | jq -r '[.items[]|select(.metadata.namespace|test("^kyrn-(app|data)$"))|select(.metadata.labels["app.kubernetes.io/name"]|startswith("kyrn-test-")|not)|"\(.metadata.labels["app.kubernetes.io/name"])=\(.spec.serviceAccountName)"]|unique|join(" ")')
  # The Pod of a finished migration may be gone, so its Job is examined.
  jobs=$(kc -n $DATA get jobs -l app.kubernetes.io/name=migrate -o json | jq -r '[.items[].spec.template.spec|"\(.serviceAccountName) token=\(.automountServiceAccountToken)"]|unique|join(" ")')
  equals "${s/ migrate=migrate/}, migration as $jobs" "api=api postgres=postgres worker=worker, migration as migrate token=false"
}
check B5 "each component has its own service account" distinct
# Read from the mounts of the process. Looking below /proc/<pid>/root would follow
# an absolute link such as /var/run to the node's own files and find nothing.
token_in() {  # <node> <pid>: present or absent, and an error if nothing can be seen
  local mounts; mounts=$(docker exec "$1" cat "/proc/$2/mountinfo")
  [[ $mounts == *" / / "* ]] || { echo "unreadable"; return 1; }
  if [[ $mounts == *kubernetes.io/serviceaccount* ]]; then echo present; else echo absent; fi
}
token_control() {  # the gateway controller needs a token, so the same check must see it
  local n pid; read -r n pid < <(pod_process $EG "$(pod_of $EG control-plane=envoy-gateway)")
  equals "$(token_in "$n" "$pid")" present
}
check B5 "control: an existing API token is found" token_control
controller=$(pod_of $EG control-plane=envoy-gateway)
# Observe the running processes, not the manifests. The root file system is
# read-only if the mount of "/" says so.
process_facts() {  # <namespace> <pod> -> uid, capabilities, seccomp, root file system, API token
  local n pid st root token
  read -r n pid < <(pod_process "$1" "$2")
  st=$(docker exec "$n" cat "/proc/$pid/status")
  root=$(docker exec "$n" awk '$5 == "/" {split($6, o, ","); print o[1]}' "/proc/$pid/mountinfo")
  token=$(token_in "$n" "$pid")
  awk -v root="$root" -v token="$token" '/^Uid:/{u=($2>0)} /^CapEff:/{c=($2 ~ /^0+$/)} /^NoNewPrivs:/{p=($2==1)} /^Seccomp:/{s=($2==2)}
    END{print (u?"non-root":"ROOT"), (c?"no-capabilities":"CAPABILITIES"), (p?"no-new-privs":"NEW-PRIVS"), (s?"seccomp":"NO-SECCOMP"), "root=" root, "token=" token}' <<<"$st"
}
HARD="non-root no-capabilities no-new-privs seccomp"
facts_are() { equals "$(process_facts "$1" "$2")" "$3"; }
check B5 "running API process"                 facts_are $APP "$api"       "$HARD root=ro token=absent"
check B5 "running worker process"              facts_are $APP "$worker"    "$HARD root=ro token=absent"
check B5 "running PostgreSQL process"          facts_are $DATA $pg         "$HARD root=ro token=absent"
check B5 "running Envoy process (data plane)"  facts_are $EG "$envoy"      "$HARD root=rw token=absent"
check B5 "running Envoy Gateway process (controller, uses the Kubernetes API)" facts_are $EG "$controller" "$HARD root=ro token=present"
no_permissions() {
  local sa v r
  equals "$(kc auth can-i get secrets -A)" yes >/dev/null || return 1
  for sa in kyrn-app:api kyrn-app:worker kyrn-data:postgres kyrn-data:migrate; do
    for v in "get secrets" "list pods" "create pods" "patch deployments.apps"; do
      # shellcheck disable=SC2086  # verb and resource are separate words
      r=$(kc auth can-i $v -n "${sa%:*}" --as="system:serviceaccount:$sa" 2>/dev/null || true)
      [[ $r == no ]] || { echo "$sa may $v: $r"; return 1; }
    done
  done
  echo "4 service accounts denied 4 permissions each; administrator control allowed"
}
check B5 "service accounts have no API permissions" no_permissions
admission() {  # <namespace> <image that may run there>
  local pod='{"apiVersion":"v1","kind":"Pod","metadata":{"name":"psa"},"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"c","image":"example.invalid/x","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' out
  pod=$(jq -c --arg i "$2" '.spec.containers[0].image=$i' <<<"$pod")
  kc -n "$1" create --dry-run=server -f - <<<"$pod" >/dev/null || { echo "compliant Pod rejected"; return 1; }
  if out=$(jq '.spec.containers[0].securityContext={"privileged":true}' <<<"$pod" | kc -n "$1" create --dry-run=server -f - 2>&1); then echo "privileged Pod accepted"; return 1; fi
  grep -oE 'violates PodSecurity "restricted[^"]*"' <<<"$out"
}
for ns in $APP $DATA kyrn-gateway; do check B5 "privileged Pod denied, compliant Pod accepted in $ns" admission "$ns" "$IMAGE_POSTGRES"; done
check B5 "privileged Pod denied, compliant Pod accepted in $EG" admission "$EG" "$IMAGE_ENVOY"
as_role() { kc -n $DATA exec $pg -- bash -c 'PGPASSWORD=$(cat "/run/secrets/kyrn/$1-password") psql -X -At -h 127.0.0.1 -U "kyrn_$1" -d kyrn -c "$2"' - "$1" "$2" 2>&1; }
db_denied() { local o; if o=$(as_role "$1" "$2"); then echo "allowed: $o"; return 1; fi; grep -m1 -E 'permission denied|must be owner' <<<"$o"; }
reads() { [[ $(as_role "$1" 'SELECT count(*) >= 0 FROM jobs') == t ]] && echo "SELECT allowed"; }
check B5 "control: API role can read jobs" reads api
check B5 "API role cannot modify jobs" db_denied api "UPDATE jobs SET status='failed' WHERE false"
check B5 "API role cannot write results" db_denied api "DELETE FROM job_results WHERE false"
check B5 "control: worker role can read jobs" reads worker
check B5 "worker role cannot create jobs" db_denied worker "INSERT INTO jobs (idempotency_key, payload_hash, observations, accepted_by) VALUES ('x', sha256('x'), '{1}', 'x')"
wrong_password() { local o; if o=$(kc -n $DATA exec $pg -- env PGPASSWORD=wrong psql -h 127.0.0.1 -U kyrn_api -d kyrn -c 'SELECT 1' 2>&1); then return 1; fi; grep -m1 -o 'password authentication failed' <<<"$o"; }
check B5 "wrong database password is rejected" wrong_password
exact_image() {
  local want ids
  if [[ $STACK == gitops ]]; then want=$("$KYRN_BIN/crane" manifest "$IMAGE_REFERENCE" | jq -er '.config.digest|ltrimstr("sha256:")')
  else want=$(docker save "$IMAGE_REFERENCE" | tar -xOf - manifest.json | jq -r '.[0].Config' | sed -E 's#.*/##; s#\.json$##'); fi
  for n in $(expected_workers); do [[ $(node_image_id "$n") == "sha256:$want" ]] || { echo "$n has another image"; return 1; }; done
  ids=$(kc -n $APP get pods -l 'app.kubernetes.io/name in (api,worker)' -o json | jq -r '.items[].spec.containers[0].image' | sort -u)
  equals "$ids" "$IMAGE_REFERENCE" >/dev/null || return 1
  for pod in "$api" "$worker"; do
    read -r n _ < <(pod_process $APP "$pod")
    cid=$(kc -n $APP get pod "$pod" -o jsonpath='{.status.containerStatuses[0].containerID}')
    [[ $(docker exec "$n" crictl inspect -o json "${cid#containerd://}" | jq -r '.status.imageId // .status.imageRef') == *"$want"* ]] || { echo "$pod runs another image"; return 1; }
  done
  echo "sha256:$want on every worker and in the running containers"
}
check B5 "running containers use the exact build" exact_image
