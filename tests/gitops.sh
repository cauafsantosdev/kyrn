#!/usr/bin/env bash
# C1: the GitOps layer without a cluster. What Argo CD would deploy is rendered from
# the same charts and compared with the bootstrap, the projects, the access rules and
# the pins. The admission policies run in the Kyverno command line tool.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/images.sh
source "$KYRN_ROOT/scripts/images.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
# shellcheck source=bootstrap/platform.sh
source "$KYRN_ROOT/bootstrap/platform.sh"
# shellcheck source=clusters/profiles.sh
source "$KYRN_ROOT/clusters/profiles.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
# shellcheck disable=SC2034  # read by the renderers; no instance is involved
STATE_DIR=$W/state STACK='' INSTANCE=fx INSTANCE_ID=00000000-0000-0000-0000-000000000000
mkdir -m 700 "$STATE_DIR"
instance_defaults; reference_image
load_identity "$KYRN_ROOT/policies/supply-chain/identity.env"
published_image
export GIT_REPOSITORY=https://github.com/$ID_REPOSITORY.git GIT_REVISION=main
yaml_json() { offline_kubectl annotate --local -o json -f "$1" kyrn.local/rendered=true | jq -c 'del(.metadata.annotations["kyrn.local/rendered"])'; }

# --- rendering what Argo CD renders -------------------------------------------------
# Copies of the sources in which one file can be changed. The links must stay links.
tree() { mkdir "$W/$1"; (cd "$KYRN_ROOT" && tar -cf - gitops policies platform charts clusters versions.env) | tar -xf - -C "$W/$1"; echo "$W/$1"; }
render_root() { helm_template root "$1/gitops" -n argocd --set-json "$(jq -cn --arg r "$GIT_REPOSITORY" --arg v "$GIT_REVISION" --argjson p "$GATEWAY_NODEPORT" '{repository:$r,revision:$v,nodePort:$p}')" 2> >(sed '/found symbolic link/d' >&2); }
app() { jq -ec --arg n "$1" 'select(.metadata.name==$n)' "$W/root.json"; }
archive_of() {  # <repoURL> <digest>: the verified archive of a chart that is pinned in versions.env
  local name=CHART_GATEWAY file=gateway-helm-$ENVOY_GATEWAY_VERSION
  case ${1#oci://}@$2 in
    "$CHART_GATEWAY") ;;
    "$CHART_GATEWAY_CRDS") name=CHART_GATEWAY_CRDS file=gateway-crds-helm-$ENVOY_GATEWAY_VERSION ;;
    "$CHART_KYVERNO") name=CHART_KYVERNO file=kyverno-$KYVERNO_VERSION ;;
    *) echo "not a pinned chart: $1 $2" >&2; return 1 ;;
  esac
  : "$name"; echo "$KYRN_CACHE/manifests/$file.tgz"
}
render_app() {  # <application>: every source, as Argo CD would render it
  local spec source url path release args f values
  spec=$(app "$1" | jq -c '.spec'); values=$W/values.$1
  while read -r -u 3 source; do
    url=$(jq -r .repoURL <<<"$source") path=$(jq -r .path <<<"$source") release=$(jq -r '.helm.releaseName // empty' <<<"$source") args=()
    if [[ $url == oci://* ]]; then path=$(archive_of "$url" "$(jq -r .targetRevision <<<"$source")") || return 1
    else
      [[ $url == "$GIT_REPOSITORY" && $(jq -r .targetRevision <<<"$source") == "$GIT_REVISION" ]] || { echo "unexpected source $url" >&2; return 1; }
      path=$KYRN_ROOT/$path
    fi
    if [[ -z $release ]]; then cat "$path"/*.yaml; continue; fi
    for f in $(jq -r '.helm.valueFiles[]? // empty' <<<"$source"); do args+=(-f "$KYRN_ROOT$f"); done
    jq '.helm.valuesObject // {}' <<<"$source" > "$values"
    [[ $(jq -r '.helm.skipCrds // false' <<<"$source") == true ]] || args+=(--include-crds)
    [[ $(jq -r '.helm.skipTests // false' <<<"$source") == false ]] || args+=(--skip-tests)
    echo "---"
    helm_template "$release" "$path" -n "$(jq -r .destination.namespace <<<"$spec")" "${args[@]}" -f "$values" --api-versions gateway.networking.k8s.io/v1/HTTPRoute 2> >(sed '/found symbolic link/d' >&2)
  done 3< <(jq -c '(.sources // [.source])[]' <<<"$spec")
}
render_root "$KYRN_ROOT" > "$W/root.yaml"; yaml_json "$W/root.yaml" > "$W/root.json"
names_match() { equals "$(jq -r .metadata.name "$W/root.json" | sort | xargs)" "$(printf '%s\n' "${GITOPS_APPS[@]}" | sort | xargs)"; }
check C1 "the root chart defines exactly the Applications that bootstrap waits for" names_match
for a in "${GITOPS_APPS[@]}"; do (render_app "$a" > "$W/$a.yaml" && yaml_json "$W/$a.yaml" > "$W/$a.json") & pids+=($!); done
render_everything() { equals "$(for a in "${GITOPS_APPS[@]}"; do [[ -s $W/$a.json ]] || echo "$a"; done)" "" && cat "$W"/*.json | jq -s '"\(length) objects"'; }
wait_all "${pids[@]}" || die "an Application could not be rendered"
check C1 "every Application renders from pinned sources" render_everything
waves() { equals "$(jq -rs 'sort_by(.metadata.annotations["argocd.argoproj.io/sync-wave"]|tonumber)|map(.metadata.name)|join(" ")' "$W/root.json")" "$(xargs <<<"${GITOPS_APPS[*]}")"; }
check C1 "CRDs, controllers, policies, gateway and workload come in this order" waves
steps() {
  equals "$(jq -rs 'map(select(.kind|IN("StatefulSet","Job","Deployment"))|"\(.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0") \(.kind) \(.metadata.name|sub("-[0-9a-f]{12}$";""))")|sort_by(split(" ")[0]|tonumber)|join(", ")' "$W/reference.json")" \
    "-2 StatefulSet postgres, -1 Job migrate, 0 Deployment worker, 0 Deployment api"
}
check C1 "inside the workload: database, migration, then worker and API" steps

# --- the same objects as "make deploy" ------------------------------------------------------
# A handover must not change anything but the reference image, its Job and pull policy.
mkdir "$W/m"; render_workload "$W/m"
normal() { jq -cS --arg local "$IMAGE_REFERENCE" --arg published "$IMAGE_PUBLISHED" 'select(.!=null) |
  (.spec.template.spec.containers[]? | select(.image==$local or .image==$published)) |= (.image="REFERENCE" | del(.imagePullPolicy)) |
  if .kind=="Job" and (.metadata.name|startswith("migrate-")) then .metadata.name="migrate" else . end' | sort; }
same_objects() {  # <application> <bootstrap manifest>...
  local a=$1 f; shift
  for f in "$@"; do yaml_json "$W/m/$f"; done | normal > "$W/ours"
  jq -c 'select(.metadata.annotations["helm.sh/hook"]==null)' "$W/$a.json" | normal > "$W/argo"
  diff "$W/ours" "$W/argo" | head -c 600; cmp -s "$W/ours" "$W/argo" && echo "$(wc -l < "$W/argo") objects"
}
check C1 "handover: CRDs are identical" same_objects gateway-crds 50-gateway-crds.yaml
check C1 "handover: network defaults are identical" same_objects network-defaults 61-default-deny.yaml
check C1 "handover: gateway controller is identical" same_objects envoy-gateway 70-gateway-controller.yaml
check C1 "handover: gateway is identical" same_objects gateway 80-gateway.yaml
check C1 "handover: workload differs only in the image" same_objects reference 90-backend-policies.yaml 91-postgres.yaml 92-migrate.yaml 93-worker.yaml 94-api.yaml
other_replicas() { sed -i 's/"replicas":2/"replicas":3/' "$W/reference.json"; ! same_objects reference 90-backend-policies.yaml 91-postgres.yaml 92-migrate.yaml 93-worker.yaml 94-api.yaml; }
cp "$W/reference.json" "$W/kept"; check C1 "control: a different replica count is noticed" other_replicas; mv "$W/kept" "$W/reference.json"

# --- projects and access rules -----------------------------------------------------------------
render "$KYRN_ROOT/platform/argocd/projects.yaml" "GIT_REPOSITORY=$GIT_REPOSITORY" > "$W/projects.yaml"
yaml_json "$W/projects.yaml" > "$W/projects.json"
yaml_json "$KYRN_ROOT/platform/argocd/access.yaml" > "$W/access.json"
# permitted <application> <object file>: Argo CD's project rules and the rules of the
# impersonated account, applied to every rendered object.
permitted() {
  local bad
  bad=$(jq -rn --argjson app "$(app "$1")" --slurpfile objects "$2" --slurpfile projects "$W/projects.json" --slurpfile access "$W/access.json" '
    def cluster: IN("CustomResourceDefinition","ClusterRole","ClusterRoleBinding","MutatingWebhookConfiguration","ValidatingWebhookConfiguration","ValidatingAdmissionPolicy","ValidatingAdmissionPolicyBinding","GatewayClass","ImageValidatingPolicy","ValidatingPolicy","Namespace");
    def plural: ascii_downcase | if endswith("policy") then .[:-1]+"ies" elif endswith("class") then .+"es" elif endswith("y") and (endswith("ay")|not) then .[:-1]+"ies" elif endswith("s") then . else .+"s" end;
    def hit($rules; $g; $k): any($rules[]?; (.group=="*" or .group==$g) and (.kind=="*" or .kind==$k));
    ($projects[]|select(.metadata.name==$app.spec.project).spec) as $p
    | ($p.destinationServiceAccounts|map(select(.namespace=="*" or .namespace==$app.spec.destination.namespace))|first.defaultServiceAccount|split(":")[1]) as $account
    | ([$access[]|select(.kind|endswith("RoleBinding"))|select(.subjects[0].name==$account).roleRef.name]|unique) as $roles
    | ([$access[]|select((.kind=="ClusterRole" or .kind=="Role") and (.metadata.name|IN($roles[])))|.rules[]]) as $rules
    | (($app.spec.sources // [$app.spec.source])[]|select(.repoURL|IN($p.sourceRepos[])|not)|"source \(.repoURL)"),
      ($objects[] | .kind as $k | (.apiVersion|if contains("/") then split("/")[0] else "" end) as $g | (.metadata.namespace // $app.spec.destination.namespace) as $ns
       | (if ($k|cluster) then select(hit($p.clusterResourceWhitelist; $g; $k)|not)
          else select((hit($p.namespaceResourceBlacklist; $g; $k)) or ($p.namespaceResourceWhitelist!=null and (hit($p.namespaceResourceWhitelist; $g; $k)|not)) or (any($p.destinations[]; .namespace==$ns)|not)) end
          | "project: \($k) \($ns)/\(.metadata.name)"),
         (select(any($rules[]; (.apiGroups|index($g)) and (.resources|index($k|plural)) and (.verbs|contains(["create","patch","delete"])))|not) | "account \($account): \($k) as \($k|plural)"))' | sort -u)
  [[ -z $bad ]] || { head -5 <<<"$bad"; return 1; }
  echo "$(jq -s length "$2") objects allowed"
}
for a in "${GITOPS_APPS[@]}"; do check C1 "project and account allow $a" permitted "$a" "$W/$a.json"; done
intruder() {  # <expected reason> <object JSON>
  jq -cn "$2" > "$W/intruder.json"; refuses "$1" permitted reference "$W/intruder.json"
}
check C1 "project reference refuses a Secret" intruder "project: Secret" '{apiVersion:"v1",kind:"Secret",metadata:{name:"x",namespace:"kyrn-app"}}'
check C1 "project reference refuses a RoleBinding" intruder "project: RoleBinding" '{apiVersion:"rbac.authorization.k8s.io/v1",kind:"RoleBinding",metadata:{name:"x",namespace:"kyrn-app"}}'
check C1 "project reference refuses a cluster resource" intruder "project: ClusterRole" '{apiVersion:"rbac.authorization.k8s.io/v1",kind:"ClusterRole",metadata:{name:"x"}}'
check C1 "project reference refuses another namespace" intruder "project: ConfigMap argocd/x" '{apiVersion:"v1",kind:"ConfigMap",metadata:{name:"x",namespace:"argocd"}}'
closed() {
  equals "$(jq -c 'select(.metadata.name=="default").spec|[.sourceRepos,.destinations,.clusterResourceWhitelist,.namespaceResourceBlacklist]' "$W/projects.json")" '[[],[],[],[{"group":"*","kind":"*"}]]' >/dev/null || return 1
  equals "$(jq -c '.spec|[.sourceRepos[]?,.destinations[]?.namespace,.clusterResourceWhitelist[]?.kind,.namespaceResourceWhitelist[]?.kind]|map(select(contains("*")))|.[]' "$W/projects.json")" "" && echo "default is empty, no wildcard elsewhere"
}
check C1 "the default project allows nothing and no project uses a wildcard" closed
root_project() { equals "$(jq -c 'select(.metadata.name=="root").spec|[[.destinations[].namespace],.namespaceResourceWhitelist]' "$W/projects.json")" '[["argocd"],[{"group":"argoproj.io","kind":"Application"}]]'; }
check C1 "the root project holds Applications only" root_project

# --- the four Secrets at a handover -------------------------------------------------
# Recorded objects stand for the cluster. A patch is applied by kubectl itself.
mkdir "$W/secrets"
recorded() {  # <manager...>: the four Secrets, with these entries in each
  local s; for s in "${SEALED_SECRETS[@]}"; do
    jq -n --arg s "$s" '{apiVersion:"v1",kind:"Secret",metadata:{namespace:($s|split("/")[0]),name:($s|split("/")[1]),resourceVersion:"7",
      managedFields:[$ARGS.positional[]|{manager:.,operation:"Update"}]},data:{password:"U0VOVElORUw="}}' --args "$@" > "$W/secrets/${s/\//.}"
  done
}
leftovers() (  # <function...>: with recorded Secrets in place of the cluster
  # shellcheck disable=SC2329  # called by the functions under test
  kc() {
    local f="$W/secrets/$2.$5"
    if [[ $3 == get ]]; then cat "$f"; else cat > "$W/patch"; offline_kubectl patch --local -f "$f" --type=json --patch-file="$W/patch" --show-managed-fields -o json > "$f.new" && mv "$f.new" "$f"; fi
  }
  "$@"
)
FOUR=$(printf 'Secret %s\n' "${SEALED_SECRETS[@]}")
recorded kubectl-annotate kyrn-bootstrap controller
check C1 "handover control: the old owner is found on all four Secrets" yields "$FOUR" leftovers secret_leftovers
silent() { local out; out=$(leftovers secret_leftovers 2>&1); [[ -n $out && ! $out =~ SENTINEL|U0VOVElORUw|password ]] && echo "names only"; }
check C1 "handover: the check shows no content of a Secret" silent
recorded controller; jq '.metadata.managedFields+=[{manager:"kyrn-bootstrap",operation:"Apply"}]' "$W/secrets/kyrn-app.worker-database" > "$W/one"; mv "$W/one" "$W/secrets/kyrn-app.worker-database"
check C1 "handover: a single Secret with the old owner is found" yields "Secret kyrn-app/worker-database" leftovers secret_leftovers
recorded kyrn-bootstrap controller kyrn-bootstrap kubectl-annotate
released() {
  leftovers release_secret_fields || return 1
  equals "$(jq -rs 'map([.metadata.managedFields[].manager]|join("+"))|unique|join(",") ' "$W"/secrets/*) $(jq -rs 'map(.data.password)|unique|join(",")' "$W"/secrets/* | base64 -d)" "controller+kubectl-annotate SENTINEL"
}
check C1 "handover: every entry of the old owner is removed, the others and the data stay" released
check C1 "handover: then no Secret belongs to the old owner" yields "" leftovers secret_leftovers
rm "$W/secrets/kyrn-app.api-database"
missing_secret() { ! leftovers secret_leftovers >/dev/null 2>&1 && echo "an error, not a clean answer"; }
check C1 "handover: a Secret that cannot be read is an error" missing_secret
recorded; check C1 "handover: a Secret without any recorded owner is an error" refuses "no owner is recorded" leftovers secret_leftovers

# --- pins -----------------------------------------------------------------------------------------
all_pinned() {
  local out=$W/p bad images f a files=()
  for a in "${GITOPS_APPS[@]}"; do files+=("$W/$a.json"); done
  mkdir "$out"; new_sealing_key "$STATE_DIR"; mkdir "$STATE_DIR/sealing"; mv "$STATE_DIR"/tls.* "$STATE_DIR/sealing/"
  render_platform "$out"
  for f in "$out"/*.yaml; do yaml_json "$f"; done > "$W/platform.json"
  images=$(cat "$W/platform.json" "${files[@]}" | jq -r '..|(.containers?,.initContainers?)|arrays|.[]|.image' | sort -u)
  bad=$(grep -vE '@sha256:[0-9a-f]{64}$' <<<"$images" || true)
  equals "$bad" "" >/dev/null || { echo "$bad"; return 1; }
  while read -r i; do [[ $i == "$IMAGE_PUBLISHED" ]] || grep -qE "^IMAGE_[A-Z_]+=$i\$" "$KYRN_ROOT/versions.env" || { echo "not in versions.env: $i"; return 1; }; done <<<"$images"
  echo "$(wc -l <<<"$images") images, all by digest from versions.env or the promotion file"
}
check C1 "every image is pinned" all_pinned
changed() {  # <expected message> <file> <sed expression>: the root chart refuses the change
  rm -rf "$W/t"; tree t >/dev/null; sed -i "$3" "$W/t/$2"; refuses "$1" render_root "$W/t"
}
check C1 "a promotion without a digest is refused" changed "needs a sha256 digest" clusters/reference-image.yaml 's/^digest: .*/digest: latest/'
check C1 "a component with an unknown image name is refused" changed "unresolved placeholder" gitops/components/kyverno.yaml 's/@@IMAGE_KYVERNO_TAG@@/@@IMAGE_NOTHING_TAG@@/'
check C1 "a chart without a digest is refused" changed "has no digest" versions.env 's/^\(CHART_KYVERNO=[^@]*\)@.*/\1/'

# --- admission policies ------------------------------------------------------------------------------
policies() { helm_template policies "$1/policies" -n kyverno 2> >(sed '/found symbolic link/d' >&2); }
policies "$KYRN_ROOT" > "$W/policies.yaml"; yaml_json "$W/policies.yaml" > "$W/policies.json"
jq -c 'select(.kind=="ImageValidatingPolicy")' "$W/policies.json" > "$W/signature.yaml"
jq -c 'select(.kind=="ValidatingPolicy")' "$W/policies.json" > "$W/gateway-images.yaml"
exact_identity() { equals "$(jq -c '[.spec.attestors[].cosign]' "$W/signature.yaml")" "[{\"keyless\":{\"identities\":[{\"issuer\":\"$ID_ISSUER\",\"subject\":\"$CERTIFICATE_IDENTITY\"}]}}]"; }
check C2 "the signer is one exact issuer and subject" exact_identity
no_patterns() { equals "$(cat "$KYRN_ROOT"/policies/templates/* | grep -niE 'regexp|subjectExpression|insecureIgnore|: Audit|failurePolicy: Ignore' || true)" ""; }
check C2 "no pattern, no ignored log, no audit mode" no_patterns
closed_on_failure() { equals "$(jq -rs 'map("\(.spec.failurePolicy) \(.spec.validationActions|join(","))")|unique|join(";")' "$W/policies.json")" "Fail Deny"; }
check C2 "both policies deny, also when they cannot be evaluated" closed_on_failure
fork_identity() {
  local t; t=$(tree fork); sed -i 's#^REPOSITORY=.*#REPOSITORY=Some-One/kyrn#' "$t/policies/supply-chain/identity.env"
  equals "$(policies "$t" | sed -n 's/^ *subject: //p')" "https://github.com/Some-One/kyrn/$ID_WORKFLOW@$ID_REF"
}
check C2 "a fork changes the signer in identity.env alone" fork_identity
# The policy as another publisher would have it. An image that this publisher signed
# stands for the image of a fork.
OTHER=https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v0.77.0
jq -c --arg s "$OTHER" '.spec.attestors[].cosign.keyless.identities[].subject=$s' "$W/signature.yaml" > "$W/signature-other.yaml"
broken_identity() { rm -rf "$W/t"; tree t >/dev/null; sed -i "$2" "$W/t/policies/supply-chain/identity.env"; refuses "$1" policies "$W/t"; }
check C2 "an identity with a pattern is refused" broken_identity "REPOSITORY is missing or malformed" 's#^REPOSITORY=.*#REPOSITORY=.*/kyrn#'
check C2 "an identity without a branch is refused" broken_identity "REF is missing or malformed" '/^REF=/d'
exception() {  # <image> <reason> <expires>: the images that the rendered policies approve
  rm -rf "$W/t"; tree t >/dev/null
  jq -n --arg i "$1" --arg r "$2" --arg e "$3" '{exceptions:[{image:$i,reason:$r,expires:$e}]}' > "$W/t/policies/image-exceptions.yaml"
  policies "$W/t"
}
approves() { local out; out=$(exception "$@") || return 1; grep -cF "$1" <<<"$out" || true; }
X=docker.io/library/busybox:1.37@sha256:$(printf 'a%.0s' {1..64})
check C2 "an exception applies until its last day" yields 2 approves "$X" "a test" "$(date +%F)"
check C2 "an expired exception is left out" yields 0 approves "$X" "a test" "$(date -d yesterday +%F)"
check C2 "an exception without a reason is refused" refuses "needs a reason and an expiry date" exception "$X" "" 2099-01-01
check C2 "an exception without an expiry date is refused" refuses "needs a reason and an expiry date" exception "$X" "a test" ""
check C2 "an exception by tag is refused" refuses "not an image reference by digest" exception docker.io/library/busybox:1.37 "a test" 2099-01-01
none_open() { equals "$(grep -c '^exceptions: \[\]$' "$KYRN_ROOT/policies/image-exceptions.yaml")" 1; }
check C2 "no exception is in force" none_open

# The tool returns 0 also when it evaluated nothing, so its counts are compared.
printf 'apiVersion: cli.kyverno.io/v1alpha1\nkind: Values\nmetadata: {name: values}\nnamespaceSelector:\n' > "$W/values.yaml"
for ns in kyrn-app kyrn-data envoy-gateway-system kyrn-test; do printf '  - {name: %s, labels: {kubernetes.io/metadata.name: %s}}\n' "$ns" "$ns" >> "$W/values.yaml"; done
pod() {  # <namespace> <image> [init image] [ephemeral image] [volume image]
  jq -cn --arg ns "$1" --arg i "$2" --arg init "${3:-}" --arg e "${4:-}" --arg v "${5:-}" '{apiVersion:"v1",kind:"Pod",metadata:{name:"p",namespace:$ns},
    spec:({containers:[{name:"c",image:$i}]} + (if $init=="" then {} else {initContainers:[{name:"i",image:$init}]} end) + (if $e=="" then {} else {ephemeralContainers:[{name:"e",image:$e}]} end)
      + {volumes:([{name:"empty",emptyDir:{}}] + (if $v=="" then [] else [{name:"v",image:{reference:$v}}] end))})}'
}
# Without an answer from the registry or Sigstore there is no verdict. Only then the
# question is asked again, at most three times.
judge() {
  local n rc
  for n in 1 2 3; do rc=0; judge_once "$@" || rc=$?; ((rc == INCONCLUSIVE)) || break; echo "no verdict in attempt $n"; done
  return "$rc"
}
judge_once() {  # <policy> <accepted|denied|ignored> <reason> <pod arguments...>
  local policy=$1 want=$2 reason=$3 d out got; shift 3
  d=$(mktemp -d "$W/j.XXXXXX"); mkdir "$d/docker"; echo '{}' > "$d/docker/config.json"; pod "$@" > "$d/pod.json"
  out=$(HOME=$d DOCKER_CONFIG=$d/docker timeout 120 "$KYRN_BIN/kyverno" apply "$W/$policy.yaml" --resource "$d/pod.json" --values-file "$W/values.yaml" --registry 2>&1) || true
  case $(tail -1 <<<"$out") in
    "pass: 1, fail: 0, warn: 0, error: 0, skip: 0"*) got=accepted ;; "pass: 0, fail: 1, warn: 0, error: 0, skip: 0"*) got=denied ;;
    "pass: 0, fail: 0, warn: 0, error: 0, skip: 0"*) got=ignored ;; *) got=error ;;
  esac
  if [[ $got == error || $out == *"failed to initialize TUF"* || $out == *"dial tcp"* || $out == *"TOOMANYREQUESTS"* ]]; then grep -iE "error|timeout|dial" <<<"$out" | tail -3 | cut -c1-300; return "$INCONCLUSIVE"; fi
  [[ $got == "$want" && $out == *"$reason"* ]] || { echo "$got instead of $want: $(tail -c 500 <<<"$out")"; return 1; }
  echo "$got${reason:+: $reason}"
}
TAGGED=$ID_IMAGE:$(published_build | sed 's/^/src-/')
parallel=()
verdict() { local what=$1; shift; check C2 "$what" judge "$@" & parallel+=($!); }
verdict "signature: the published image is accepted" signature accepted "" kyrn-app "$IMAGE_PUBLISHED"
verdict "signature: an unsigned image is denied" signature denied "no signatures found" kyrn-app "$IMAGE_UNSIGNED"
verdict "signature: an image of another signer is denied" signature denied "no matching CertificateIdentity found" kyrn-app "$IMAGE_SIGNED_BUNDLE"
verdict "signature: the published image by tag is denied" signature denied "does not have a digest" kyrn-app "$TAGGED"
verdict "signature: the pinned PostgreSQL is accepted" signature accepted "" kyrn-data "$IMAGE_POSTGRES"
wait_all "${parallel[@]}" || exit 1; parallel=()
verdict "signature: an unsigned init container is denied" signature denied "image of an init container is not signed" kyrn-app "$IMAGE_PUBLISHED" "$IMAGE_UNSIGNED"
verdict "signature: an unsigned ephemeral container is denied" signature denied "image of an ephemeral container is not signed" kyrn-app "$IMAGE_PUBLISHED" "" "$IMAGE_UNSIGNED"
verdict "signature: the published image as a volume is accepted" signature accepted "" kyrn-app "$IMAGE_PUBLISHED" "" "" "$IMAGE_PUBLISHED"
verdict "signature: an unsigned image as a volume is denied" signature denied "image of a volume is not signed" kyrn-app "$IMAGE_PUBLISHED" "" "" "$IMAGE_UNSIGNED"
wait_all "${parallel[@]}" || exit 1; parallel=()
verdict "signature: a volume of another signer is denied" signature denied "no matching CertificateIdentity found" kyrn-app "$IMAGE_PUBLISHED" "" "" "$IMAGE_SIGNED_BUNDLE"
verdict "signature: a volume by tag is denied" signature denied "does not have a digest" kyrn-app "$IMAGE_PUBLISHED" "" "" "$TAGGED"
verdict "signature: the pinned PostgreSQL as a volume is accepted" signature accepted "" kyrn-data "$IMAGE_PUBLISHED" "" "" "$IMAGE_POSTGRES"
verdict "another publisher: its own image is accepted" signature-other accepted "" kyrn-app "$IMAGE_SIGNED_BUNDLE"
verdict "another publisher: the image of Kyrn is denied" signature-other denied "no matching CertificateIdentity found" kyrn-app "$IMAGE_PUBLISHED"
verdict "signature: other namespaces are not its business" signature ignored "" kyrn-test "$IMAGE_UNSIGNED"
verdict "gateway: the pinned Envoy is accepted" gateway-images accepted "" envoy-gateway-system "$IMAGE_ENVOY"
verdict "gateway: another image is denied" gateway-images denied "not in the list of approved digests" envoy-gateway-system "$IMAGE_ENVOY" "$IMAGE_UNSIGNED"
verdict "gateway: the pinned Envoy as a volume is accepted" gateway-images accepted "" envoy-gateway-system "$IMAGE_ENVOY" "" "" "$IMAGE_ENVOY"
verdict "gateway: another image as a volume is denied" gateway-images denied "not in the list of approved digests" envoy-gateway-system "$IMAGE_ENVOY" "" "" "$IMAGE_UNSIGNED"
wait_all "${parallel[@]}" || exit 1

