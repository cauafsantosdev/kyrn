#!/usr/bin/env bash
# B3: listener, route, endpoints and a complete request through loopback.
# shellcheck source=tests/workload/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

listener() {
  kc -n kyrn-gateway get gateway kyrn -o json | jq -er '.metadata.generation as $g
    | def ok($c; $t): any($c[]; .type==$t and .status=="True" and .observedGeneration==$g);
      .status.listeners[0] as $l
    | if ok(.status.conditions;"Accepted") and ok(.status.conditions;"Programmed") and ok($l.conditions;"Programmed") and ok($l.conditions;"ResolvedRefs") and $l.attachedRoutes>=1
      then "listener \($l.name) programmed, \($l.attachedRoutes) route(s)" else error(.status|tostring) end'
}
endpoints() {
  kc -n kyrn-app get endpointslices -l kubernetes.io/service-name=api -o json | jq -er --argjson n "$(kc -n kyrn-app get deployment api -o jsonpath='{.spec.replicas}')" '
    [.items[].endpoints[]|select(.conditions.ready)] | if length==$n then "\(length) ready endpoints on \(map(.nodeName)|unique|length) node(s)" else error("\(length) ready") end'
}
standard_crds() {
  kc get crd gateways.gateway.networking.k8s.io -o json | jq -er --arg v "$GATEWAY_API_VERSION" '.metadata.annotations
    | if .["gateway.networking.k8s.io/channel"]=="standard" and .["gateway.networking.k8s.io/bundle-version"]==$v then "standard channel \($v)" else error(tostring) end'
}
version() { equals "$(api_curl "$API/version" | jq -r .source)" "$BUILD_ID"; }
through_envoy() {
  local mark="probe-$RANDOM$RANDOM" line
  api_curl -o /dev/null "$API/version?$mark"
  line=$(eventually 15 envoy_log "$mark")
  jq -er --arg ips "$(kc -n kyrn-app get pods -l app.kubernetes.io/name=api -o jsonpath='{.items[*].status.podIP}')" '
    (.upstream_host|split(":")[0]) as $u | if ($ips|split(" ")|index($u)) then "Envoy forwarded to API Pod \($u), status \(.response_code)" else error(tostring) end' <<<"$line"
}
envoy_log() { local l; l=$(kc -n envoy-gateway-system logs -l gateway.envoyproxy.io/owning-gateway-name=kyrn -c envoy --tail=2000); grep -F -m1 -- "$1" <<<"$l"; }
rejected() {  # <url path> <host>: Envoy itself answers 404, the API is not reached
  local h; h=$(curl -sS --noproxy '*' -m 5 -o /dev/null -D - -H "Host: $2" "http://127.0.0.1:$HTTP_PORT$1" | tr -d '\r')
  [[ $h == *" 404"* && ${h,,} != *x-kyrn-version* ]] && echo "404 from the gateway"
}
loopback_only() {
  local l; l=$(ss -Hltn "sport = :$HTTP_PORT" | awk '{print $4}' | sort -u)
  equals "$l" "127.0.0.1:$HTTP_PORT"
}
not_on_lan() {
  local ip rc=0
  ip=$(ip -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  curl -s --noproxy '*' -o /dev/null -m 3 "http://$ip:$HTTP_PORT/version" || rc=$?
  equals "$rc" 7 >/dev/null && echo "connection refused on the host's external address"
}
check B3 "Gateway API CRDs are the pinned Standard bundle" standard_crds
check B3 "gateway and listener accepted" listener
check B3 "route accepted with resolved references" route_accepted
exposure() { equals "$(kc -n kyrn-app get httproute api -o json | jq -c '[.spec.hostnames,[.spec.rules[].matches[]|"\(.path.type) \(.path.value)"]]')" '[["api.kyrn.localhost"],["PathPrefix /v1","PathPrefix /version"]]'; }
check B3 "the route exposes exactly /v1 and /version on one host" exposure
check B3 "service has ready endpoints" endpoints
check B3 "loopback request returns this build's identity" version
check B3 "the request crossed the gateway" through_envoy
check B3 "wrong host is rejected" rejected /version other.kyrn.localhost
check B3 "wrong path is rejected" rejected /admin "$API_HOST"
check B3 "probe endpoints are not published" rejected /readyz "$API_HOST"
check B3 "published port is bound to loopback only" loopback_only
check B3 "published port is closed on other addresses" not_on_lan

test_namespace gw
kc -n "$TNS" apply -f - >/dev/null <<Y
{apiVersion: gateway.networking.k8s.io/v1, kind: HTTPRoute, metadata: {name: intruder},
 spec: {parentRefs: [{name: kyrn, namespace: kyrn-gateway}], hostnames: [intruder.kyrn.localhost], rules: [{backendRefs: [{name: none, port: 80}]}]}}
Y
not_allowed() { equals "$(kc -n "$TNS" get httproute intruder -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].reason}')" NotAllowedByListeners; }
check B3 "route from an undelegated namespace is refused" eventually 20 not_allowed

# The second service is only a rendering example, but the real API server must
# accept every object of it, including the kinds that have no local schema.
second() { helm_template second "$KYRN_ROOT/charts/http-service" -n "$TNS" -f "$KYRN_ROOT/charts/http-service/ci/second-service.values.yaml" --api-versions gateway.networking.k8s.io/v1/HTTPRoute; }
dry_run() { kc -n "$TNS" apply --server-side --dry-run=server --validate=strict -f - -o name; }
server_accepts() { local out; out=$(second | dry_run) || return 1; equals "$(cut -d/ -f1 <<<"$out" | sort | paste -sd' ')" "deployment.apps horizontalpodautoscaler.autoscaling httproute.gateway.networking.k8s.io networkpolicy.networking.k8s.io service serviceaccount"; }
check B2 "the API server accepts every object of the second service (dry run)" server_accepts
server_rejects() { refuses "field not declared in schema" bash -c "$(declare -f kc dry_run); sed 's/backendRefs:/backendRef:/' | dry_run" < <(second); }
export KYRN_BIN KCFG KCTX TNS
check B2 "control: the API server rejects a misspelled route field" server_rejects
