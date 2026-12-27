#!/usr/bin/env bash
# Helpers for tests of an instance that Argo CD manages.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../workload/lib.sh"
[[ $STACK == gitops ]] || die "Argo CD does not manage this instance. Run: make gitops INSTANCE=$INSTANCE"
select_source
RUN=$(printf '%04x%04x' $RANDOM $RANDOM)

git_source() { jq -cn --arg r "$GIT_REPOSITORY" --arg v "$GIT_REVISION" --arg p "$1" '{repoURL:$r,targetRevision:$v,path:$p}'; }
# test_app <name> <project> <namespace> <source JSON>: a disposable Application. Its
# finalizer makes Argo CD remove what it created.
test_app() {
  jq -n --arg run "$RUN" --arg n "kyrn-test-$RUN-$1" --arg p "$2" --arg ns "$3" --argjson s "$4" '{apiVersion:"argoproj.io/v1alpha1",kind:"Application",
    metadata:{name:$n,namespace:"argocd",finalizers:["resources-finalizer.argocd.argoproj.io"],labels:{"kyrn.local/test-run":$run}},
    spec:{project:$p,source:$s,destination:{server:"https://kubernetes.default.svc",namespace:$ns},
      syncPolicy:{automated:{prune:true,selfHeal:true},syncOptions:["ServerSideApply=true"],retry:{limit:1}}}}' |
    kc apply -f - >/dev/null
}
test_app_json() { kc -n argocd get applications.argoproj.io "kyrn-test-$RUN-$1" -o json; }
# Everything that Argo CD says about an Application, on one line.
explains() {  # <name> <expected text>
  local text; text=$(test_app_json "$1" | jq -r '[(.status.conditions[]?.message), .status.operationState.message, (.status.operationState.syncResult.resources[]?.message)]|map(select(.!=null))|join(" | ")')
  grep -oF -m1 -- "$2" <<<"$text" || { echo "Argo CD says: ${text:0:500}"; return 1; }
}
test_app_synced() { equals "$(test_app_json "$1" | jq -r .status.sync.status)" Synced; }
remove_test_apps() {  # only those of this run, because groups run side by side
  kc -n argocd delete applications.argoproj.io -l "kyrn.local/test-run=$RUN" --wait=false >/dev/null 2>&1 || true
  KC_TIMEOUT=0 kc -n argocd wait --for=delete applications.argoproj.io -l "kyrn.local/test-run=$RUN" --timeout=90s >/dev/null 2>&1 || true
}
cannot_judge() { [[ $1 =~ (dial\ tcp|i/o\ timeout|TOOMANYREQUESTS|context\ deadline|failed\ to\ initialize\ TUF|connection\ refused|failed\ calling\ webhook) ]]; }
