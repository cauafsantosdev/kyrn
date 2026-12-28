#!/usr/bin/env bash
# C8: the first answers of Kyverno after every start of its process.
#   recovery.sh --interrupt [rounds]
# A process that answers before it has loaded its policies accepts everything, although
# its webhooks fail closed. Kyverno did that up to v1.20.0. Such a moment lasts for
# milliseconds, so attempts at a fixed interval mostly miss it.
#
# Each round has two starts: a new Pod after the old one was deleted, and a killed process
# in the same Pod. During each start two paths are observed without a pause:
#   direct  Admission reviews from the node to the address of the Pod, one loop for each
#           policy. This shows what the process answers, wherever the Service leads.
#   api     Forbidden Pods through the API server, as in gitops/failure but every 40 ms.
# All rounds are run and all samples are kept, whatever they show. The result is again a
# sample: it limits how often a start can be open and does not prove that it never is.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts admission control; use: make resilience INSTANCE=$INSTANCE"
ROUNDS=${2:-3} INTERVAL=40
[[ $ROUNDS =~ ^[1-9][0-9]?$ ]] || die "rounds: 1 to 99"
W=$(mktemp -d "$STATE_DIR/.recovery.XXXXXX")   # holds the client key of the instance for a while
# shellcheck source=tests/gitops/observers.sh
source "$KYRN_ROOT/tests/gitops/observers.sh"
DIRECT=''
stop_direct() { [[ -z $DIRECT ]] || { exec {STDIN_FD}>&-; wait "$DIRECT" 2>/dev/null || true; }; DIRECT=''; }
trap 'rc=$?; stop_direct; stop_observers; rm -rf -- "$W"; exit "$rc"' EXIT
trap 'exit 143' TERM; trap 'exit 130' INT
prepare_attempts
STARTS=$OUT/$GROUP.starts.jsonl

