#!/usr/bin/env bash
# Helpers for tests of the reference workload.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
open_instance
[[ -n $STACK ]] || die "the reference workload is not deployed. Run: make deploy INSTANCE=$INSTANCE"
reference_image
if [[ $STACK == gitops ]]; then
  # shellcheck source=scripts/supply.sh
  source "$KYRN_ROOT/scripts/supply.sh"
  # shellcheck source=bootstrap/platform.sh
  source "$KYRN_ROOT/bootstrap/platform.sh"
  load_identity "$KYRN_ROOT/policies/supply-chain/identity.env"
  published_image
  IMAGE_REFERENCE=$IMAGE_PUBLISHED
fi
# Argo CD would undo an injected fault. The pause is limited to one Application and
# ends with resume_gitops, which also waits until Git and cluster agree again.
pause_gitops() { [[ $STACK != gitops ]] || kc -n argocd annotate applications.argoproj.io "$1" argocd.argoproj.io/skip-reconcile=true --overwrite >/dev/null; }
app_ready() { applications | jq -e --arg n "$1" 'any(.items[]; .metadata.name==$n and .status.sync.status=="Synced" and .status.health.status=="Healthy")'; }
resume_gitops() {
  [[ $STACK == gitops ]] || return 0
  kc -n argocd annotate applications.argoproj.io "$1" argocd.argoproj.io/skip-reconcile- >/dev/null
  refresh_applications "$1"; sleep 3
  wait_for 300 "Application $1 agrees with Git again" app_ready "$1"
}
API_HOST=api.kyrn.localhost
API=http://$API_HOST:$HTTP_PORT
# Requests always enter through the published loopback port.
api_curl() { curl -sS --noproxy '*' --connect-timeout 3 -m 10 --resolve "$API_HOST:$HTTP_PORT:127.0.0.1" "$@"; }
psql_admin() { kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -v ON_ERROR_STOP=1 -c "$1"; }

# Payload i is [i, -i, i*i, 7]; its summary is known without the service.
payload() { printf '{"observations":[%d,%d,%d,7]}' "$1" "-$1" $(($1 * $1)); }
expected() { local i=$1 q=$(($1 * $1)); printf '4 %d %d %d' "-$i" $((q > 7 ? (q > i ? q : i) : (i > 7 ? i : 7))) $((q + 7)); }
submit() {  # <key> <payload> -> "<status> <job id>"
  local out
  out=$(api_curl -w '\n%{http_code}' -H 'Content-Type: application/json' -H "Idempotency-Key: $1" -d "$2" "$API/v1/jobs")
  echo "${out##*$'\n'} $(jq -r '.id // .error.code' <<<"${out%$'\n'*}")"
}
fetch_result() { api_curl "$API/v1/jobs/$1/result" | jq -r '"\(.count) \(.min) \(.max) \(.sum)"'; }
job_field() { api_curl "$API/v1/jobs/$1" | jq -r ".$2"; }
job_done() { equals "$(job_field "$1" status)" succeeded; }
works() {  # a job goes through API, database and worker
  local n=$((RANDOM % 900 + 10)) code id
  read -r code id < <(submit "release-$RANDOM$RANDOM" "$(payload "$n")")
  equals "$code" 201 >/dev/null || return 1
  eventually 30 job_done "$id" >/dev/null && equals "$(fetch_result "$id")" "$(expected "$n")"
}
# Generation and image of both Deployments: unchanged as long as nobody touches them.
images() { kc -n kyrn-app get deployment api worker -o json | jq -r '[.items[]|"\(.metadata.name) \(.metadata.generation) \(.spec.template.spec.containers[0].image)"]|join(", ")'; }

pod_of() {  # <namespace> <selector>: one running, non-terminating Pod
  kc -n "$1" get pods -l "$2" --field-selector status.phase=Running -o json |
    jq -er '[.items[]|select(.metadata.deletionTimestamp|not)|.metadata.name]|sort|first'
}
pod_ip() { kc -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }

# Resolve a container's main process on its node.
pod_process() {  # <namespace> <pod> -> "<node> <pid>"
  local node cid
  read -r node cid < <(kc -n "$1" get pod "$2" -o json | jq -r '"\(.spec.nodeName) \(.status.containerStatuses[0].containerID|sub("containerd://";""))"')
  echo "$node $(docker exec "$node" crictl inspect -o json "$cid" | jq -r .info.pid)"
}

# Open a TCP connection from inside a Pod's own network namespace, so that the
# Pod's real identity is what the policy sees. Nothing is added to the Pod.
tcp_from() {  # <namespace> <pod> <ip> <port>
  local node pid rc=0 out
  read -r node pid < <(pod_process "$1" "$2")
  out=$(docker exec "$node" nsenter -t "$pid" -n timeout 3 bash -c "exec 3<>/dev/tcp/$3/$4" 2>&1) || rc=$?
  case $rc:$out in
    0:*) echo OPEN ;; 124:*) echo TIMEOUT ;; *refused*) echo REFUSED ;; *) echo "OTHER($rc)" ;;
  esac
}
