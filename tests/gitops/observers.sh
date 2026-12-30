#!/usr/bin/env bash
# Observers of admission control, shared by the groups that disturb it. Source this
# after tests/gitops/lib.sh.
#
# Everything observed is written to its final place at once (OUT, the evidence of the
# run), so a failed check, a signal or a kill loses nothing. Only the client key is kept
# apart, in W, and removed at the end.
# shellcheck disable=SC2034

OUT=${EVIDENCE_DIR:-$W} GROUP=${EVIDENCE_GROUP:-gitops/observers}; GROUP=${GROUP//\//-}
DEPLOYMENT=kyverno-admission-controller
pod_json() {  # <image>
  jq -cn --arg n "observed-$RUN" --arg i "$1" '{apiVersion:"v1",kind:"Pod",metadata:{name:$n},spec:{securityContext:{runAsNonRoot:true,runAsUser:65532,seccompProfile:{type:"RuntimeDefault"}},
    containers:[{name:"c",image:$i,securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}}}]}}'
}
attempt() { KC_TIMEOUT=60s kc -n "$1" create --dry-run=server -o name -f - <<<"$(pod_json "${2:-$IMAGE_PUBLISHED}")"; }  # <namespace> [image]
unsigned_denied() { refuses "no signatures found" attempt kyrn-app "$IMAGE_UNSIGNED"; }
kyverno_pod() { kc -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o json | jq -er '[.items[]|select(.metadata.deletionTimestamp==null)]|if length==1 then .[0].metadata.name else error("not exactly one Pod") end'; }

