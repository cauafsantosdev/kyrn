#!/usr/bin/env bash
# C8: admission control that fails. While Kyverno hangs, crashes, is replaced or rolls
# out again, new Pods of the workload are refused, running ones keep serving and other
# namespaces are not affected. Scaled to zero, Kyverno removes its own webhooks and
# nothing is checked: Argo CD has to bring it back, and the open time is measured.
#
# Two observers run during every disturbance:
#   - A forbidden Pod is tried every 250 ms, in turn against both policies. This is a
#     sample. An opening between two attempts would not be seen.
#   - Every change of Kyverno's webhook configurations is recorded by a watch, so one
#     that disappears or stops failing closed is seen, however short it is.
# The scaling to zero shows that both can see an opening.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts admission control; use: make resilience INSTANCE=$INSTANCE"
FROZEN=() OBSERVERS=() INTERVAL=250
W=$(mktemp -d "$STATE_DIR/.failure.XXXXXX")   # holds the client key of the instance for a while
thaw() { ((${#FROZEN[@]} == 0)) || docker exec "${FROZEN[0]}" kill -CONT "${FROZEN[1]}" 2>/dev/null || true; FROZEN=(); }
stop_observers() { local p; for p in "${OBSERVERS[@]}"; do kill -TERM "$p" 2>/dev/null || true; done; for p in "${OBSERVERS[@]}"; do wait "$p" || true; done; OBSERVERS=(); }
trap 'rc=$?; thaw; stop_observers; rm -rf -- "$W"; exit "$rc"' EXIT
DEPLOYMENT=kyverno-admission-controller
pod_json() {  # <image>
  jq -cn --arg n "failure-$RUN" --arg i "$1" '{apiVersion:"v1",kind:"Pod",metadata:{name:$n},spec:{securityContext:{runAsNonRoot:true,runAsUser:65532,seccompProfile:{type:"RuntimeDefault"}},
    containers:[{name:"c",image:$i,securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}}}]}}'
}
attempt() { KC_TIMEOUT=60s kc -n "$1" create --dry-run=server -o name -f - <<<"$(pod_json "${2:-$IMAGE_PUBLISHED}")"; }  # <namespace> [image]
no_answer() { refuses "failed calling webhook" attempt kyrn-app "$@"; }
unsigned_denied() { refuses "no signatures found" attempt kyrn-app "$IMAGE_UNSIGNED"; }
kyverno_pod() { kc -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o json | jq -er '[.items[]|select(.metadata.deletionTimestamp==null)]|if length==1 then .[0].metadata.name else error("not exactly one Pod") end'; }

# --- the first observer: attempts --------------------------------------------------------
# Neither Pod needs a registry to be judged: the one in kyrn-app has a tag instead of a
# digest, the one next to the gateway is not in the list.
(umask 077
  "$KYRN_BIN/kubectl" --kubeconfig="$KCFG" config view --raw -o json > "$W/config"
  for f in client-certificate-data client-key-data; do jq -r --arg f "$f" '.users[0].user[$f]|@base64d' "$W/config" > "$W/$f"; done
  jq -r '.clusters[0].cluster["certificate-authority-data"]|@base64d' "$W/config" > "$W/ca")
API_SERVER=$(jq -r '.clusters[0].cluster.server' "$W/config"); rm "$W/config"
pod_json "$ID_IMAGE:src-$BUILD_ID" > "$W/kyrn-app"
pod_json "$IMAGE_UNSIGNED" > "$W/envoy-gateway-system"
cat > "$W/try" <<'T'
#!/usr/bin/env bash
# One attempt: denied (judged), closed (refused without a judgement), OPEN or another word
W=${0%/*}; ns=kyrn-app; ((RANDOM % 2)) || ns=envoy-gateway-system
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
counts() { awk '$1=="result" {n[$3]++} END {for (k in n) print k "=" n[k]}' "$W/$1.samples" | LC_ALL=C sort | paste -sd' '; }
seen() { grep -cE "^result [0-9]+ $2" "$W/$1.samples" || true; }

# --- the second observer: the webhook configurations -----------------------------------------
KINDS=(validatingwebhookconfigurations mutatingwebhookconfigurations)
SUMMARY='{name:.metadata.name,webhooks:([.webhooks[]?|"\(.name)=\(.failurePolicy)"]|sort)}'
baseline() { local k; for k in "${KINDS[@]}"; do kc get "$k" -l webhook.kyverno.io/managed-by=kyverno -o json | jq -c ".items[]|$SUMMARY"; done; }
follow() { exec "$KYRN_BIN/kubectl" --kubeconfig="$KCFG" --context="$KCTX" --request-timeout=0 get "$1" -l webhook.kyverno.io/managed-by=kyverno -o json --watch --output-watch-events > "$2"; }
# Recorded events that take something away from the undisturbed state: a deleted
# configuration, a webhook that is missing or one with another failure policy.
openings() {
  jq -r --slurpfile base "$W/baseline" ".type as \$type | .object | $SUMMARY"' as $e | ($base[]|select(.name==$e.name).webhooks-$e.webhooks) as $lost
    | if $type=="DELETED" then "\($e.name) deleted" elif $lost!=[] then "\($e.name) without \($lost|join(","))" else empty end' "$W/$1".watch.* | LC_ALL=C sort | uniq -c | sed 's/^ *//' | paste -sd';'
}
events() { jq -r .type "$W/$1".watch.* | LC_ALL=C sort | uniq -c | awk '{print $2 "=" $1}' | paste -sd' '; }

