#!/usr/bin/env bash
# B2: the values contract of both charts. Every rejection is checked for its
# reason, with and without the JSON schema where the template must also guard,
# and is paired with a valid neighbour. Needs no cluster.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
HTTP=$KYRN_ROOT/charts/http-service BACK=$KYRN_ROOT/charts/reference-backend
D=sha256:$(printf '0%.0s' {1..64}) S=src-$(printf 'a%.0s' {1..40})
second() { helm_template second "$HTTP" -n second -f "$HTTP/ci/second-service.values.yaml" --api-versions gateway.networking.k8s.io/v1/HTTPRoute "$@"; }
backend() { helm_template backend "$BACK" -n kyrn-data --set "image=kyrn.local/reference:$S,postgresImage=docker.io/library/postgres:18@$D" "$@"; }
bare() { helm_template bare "$HTTP" -n bare --set "image.repository=example.test/app,image.digest=$D" "$@"; }

# objects <kind> <command...>: the rendered objects of one kind as JSON lines.
# The conversion is local; no cluster and no kubeconfig is involved.
objects() {
  local kind=$1 out; shift
  out=$("$@") || return 1
  KUBECONFIG=/dev/null "$KYRN_BIN/kubectl" annotate --local -o json -f - kyrn.local/rendered=true <<<"$out" |
    jq -c --arg k "$kind" 'select(.kind==$k)'
}

# --- identity, exclusivity, unknown keys ----------------------------------------
check B2 "rejects a mutable image tag" refuses "additional properties 'tag' not allowed" second --set image.tag=latest
check B2 "rejects a missing image identity" refuses "oneOf" second --set image.digest=
check B2 "rejects two image identities" refuses "oneOf" second --set "image.sourceTag=$S"
check B2 "rejects replicas together with autoscaling" refuses "mutually exclusive" second --set replicas=2
check B2 "rejects inverted HPA bounds" refuses "exceeds maxReplicas" second --set autoscaling.minReplicas=9
check B2 "rejects a privileged port" refuses "/port" second --set port=80
check B2 "rejects an unknown key" refuses "securityContext" second --set securityContext.privileged=true
check B2 "rejects a secret value in env" refuses "propertyName" second --set env.DB_PASSWORD=x
check B2 "rejects a Rollout without its CRD" refuses "requires the Argo Rollouts CRD" second --set workload.kind=Rollout
no_gateway() { refuses "requires the Gateway API CRDs" helm_template second "$HTTP" -n second -f "$HTTP/ci/second-service.values.yaml"; }
check B2 "rejects a route without Gateway API" no_gateway

# --- a default removed with null must never widen or weaken anything ------------------
removed() {
  local path n=0
  # Every key with a default, except replicas, whose default is null.
  while read -r path; do
    refuses "missing propert" second --set "$path=null" >/dev/null || { echo "$path=null"; return 1; }
    n=$((n + 1))
  done < <(values_json | jq -r 'paths(type!="null") | select(all(.[]; type=="string")) | join(".")' |
    grep -vE '^(replicas|image\.(digest|sourceTag)|resources\.limits\.cpu)$')
  echo "$n defaults cannot be removed"
}
# Helm itself converts the default values to JSON through a one-line template.
values_json() {
  local d; d=$(mktemp -d)
  mkdir "$d/templates"; cp "$HTTP/values.yaml" "$d/"; printf 'apiVersion: v2\nname: values\nversion: 0.0.0\n' > "$d/Chart.yaml"
  printf '{{ toJson .Values }}\n' > "$d/templates/NOTES-json.yaml"
  "$KYRN_BIN/helm" template values "$d" | grep '^{'
  rm -rf "$d"
}
check B2 "no default can be removed with null" removed

# --- route -------------------------------------------------------------------
for field in hostnames paths; do
  check B2 "route.$field: null rejected" refuses "missing property '$field'" second --set "route.$field=null"
  check B2 "route.$field: empty rejected" refuses "/route/$field" second --set-json "route.$field=[]"
  check B2 "route.$field: empty entry rejected" refuses "/route/$field/0" second --set-json "route.$field=[\"\"]"
  check B2 "route.$field: duplicate rejected" refuses "/route/$field" second --set-json "route.$field=[\"/a\",\"/a\"]"
  for value in null '[]' '[""]'; do
    check B2 "route.$field=$value rejected without the schema" refuses "route.$field" second --skip-schema-validation --set-json "route.$field=$value"
  done
done
check B2 "route: missing gateway rejected" refuses "missing property 'gateway'" second --set route.gateway=null
check B2 "route: missing gateway rejected without the schema" refuses "route.gateway.name" second --skip-schema-validation --set route.gateway=null
check B2 "route: missing gateway namespace rejected" refuses "missing property 'namespace'" second --set route.gateway.namespace=null
for host in '*' '*.test' 'UPPER.test' '-a.test' 'a..test' 'a.test.' '192.0.2.1'; do
  check B2 "route: hostname '$host' rejected" refuses "/route/hostnames/0" second --set-json "route.hostnames=[\"$host\"]"
done
for path in 'v1' '/a//b' '/a/../b' '/a/..' '/./a' '/a b' '/a%2fb' '/a#b'; do
  check B2 "route: path '$path' rejected" refuses "/route/paths/0" second --set-json "route.paths=[\"$path\"]"