# --- attempts through the API server ---------------------------------------------------
# One forbidden Pod for each of the two policies. Neither needs a registry to be judged:
# the one in kyrn-app has a tag instead of a digest, the one next to the gateway is not
# in the list.
prepare_attempts() {
  (umask 077
    "$KYRN_BIN/kubectl" --kubeconfig="$KCFG" config view --raw -o json > "$W/config"
    for f in client-certificate-data client-key-data; do jq -r --arg f "$f" '.users[0].user[$f]|@base64d' "$W/config" > "$W/$f"; done
    jq -r '.clusters[0].cluster["certificate-authority-data"]|@base64d' "$W/config" > "$W/ca")
  API_SERVER=$(jq -r '.clusters[0].cluster.server' "$W/config"); rm "$W/config"
  pod_json "$ID_IMAGE:src-$BUILD_ID" > "$W/kyrn-app"
  pod_json "$IMAGE_UNSIGNED" > "$W/envoy-gateway-system"
  cat > "$W/try" <<'T'
#!/usr/bin/env bash
# One attempt: denied (judged), closed (refused without a judgement), OPEN or another word.
# Even numbers ask the policy of kyrn-app, odd ones that of the gateway.
W=${0%/*}; ns=kyrn-app; ((PROBE_N % 2 == 0)) || ns=envoy-gateway-system
out=$(curl -sS --noproxy '*' -m 60 --cacert "$W/ca" --cert "$W/client-certificate-data" --key "$W/client-key-data" -H 'Content-Type: application/json' \
  -w '\n%{http_code}' --data-binary "@$W/$ns" "$1/api/v1/namespaces/$ns/pods?dryRun=All" 2>&1) || { echo unreachable; exit; }
case $out in
  *$'\n'201) echo "OPEN:$ns" ;;
  *"does not have a digest"* | *"not in the list of approved digests"*) echo "denied:$ns" ;;
  *"failed calling webhook"*) echo "closed:$ns" ;;
  *) echo "other:${out##*$'\n'}" ;;
esac
T
  chmod 700 "$W/try"
}
counts() { awk '$1=="result" {n[$3]++} END {for (k in n) print k "=" n[k]}' "$1" | LC_ALL=C sort | paste -sd' '; }
seen() { grep -cE "^result [0-9]+ $2" "$1" || true; }  # <samples> <status>
# The longest time in which a policy was not asked: an opening that fits in there can
# be missed. Requests alternate, so their parity names the policy.
longest_pause() { awk '$1=="start" {p=$2%2; if (p in at && $3-at[p]>max) max=$3-at[p]; at[p]=$3} END {print max+0}' "$1"; }
alternates() {  # every answer has to come from the policy that was due
  awk '$1=="result" && $3 ~ /:(kyrn-app|envoy-gateway-system)$/ {want=$2%2 ? "envoy-gateway-system" : "kyrn-app"; if ($3 !~ (":" want "$")) {print "request " $2 " asked " $3; exit 1}}' "$1"
}
judged_again() { local i; for i in 0 1 2 3 4 5; do [[ $(PROBE_N=$i "$W/try" "$API_SERVER") == denied:* ]] || return 1; done; }

# --- the webhook configurations ----------------------------------------------------------
KINDS=(validatingwebhookconfigurations mutatingwebhookconfigurations)
# Everything that decides what is checked, by whom and what happens on failure. Only the
# CA is left out: a wrong one refuses requests, and Kyverno replaces it in normal operation.
WEBHOOKS='{name:.metadata.name,webhooks:([.webhooks[]?|del(.clientConfig.caBundle)]|sort_by(.name))}'
webhook_configurations() { local k; for k in "${KINDS[@]}"; do kc get "$k" -l webhook.kyverno.io/managed-by=kyverno -o json | jq -cS ".items[]|$WEBHOOKS"; done; }
OBSERVERS=()   # processes to end; a reader ends by itself after its source
READERS=()
follow() {  # <kind> <file>
  mkfifo "$W/follow.$1"
  jq -cS --unbuffered "{at:(now*1000|floor),type} + (.object|$WEBHOOKS)" < "$W/follow.$1" > "$2" & READERS+=($!)
  (exec "$KYRN_BIN/kubectl" --kubeconfig="$KCFG" --context="$KCTX" --request-timeout=0 get "$1" -l webhook.kyverno.io/managed-by=kyverno -o json \
    --watch --output-watch-events > "$W/follow.$1") & OBSERVERS+=($!)
}
stop_observers() {
  local p
  for p in "${OBSERVERS[@]}"; do kill -TERM "$p" 2>/dev/null || true; done
  for p in "${OBSERVERS[@]}" "${READERS[@]}"; do wait "$p" 2>/dev/null || true; done
  OBSERVERS=() READERS=(); rm -f -- "$W"/follow.*
}
# Every difference from the undisturbed state, by field. Repeated events with the same
# content are none.
webhook_changes() {  # <undisturbed> <events...>
  local base=$1; shift
  jq -r --slurpfile base "$base" '. as $e | ([$base[]|select(.name==$e.name)]|first) as $b
    | if $e.type=="DELETED" then "\($e.name) deleted" elif $b==null then "\($e.name) is new"
      else (($b.webhooks|map({key:.name,value:.})|from_entries) as $was | ($e.webhooks|map({key:.name,value:.})|from_entries) as $is
        | (($was+$is)|keys[]) as $n
        | if $is[$n]==null then "\($e.name) without \($n)" elif $was[$n]==null then "\($e.name) with \($n)"
          else (($was[$n]+$is[$n])|keys[]) as $f | select($was[$n][$f]!=$is[$n][$f]) | "\($e.name): \($f) of \($n)" end) end' "$@" |
    LC_ALL=C sort | uniq -c | sed 's/^ *//' | paste -sd';'
}
webhook_events() { jq -r .type "$@" | LC_ALL=C sort | uniq -c | awk '{print $2 "=" $1}' | paste -sd' '; }

# Pin the running admission container. A restart in progress invalidates the
# observation. Never retry a signal against the replacement.
admission_target() {
  local pod=$1 node uid cid pid tasks identity
  identity=$(kc -n kyverno get pod "$pod" -o json | jq -er --arg pod "$pod" '
    select(.metadata.name==$pod and .metadata.namespace=="kyverno" and
           .metadata.deletionTimestamp==null and
           .metadata.labels["app.kubernetes.io/component"]=="admission-controller")
    | .status.containerStatuses as $s
    | select(($s|length)==1 and $s[0].name=="kyverno" and ($s[0].state.running|type)=="object")
    | [.spec.nodeName, .metadata.uid, ($s[0].containerID|capture("^containerd://(?<id>[a-f0-9]{64})$").id)]
    | select(all(.[]; type=="string" and test("^[a-z0-9.-]+$"))) | join(" ")') || return 1
  read -r node uid cid <<< "$identity"
  is_expected_node "$node" || return 1
  pid=$(docker exec "$node" crictl inspect -o json "$cid" |
    jq -er --arg cid "$cid" --arg uid "$uid" --arg pod "$pod" '
      .status as $s | $s.labels as $l
      | select($s.id==$cid and $s.state=="CONTAINER_RUNNING" and $s.metadata.name=="kyverno"
          and $l["io.kubernetes.pod.uid"]==$uid and $l["io.kubernetes.pod.name"]==$pod
          and $l["io.kubernetes.pod.namespace"]=="kyverno")
      | .info.pid | numbers | select(.>1 and .<=4194304 and floor==.)') || return 1
  tasks=$(docker exec "$node" ctr -n k8s.io tasks ls) || return 1
  awk -v id="$cid" -v pid="$pid" '$1==id {n++; ok=($2==pid && $3=="RUNNING")} END {exit !(n==1 && ok)}' <<< "$tasks" || return 1
  echo "$identity $pid"
}

# Address only the init task by full ID. PID reuse cannot redirect a shell kill.
signal_admission() {
  local signal=$1 pod=$2 target node uid cid pid
  case $signal in STOP|KILL|CONT) ;; *) return "$INCONCLUSIVE" ;; esac
  if ! target=$(admission_target "$pod") || [[ $target != "$3" ]]; then
    echo "Cannot confirm admission task for $pod ($signal)" >&2
    return "$INCONCLUSIVE"
  fi
  read -r node uid cid pid <<< "$target"
  docker exec "$node" ctr -n k8s.io tasks kill --signal "SIG$signal" "$cid" || return "$INCONCLUSIVE"
}

crash_admission() {
  local target
  target=$(admission_target "$1") || return "$INCONCLUSIVE"
  [[ -z ${2:-} || ${target%% *} == "$2" ]] || return "$INCONCLUSIVE"
  signal_admission KILL "$1" "$target"
}