# --- sealing ---------------------------------------------------------------------------------------------
umask 077; mkdir "$W/creds" "$W/a" "$W/b" "$W/restored"
for r in "${CREDENTIAL_ROLES[@]}"; do openssl rand -hex 24 | tr -d '\n' > "$W/creds/$r-password"; done
new_sealing_key "$W/a"; new_sealing_key "$W/b"; seal_credentials "$W/a" "$W/creds"
check C3 "a sealing directory with four secrets is accepted" yields "" sealing_problem "$W/a"
no_plain_text() { local f; for f in "$W"/creds/*; do ! grep -rqF -e "$(< "$f")" -e "$(base64 -w0 < "$f")" "$W"/a/*.json || { echo "found ${f##*/}"; return 1; }; done; echo "4 passwords absent from the sealed files"; }
check C3 "the sealed files do not contain the passwords" no_plain_text
stable() { local before; before=$(cat "$W"/a/*.json | sha256sum); seal_credentials "$W/a" "$W/creds"; equals "$(cat "$W"/a/*.json | sha256sum)" "$before"; }
check C3 "sealing the same data again changes nothing" stable
restored() { credentials_from_sealed "$W/a" "$W/restored"; diff -r "$W/creds" "$W/restored" && echo "4 passwords equal"; }
check C3 "the passwords come back from the sealed files" restored
spoiled() {  # <expected problem> <command...>: run on a copy
  rm -rf "$W/s"; cp -a "$W/a" "$W/s"; (cd "$W/s" && "${@:2}"); local p; p=$(sealing_problem "$W/s"); [[ $p == *"$1"* ]] || { echo "got: '$p'"; return 1; }; echo "$p"
}
check C3 "another key does not open them" spoiled "cannot be opened with the key" cp "$W/b/tls.key" "$W/b/tls.crt" .
check C3 "a certificate of another key is noticed" spoiled "does not belong to the key" cp "$W/b/tls.crt" .
check C3 "a missing sealed file is noticed" spoiled "is missing" rm kyrn-app.api-database.json
check C3 "a sealed file moved to another Secret is noticed" spoiled "cannot be opened" cp kyrn-app.api-database.json kyrn-app.worker-database.json
check C3 "a readable key is noticed" spoiled "not a private regular file" chmod 644 tls.key

# --- the observers of admission, without a cluster ------------------------------------
# shellcheck source=tests/gitops/observers.sh
source "$KYRN_ROOT/tests/gitops/observers.sh"
O=$W/observers; mkdir "$O"
RAW='{"metadata":{"name":"cfg"},"webhooks":[{"name":"a","failurePolicy":"Fail","matchConditions":[{"name":"m","expression":"true"}],
    "namespaceSelector":{"matchExpressions":[{"key":"n","operator":"In","values":["kyrn-app"]}]},"rules":[{"apiGroups":[""],"apiVersions":["v1"],"operations":["CREATE"],"resources":["pods"]}],
    "clientConfig":{"caBundle":"AAAA","service":{"name":"kyverno-svc","namespace":"kyverno","path":"/x","port":443}}},{"name":"b","failurePolicy":"Fail","clientConfig":{"caBundle":"AAAA"}}]}'
hook() { jq -c "${1:-.}" <<<"$RAW" | jq -cS "$WEBHOOKS"; }  # [jq program that changes the configuration]
hook > "$O/base"
noticed() {  # <expected text> <event type> [jq program]
  { jq -c '{type:"ADDED"}+.' "$O/base"; hook "${3:-.}" | jq -c --arg t "$2" '{type:$t}+.'; } > "$O/events"
  yields "$1" webhook_changes "$O/base" "$O/events"
}
check C8 "watch control: the same content again is no change" noticed "" MODIFIED
check C8 "watch control: another CA is no change" noticed "" MODIFIED '.webhooks[].clientConfig.caBundle="BBBB"'
check C8 "watch: a deleted configuration" noticed "1 cfg deleted" DELETED
check C8 "watch: a removed webhook" noticed "1 cfg without a" MODIFIED 'del(.webhooks[0])'
check C8 "watch: empty rules" noticed "1 cfg: rules of a" MODIFIED '.webhooks[0].rules=[]'
check C8 "watch: a rule without CREATE" noticed "1 cfg: rules of a" MODIFIED '.webhooks[0].rules[0].operations=["DELETE"]'
check C8 "watch: another namespaceSelector" noticed "1 cfg: namespaceSelector of a" MODIFIED '.webhooks[0].namespaceSelector.matchExpressions[0].values=["other"]'
check C8 "watch: an added objectSelector" noticed "1 cfg: objectSelector of a" MODIFIED '.webhooks[0].objectSelector={matchLabels:{x:"y"}}'
check C8 "watch: another condition" noticed "1 cfg: matchConditions of a" MODIFIED '.webhooks[0].matchConditions[0].expression="false"'
check C8 "watch: failurePolicy Ignore" noticed "1 cfg: failurePolicy of a" MODIFIED '.webhooks[0].failurePolicy="Ignore"'
check C8 "watch: another target" noticed "1 cfg: clientConfig of a" MODIFIED '.webhooks[0].clientConfig.service.path="/y"'
reverted() { { hook '.webhooks[0].rules=[]' | jq -c '{type:"MODIFIED"}+.'; jq -c '{type:"MODIFIED"}+.' "$O/base"; } > "$O/events"; yields "1 cfg: rules of a" webhook_changes "$O/base" "$O/events"; }
check C8 "watch: a change that is taken back at once" reverted

# A stand-in with the choice that the attempt script makes. The live groups check the
# answers of the real one in the same way.
cat > "$O/try" <<'T'
#!/usr/bin/env bash
ns=kyrn-app; ((PROBE_N % 2 == 0)) || ns=envoy-gateway-system; echo "denied:$ns"
T
chmod +x "$O/try"
taking_turns() {
  "$KYRN_ROOT/tests/workload/prober.sh" run "$O/samples" 50 "$O/try" & local p=$! out; sleep 2; kill -TERM "$p"; wait "$p"
  alternates "$O/samples" || return 1
  out=$(longest_pause "$O/samples"); ((out >= 90 && out <= 300)) && echo "$(counts "$O/samples"), each policy at least every $out ms"
}
check C8 "attempts: the two policies are asked in turn" taking_turns
sed '0,/^result 4 .*/s//result 4 denied:envoy-gateway-system 1/' "$O/samples" > "$O/twice"
check C8 "attempts: a policy that is asked twice in a row is noticed" refuses "request 4 asked denied:envoy-gateway-system" alternates "$O/twice"