done
route_is() {  # <hostnames json> <paths json> <chart arguments...>
  local got; got=$(objects HTTPRoute "${@:3}" | jq -c '[.spec.hostnames, [.spec.rules[].matches[].path.value], ([.spec.rules[].matches[].path.type]|unique)]')
  equals "$got" "[$1,$2,[\"PathPrefix\"]]"
}
check B2 "route: valid boundary values render exactly" route_is '["a","a-b.c1.test"]' '["/","/v1/a.b~c_d-e/","/..a"]' second \
  --set-json 'route.hostnames=["a","a-b.c1.test"]' --set-json 'route.paths=["/","/v1/a.b~c_d-e/","/..a"]'
second_route() { objects HTTPRoute second | jq -ce 'select((.spec.hostnames|length)>0 and all(.spec.rules[]; (.matches|length)>0 and all(.matches[]; .path.value|startswith("/"))))|[.spec.hostnames,.spec.rules[].matches[].path.value]'; }
check B2 "route: the second service has explicit hosts and paths" second_route
no_route() { equals "$(objects HTTPRoute bare "$@" | wc -l)" 0; }
check B2 "route: disabled renders none, with empty lists" no_route
check B2 "route: disabled needs no Gateway API" bare
check B2 "route: a disabled route still rejects an invalid host" refuses "/route/hostnames/0" bare --set-json 'route.hostnames=["*"]'

# --- resources and durations ------------------------------------------------------
for v in 0 0m 00m 01 -1 1.5 1000000m; do
  check B2 "resources: CPU request '$v' rejected" refuses "/resources/requests/cpu" second --set-string "resources.requests.cpu=$v"
done
for v in 0Mi 0Gi 064Mi 64 64M -1Mi; do
  check B2 "resources: memory request '$v' rejected" refuses "/resources/requests/memory" second --set-string "resources.requests.memory=$v"
  check B2 "resources: memory limit '$v' rejected" refuses "/resources/limits/memory" second --set-string "resources.limits.memory=$v"
done
check B2 "resources: missing memory limit rejected" refuses "/resources/limits" second --set resources.limits.memory=null
check B2 "resources: memory request above the limit rejected across units" refuses "requests.memory exceeds" second --set resources.requests.memory=1Gi,resources.limits.memory=1023Mi
check B2 "resources: CPU request above the limit rejected across units" refuses "requests.cpu exceeds" second --set-string resources.requests.cpu=2,resources.limits.cpu=1999m
check B2 "resources: zero rejected without the schema" refuses "requests.cpu must be a positive quantity" second --skip-schema-validation --set-string resources.requests.cpu=0m
check B2 "resources: removed limit rejected without the schema" refuses "limits.memory must be a positive quantity" second --skip-schema-validation --set resources.limits.memory=null
resources_are() { equals "$(objects Deployment "${@:2}" | jq -cS '.spec.template.spec.containers[0].resources')" "$1"; }
check B2 "resources: equal request and limit accepted across units" resources_are '{"limits":{"cpu":"1","memory":"1Gi"},"requests":{"cpu":"1000m","memory":"1024Mi"}}' \
  second --set-string resources.requests.cpu=1000m,resources.limits.cpu=1,resources.requests.memory=1024Mi,resources.limits.memory=1Gi
check B2 "resources: smallest values accepted" resources_are '{"limits":{"memory":"1Mi"},"requests":{"cpu":"1m","memory":"1Mi"}}' \
  second --set-string resources.requests.cpu=1m,resources.requests.memory=1Mi,resources.limits.memory=1Mi
MON=(--api-versions monitoring.coreos.com/v1/ServiceMonitor --set metrics.enabled=true)
for v in 0s 00s 05s 30 30m -1s; do
  check B2 "metrics: interval '$v' rejected" refuses "/metrics/interval" second "${MON[@]}" --set-string "metrics.interval=$v"
done
check B2 "metrics: zero interval rejected without the schema" refuses "metrics.interval must be a positive" second "${MON[@]}" --skip-schema-validation --set metrics.interval=0s
interval_is() { equals "$(objects ServiceMonitor second "${MON[@]}" --set "metrics.interval=$1" | jq -r '.spec.endpoints[0].interval')" "$1"; }
check B2 "metrics: one second accepted" interval_is 1s

# --- reference backend ---------------------------------------------------------
check B2 "backend: renders with valid values" backend
for v in 0s 301s 999s 1m 015s ''; do
  check B2 "backend: lease '$v' rejected" refuses "/worker/lease" backend --set-string "worker.lease=$v"
done
for v in 301s -1s 1m; do
  check B2 "backend: fault delay '$v' rejected" refuses "/worker/faultProcessDelay" backend --set-string "worker.faultProcessDelay=$v"
done
worker_env() {  # <lease> <delay> <expected variables as JSON>
  equals "$(objects Deployment backend --set "worker.lease=$1,worker.faultProcessDelay=$2" |
    jq -c '[.spec.template.spec.containers[0].env[]|select(.name|test("LEASE|FAULT"))|.value]')" "$3"
}
check B2 "backend: shortest lease accepted, fault control absent by default" worker_env 1s 0s '["1s"]'
check B2 "backend: longest lease and delay accepted" worker_env 300s 300s '["300s","300s"]'
check B2 "backend: zero storage rejected" refuses "/storage" backend --set storage=0Gi
for v in kyrn.local/reference:latest "kyrn.local/reference:$S-x" "x kyrn.local/reference:$S" "@$D"; do
  check B2 "backend: image '${v:0:40}' rejected" refuses "/image" backend --set-string "image=$v"
done
check B2 "backend: PostgreSQL without digest rejected" refuses "/postgresImage" backend --set postgresImage=docker.io/library/postgres:18
check B2 "backend: removed key rejected" refuses "missing property 'lease'" backend --set worker.lease=null