observe() {  # <name>: until observed
  local k; OBSERVED=$1
  for k in "${KINDS[@]}"; do follow "$k" "$W/$1.watch.$k" & OBSERVERS+=($!); done
  "$KYRN_ROOT/tests/workload/prober.sh" run "$W/$1.samples" "$INTERVAL" "$W/try" "$API_SERVER" & OBSERVERS+=($!)
  sleep 3   # the undisturbed state first
}
observed() {  # end the observation, and note how many observers were still there
  local p; ALIVE=0
  for p in "${OBSERVERS[@]}"; do ! kill -0 "$p" 2>/dev/null || ALIVE=$((ALIVE + 1)); done
  stop_observers
  [[ -n ${EVIDENCE_DIR:-} ]] || return 0
  cp "$W/$OBSERVED.samples" "$EVIDENCE_DIR/gitops-failure.$OBSERVED.samples"
  jq -c "{type} + (.object | $SUMMARY)" "$W/$OBSERVED".watch.* > "$EVIDENCE_DIR/gitops-failure.$OBSERVED.webhooks"
}
# stayed_closed <closed|any>: "closed" demands that at least one attempt met the outage.
stayed_closed() {
  local n=$OBSERVED s o p
  s=$(counts "$n") o=$(openings "$n")
  [[ $s != *OPEN* && -z $o ]] || { echo "admission was open: $s; $o"; return 1; }
  ((ALIVE == 3)) || { echo "an observer ended early ($ALIVE of 3 left)"; return "$INCONCLUSIVE"; }
  p=$("$KYRN_ROOT/tests/workload/prober.sh" summary "$W/$n.samples" "$INTERVAL") || { echo "$p"; return "$INCONCLUSIVE"; }
  [[ $s != *other* && $s != *unreachable* ]] || { echo "unexpected answers: $s"; return "$INCONCLUSIVE"; }
  (($(seen "$n" denied:kyrn-app) > 0 && $(seen "$n" denied:envoy) > 0)) || { echo "not both policies were asked: $s"; return "$INCONCLUSIVE"; }
  [[ $1 == any ]] || (($(seen "$n" closed) > 0)) || { echo "the outage was not met: $s"; return "$INCONCLUSIVE"; }
  echo "$s; webhook events: $(events "$n")"
}
# The end is a judgement of both policies in a row, after the disturbance.
judged_again() { local i; for i in 1 2 3 4 5 6; do [[ $("$W/try" "$API_SERVER") == denied:* ]] || return 1; done; }

baseline > "$W/baseline"
both_fail_closed() { local w; for w in ivpol.validate vpol.validate; do jq -r '.webhooks[]' "$W/baseline" | grep "^$w.*=Fail\$" || { echo "no webhook $w that fails closed"; return 1; }; done; }
check C8 "baseline: the webhooks of both policies fail closed" both_fail_closed
check C8 "control: a signed Pod is accepted" attempt kyrn-app
check C8 "control: an unsigned Pod is denied" unsigned_denied
START=$(images)

