#!/usr/bin/env bash
# C8: admission control that fails. While Kyverno hangs, crashes, is replaced or rolls
# out again, new Pods of the workload are refused, running ones keep serving and other
# namespaces are not affected. Scaled to zero, Kyverno removes its own webhooks and
# nothing is checked: Argo CD has to bring it back, and the open time is measured.
#
# Two observers run during every disturbance:
#   - A forbidden Pod is tried every 250 ms, alternately against the two policies, so
#     each of them is asked every 500 ms. This is a sample. An opening between two
#     attempts would not be seen. How long that can be is part of the result.
#   - A watch records every change of the content of Kyverno's webhook configurations:
#     rules, selectors, conditions, target and what happens on failure. It cannot see an
#     opening inside Kyverno. The group gitops/recovery looks for those.
# The scaling to zero shows that both can see an opening.
# Interrupts deployments on purpose and runs only with --interrupt.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${1:-} == --interrupt ]] || die "this group interrupts admission control; use: make resilience INSTANCE=$INSTANCE"
FROZEN=() INTERVAL=250
W=$(mktemp -d "$STATE_DIR/.failure.XXXXXX")   # holds the client key of the instance for a while
# shellcheck source=tests/gitops/observers.sh
source "$KYRN_ROOT/tests/gitops/observers.sh"
thaw() { ((${#FROZEN[@]} == 0)) || docker exec "${FROZEN[0]}" kill -CONT "${FROZEN[1]}" 2>/dev/null || true; FROZEN=(); }
trap 'rc=$?; thaw; stop_observers; rm -rf -- "$W"; exit "$rc"' EXIT
trap 'exit 143' TERM; trap 'exit 130' INT
no_answer() { refuses "failed calling webhook" attempt kyrn-app "$@"; }

observe() {  # <name>: until observed
  local k; OBSERVED=$1 SAMPLES=$OUT/$GROUP.$1.samples EVENTS=()
  for k in "${KINDS[@]}"; do EVENTS+=("$OUT/$GROUP.$1.${k%configurations}.events"); follow "$k" "${EVENTS[-1]}"; done
  "$KYRN_ROOT/tests/workload/prober.sh" run "$SAMPLES" "$INTERVAL" "$W/try" "$API_SERVER" & OBSERVERS+=($!)
  sleep 3   # the undisturbed state first
}
observed() {  # end the observation, and note how many observers were still there
  local p; ALIVE=0
  for p in "${OBSERVERS[@]}"; do ! kill -0 "$p" 2>/dev/null || ALIVE=$((ALIVE + 1)); done
  stop_observers
}
# stayed_closed <closed|any>: "closed" demands that at least one attempt met the outage.
stayed_closed() {
  local s o p
  s=$(counts "$SAMPLES") o=$(webhook_changes "$BASELINE" "${EVENTS[@]}")
  [[ $s != *OPEN* && -z $o ]] || { echo "admission was open or its configuration changed: $s; $o"; return 1; }
  ((ALIVE == 3)) || { echo "an observer ended early ($ALIVE of 3 left)"; return "$INCONCLUSIVE"; }
  p=$("$KYRN_ROOT/tests/workload/prober.sh" summary "$SAMPLES" "$INTERVAL") || { echo "$p"; return "$INCONCLUSIVE"; }
  alternates "$SAMPLES" || return "$INCONCLUSIVE"
  [[ $s != *other* && $s != *unreachable* ]] || { echo "unexpected answers: $s"; return "$INCONCLUSIVE"; }
  (($(seen "$SAMPLES" denied:kyrn-app) > 0 && $(seen "$SAMPLES" denied:envoy) > 0)) || { echo "not both policies were asked: $s"; return "$INCONCLUSIVE"; }
  [[ $1 == any ]] || (($(seen "$SAMPLES" closed) > 0)) || { echo "the outage was not met: $s"; return "$INCONCLUSIVE"; }
  echo "$s; each policy asked at least every $(longest_pause "$SAMPLES") ms; webhook events: $(webhook_events "${EVENTS[@]}")"
}

prepare_attempts
BASELINE=$OUT/$GROUP.undisturbed.webhooks; webhook_configurations > "$BASELINE"
both_fail_closed() { local w; for w in ivpol.validate vpol.validate; do jq -r '.webhooks[]|"\(.name)=\(.failurePolicy)"' "$BASELINE" | grep "^$w.*=Fail\$" || { echo "no webhook $w that fails closed"; return 1; }; done; }
check C8 "baseline: the webhooks of both policies fail closed" both_fail_closed
check C8 "control: a signed Pod is accepted" attempt kyrn-app
check C8 "control: an unsigned Pod is denied" unsigned_denied
START=$(images)

# An unsigned image, for the whole path to the registry, tried without a pause until
# <command> succeeds and at least <n> attempts were refused without a judgement.
closed_until() {  # <n> <command...>
  local out min=$1 missed=0 judged=0 end=$((SECONDS + 240)) log=$OUT/$GROUP.$OBSERVED.attempts; shift
  while ((SECONDS < end)); do
    if out=$(attempt kyrn-app "$IMAGE_UNSIGNED" 2>&1); then echo "$EPOCHREALTIME ACCEPTED $out" >> "$log"; echo "accepted after $missed refusals"; return 1; fi
    echo "$EPOCHREALTIME ${out//$'\n'/ }" >> "$log"
    case $out in
      *"failed calling webhook"*) missed=$((missed + 1)) ;;
      *"no signatures found"*) judged=$((judged + 1)); ((missed < min)) || ! "$@" >/dev/null 2>&1 || { echo "$missed attempts refused without a verdict, $judged denied"; return 0; } ;;
      *) echo "unexpected answer: $out"; return "$INCONCLUSIVE" ;;
    esac
  done
  echo "Kyverno did not answer again, or the outage was not seen ($missed)"; return "$INCONCLUSIVE"
}

# One attempt can last as long as the whole outage and then be denied. So it is the
# observer, which does not wait for an answer, that shows that there was one.
outage_met() { (($(seen "$SAMPLES" closed) > 0)); }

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
check C8 "crash: unsigned Pods are refused until Kyverno judges again" closed_until 0 outage_met
check C8 "both policies judge again after the crash" eventually 60 judged_again
check C8 "it was a restart of the container in the same Pod" yields "$pod" kyverno_pod
observed
check C8 "crash: no forbidden Pod was accepted in any sample" stayed_closed closed

observe deletion
kc -n kyverno delete pod "$pod" --grace-period=0 --force >/dev/null 2>&1
check C8 "deleted Pod: unsigned Pods are refused until Kyverno judges again" closed_until 0 outage_met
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
  local s o; s=$(counts "$SAMPLES") o=$(webhook_changes "$BASELINE" "${EVENTS[@]}")
  [[ $s == *OPEN:kyrn-app* && $s == *OPEN:envoy-gateway-system* ]] || { echo "the attempts did not find it: $s"; return 1; }
  [[ $o == *deleted* ]] || { echo "the watch did not find it: '$o'"; return 1; }
  echo "$s; $o"
}
check C8 "control: both observers see this opening" found
check C8 "the workload is unchanged" equals "$(images)" "$START"
check C8 "every Application is synchronized and healthy" eventually 180 applications_ready