# --- the direct path ----------------------------------------------------------------------
review() {  # <namespace> <Pod JSON>
  jq -c --arg ns "$1" '{apiVersion:"admission.k8s.io/v1",kind:"AdmissionReview",request:{uid:"00000000-0000-4000-8000-000000000000",
    kind:{group:"",version:"v1",kind:"Pod"},resource:{group:"",version:"v1",resource:"pods"},requestKind:{group:"",version:"v1",kind:"Pod"},requestResource:{group:"",version:"v1",resource:"pods"},
    name:.metadata.name,namespace:$ns,operation:"CREATE",dryRun:true,userInfo:{username:"kubernetes-admin",groups:["system:masters","system:authenticated"]},object:(.metadata.namespace=$ns)}}' <<<"$2"
}
webhook_path() { kc get validatingwebhookconfigurations -l webhook.kyverno.io/managed-by=kyverno -o json | jq -er --arg w "$1.validate" '[.items[].webhooks[]|select(.name|startswith($w))|.clientConfig.service.path]|if length==1 then .[0] else error("not one webhook of \($w)") end'; }
# Runs on the node, because nothing else may talk to the Pod without a pause. It ends
# with its standard input, and writes: <time in us> <policy> <answer>
cat > "$W/node.sh" <<'N'
ip=$1; shift
d=$(mktemp -d /run/kyrn-recovery.XXXXXX); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$d"' EXIT
ask() {  # <policy> <path> <body>
  local out rc
  while :; do
    t=${EPOCHREALTIME/./} rc=0
    out=$(curl -sk --connect-timeout 0.1 -m 5 --resolve "kyverno-svc.kyverno.svc:9443:$ip" -H 'Content-Type: application/json' --data-binary "@$3" "https://kyverno-svc.kyverno.svc:9443$2") || rc=$?
    case $rc:$out in
      0:*'"allowed":true'*) echo "$t $1 allowed" ;; 0:*'"allowed":false'*) echo "$t $1 denied" ;;
      0:*) echo "$t $1 other" ;; *) echo "$t $1 down:$rc" ;;
    esac
    [[ -z ${ONCE:-} ]] || return 0
  done
}
while (($# > 0)); do base64 -d <<<"$3" > "$d/$1"; if [[ -n ${ONCE:-} ]]; then ask "$1" "$2" "$d/$1"; else ask "$1" "$2" "$d/$1" & fi; shift 3; done
[[ -n ${ONCE:-} ]] || timeout 240 cat > /dev/null
N
NODE_SCRIPT=$(< "$W/node.sh")
SIGNATURE_PATH=$(webhook_path ivpol) GATEWAY_PATH=$(webhook_path vpol)
body() { review "$1" "$(pod_json "$2")" | base64 -w0; }
FORBIDDEN=(signature "$SIGNATURE_PATH" "$(body kyrn-app "$ID_IMAGE:src-$BUILD_ID")" gateway "$GATEWAY_PATH" "$(body envoy-gateway-system "$IMAGE_UNSIGNED")")
APPROVED=(signature "$SIGNATURE_PATH" "$(body kyrn-app "$IMAGE_POSTGRES")" gateway "$GATEWAY_PATH" "$(body envoy-gateway-system "$IMAGE_ENVOY")")
ask_directly() {  # <file> <node> <ip>: until stop_direct
  mkfifo "$W/stdin"; docker exec -i "$2" bash -c "$NODE_SCRIPT" - "$3" "${FORBIDDEN[@]}" < "$W/stdin" > "$1" & DIRECT=$!
  exec {STDIN_FD}> "$W/stdin"; rm "$W/stdin"
}
ask_once() { docker exec -e ONCE=1 "$NODE" bash -c "$NODE_SCRIPT" - "$IP" "$@" | cut -d' ' -f2- | paste -sd' '; }
locate() {  # <pod>: sets NODE and IP
  read -r NODE IP < <(kc -n kyverno get pod "$1" -o json | jq -r '"\(.spec.nodeName) \(.status.podIP // "")"'); [[ -n $IP ]]
}

# --- one start ---------------------------------------------------------------------------------
# Enough was seen when both policies denied 20 times in a row and the API path judges.
judges() {
  local p; for p in signature gateway; do [[ $(grep " $p " "$1" | tail -n 20 | grep -c ' denied$') == 20 ]] || return 1; done
  judged_again
}
ready() { kc -n kyverno get pod "$1" -o json | jq -e --argjson n "$2" '.status.containerStatuses[0]|.ready and .restartCount==$n'; }
restarts() { kc -n kyverno get pod "$1" -o json | jq -r '.status.containerStatuses[0].restartCount'; }
# One line for each start. "blind" is the longest time between the last sign of a process
# that does not listen and its first answer, for one policy: an opening inside is not seen.
summarize() {  # <round> <start> <direct samples> <api samples> <complete>
  local d
  d=$(awk '{n[$2 " " $3]++; if ($3 ~ /^down/) {down[$2]++; last[$2]=$1; first[$2]=0; ok[$2]=0} else {if ($2 in down && !first[$2]) {first[$2]=$1; b=($1-last[$2])/1000; if (b>blind) blind=b} if ($3=="denied") ok[$2]++; else bad[$3]++}}
    END {printf "{\"down\":%d,\"denied\":%d,\"allowed\":%d,\"other\":%d,\"blind_ms\":%d,\"seen\":%s}", down["signature"]+down["gateway"], n["signature denied"]+n["gateway denied"], bad["allowed"], bad["other"], blind,
      (down["signature"] && down["gateway"] && ok["signature"] && ok["gateway"]) ? "true" : "false"}' "$3")
  jq -cn --argjson r "$1" --arg s "$2" --argjson d "$d" --arg a "$(counts "$4")" --argjson open "$(seen "$4" OPEN)" --argjson pause "$(longest_pause "$4")" --argjson c "$5" \
    '{round:$r,start:$s,complete:$c,direct:$d,api:{open:$open,answers:$a,longest_pause_ms:$pause}}' | tee -a "$STARTS" >&2
}
start_api() { "$KYRN_ROOT/tests/workload/prober.sh" run "$1" "$INTERVAL" "$W/try" "$API_SERVER" & OBSERVERS+=($!); }
start_of() {  # <round> <pod|process>
  local n base=$OUT/$GROUP.$1.$2 pod complete=true; pod=$(kyverno_pod)
  start_api "$base.api"; sleep 0.5
  if [[ $2 == pod ]]; then
    kc -n kyverno delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1
    # The address is known while the init container runs, before the process starts.
    located() { pod=$(kyverno_pod) && locate "$pod"; }
    for ((n = 0; n < 600; n++)); do ! located 2>/dev/null || break; sleep 0.05; done
    ask_directly "$base.direct" "$NODE" "$IP"; n=0
  else
    locate "$pod"; ask_directly "$base.direct" "$NODE" "$IP"; sleep 0.5
    n=$(($(restarts "$pod") + 1)); read -r _ pid < <(pod_process kyverno "$pod")
    docker exec "$NODE" kill -KILL "$pid"
  fi
  eventually 180 ready "$pod" "$n" >/dev/null && eventually 30 judges "$base.direct" >/dev/null || complete=false
  stop_direct; stop_observers
  # The same question with approved images: the process does not simply deny everything.
  eventually 30 yields "$ALLOWED" ask_once "${APPROVED[@]}" >/dev/null || complete=false
  summarize "$1" "$2" "$base.direct" "$base.api" "$complete"
}

ALLOWED="signature allowed gateway allowed"
locate "$(kyverno_pod)"
running() { kc -n kyverno get pod "$(kyverno_pod)" -o json | jq -r '.status.containerStatuses[0]|"\(.image) \(.imageID)"'; }
check C8 "Kyverno under test" running
check C8 "direct control: a review with approved images images is allowed" yields "$ALLOWED" ask_once "${APPROVED[@]}"
check C8 "direct control: a review with forbidden images is denied" yields "signature denied gateway denied" ask_once "${FORBIDDEN[@]}"
for ((round = 1; round <= ROUNDS; round++)); do start_of "$round" pod; start_of "$round" process; done

all_closed() {
  jq -rs --argjson n $((2 * ROUNDS)) 'def t(f): map(f)|add;
    ([.[]|select(.direct.allowed>0)]|length) as $d | ([.[]|select(.api.open>0)]|length) as $a | ([.[]|select(.complete and .direct.seen and .direct.other==0|not)]|length) as $u
    | "\(length) starts: \($d) answered \"allowed\" directly (\(t(.direct.allowed)) of \(t(.direct.allowed+.direct.denied)) answers), \($a) accepted a Pod through the API (\(t(.api.open)) Pods), \($u) not fully observed; blind for at most \(map(.direct.blind_ms)|max) ms (direct) and \(map(.api.longest_pause_ms)|max) ms (API)",
      (if $d+$a>0 then "open" elif $u>0 or length!=$n then "unknown" else "closed" end)' "$STARTS" > "$W/verdict"
  head -n 1 "$W/verdict"
  case $(tail -n 1 "$W/verdict") in closed) ;; open) return 1 ;; *) return "$INCONCLUSIVE" ;; esac
}
check C8 "no start of Kyverno accepts a forbidden Pod before it knows the policies" all_closed
check C8 "after the starts the signed Pod is accepted" eventually 60 attempt kyrn-app
check C8 "and an unsigned one is denied" eventually 60 unsigned_denied