# An unsigned image, for the whole path to the registry, tried without a pause until
# <command> succeeds and at least <n> attempts were refused without a judgement.
closed_until() {  # <n> <command...>
  local out min=$1 missed=0 judged=0 end=$((SECONDS + 240)); shift
  while ((SECONDS < end)); do
    if out=$(attempt kyrn-app "$IMAGE_UNSIGNED" 2>&1); then echo "accepted after $missed refusals"; return 1; fi
    case $out in
      *"failed calling webhook"*) missed=$((missed + 1)) ;;
      *"no signatures found"*) judged=$((judged + 1)); ((missed < min)) || ! "$@" >/dev/null 2>&1 || { echo "$missed attempts refused without a verdict, $judged denied"; return 0; } ;;
      *) echo "unexpected answer: $out"; return "$INCONCLUSIVE" ;;
    esac
  done
  echo "Kyverno did not answer again, or the outage was not seen ($missed)"; return "$INCONCLUSIVE"
}

observe hang
read -r -a FROZEN < <(pod_process kyverno "$(kyverno_pod)")
docker exec "${FROZEN[0]}" kill -STOP "${FROZEN[1]}"
check C8 "while Kyverno hangs, a signed Pod is refused" no_answer
check C8 "another namespace still accepts Pods" attempt default
check C8 "the running workload keeps serving" works
check C8 "and is unchanged" equals "$(images)" "$START"
thaw
check C8 "the signed Pod is accepted again" eventually 120 attempt kyrn-app
check C8 "both policies judge again after the hang" eventually 60 judged_again
observed
check C8 "hang: no forbidden Pod was accepted in any sample" stayed_closed closed

observe crash
pod=$(kyverno_pod); read -r node pid < <(pod_process kyverno "$pod")
docker exec "$node" kill -KILL "$pid"
check C8 "crash: unsigned Pods are refused until Kyverno judges again" closed_until 1 true
check C8 "both policies judge again after the crash" eventually 60 judged_again
check C8 "it was a restart of the container in the same Pod" yields "$pod" kyverno_pod
observed
check C8 "crash: no forbidden Pod was accepted in any sample" stayed_closed closed

observe deletion
kc -n kyverno delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1
check C8 "deleted Pod: unsigned Pods are refused until Kyverno judges again" closed_until 1 true
check C8 "both policies judge again after the deletion" eventually 60 judged_again
check C8 "after the restart the signed Pod is accepted" eventually 120 attempt kyrn-app
observed
check C8 "deleted Pod: no forbidden Pod was accepted in any sample" stayed_closed closed

# The new Pod starts before the old one ends, so there may be no outage at all.
old=$(kyverno_pod)
rolled_out() {
  kc -n kyverno get deployment "$DEPLOYMENT" -o json | jq -e '.metadata.generation as $g | .status | .observedGeneration==$g and .replicas==1 and .updatedReplicas==1 and .availableReplicas==1' && absent -n kyverno pod "$old"
}
observe rollout
kc -n kyverno rollout restart "deployment/$DEPLOYMENT" >/dev/null
check C8 "rollout restart: unsigned Pods are refused until the old Pod is gone" closed_until 0 rolled_out
check C8 "another Pod of Kyverno judges now" differs "$(kyverno_pod)" "^$DEPLOYMENT-" "$old"
check C8 "both policies judge after the rollout" eventually 60 judged_again
check C8 "after the rollout the signed Pod is accepted" eventually 120 attempt kyrn-app
observed
check C8 "rollout restart: no forbidden Pod was accepted in any sample" stayed_closed any
check C8 "the workload is unchanged by all of this" equals "$(images)" "$START"
check C8 "and works" works

opened() { attempt kyrn-app "$IMAGE_UNSIGNED"; }
observe zero
kc -n kyverno scale deployment "$DEPLOYMENT" --replicas=0 >/dev/null
check C8 "known limit: scaled to zero, Kyverno checks nothing" eventually 60 opened
began=$(mono_ms)
check C8 "Argo CD brings it back and unsigned Pods are denied again" eventually 300 unsigned_denied
measured C8 "$began" "without a check after scaling to zero"
check C8 "both policies judge again" eventually 60 judged_again
# The control of the observers: an opening that is known has to be found by both.
observed
found() {
  local s o; s=$(counts zero) o=$(openings zero)
  [[ $s == *OPEN:kyrn-app* && $s == *OPEN:envoy-gateway-system* ]] || { echo "the attempts did not find it: $s"; return 1; }
  [[ $o == *deleted* ]] || { echo "the watch did not find it: '$o'"; return 1; }
  echo "$s; $o"
}
check C8 "control: both observers see this opening" found
check C8 "the workload is unchanged" equals "$(images)" "$START"
check C8 "every Application is synchronized and healthy" eventually 180 applications_ready
