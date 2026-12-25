#!/usr/bin/env bash
# Idempotent installation of the gateway and the reference workload.
# shellcheck disable=SC2154

# Identity of the local build: every build input, including the pinned base
# images. The same sources always yield the same tag. KYRN_BUILD_SALT makes the
# identity unique, which forces a real build (see experiments/reproduce.sh).
reference_image() {
  local files f
  files=$("$KYRN_ROOT/scripts/source-files.sh" | grep '^apps/reference/')
  INPUT_FINGERPRINT=$(cd "$KYRN_ROOT" && {
    while IFS= read -r f; do sha256sum "$f"; done <<<"$files"
    printf '%s\n' "$IMAGE_GO_BUILDER" "$IMAGE_RUNTIME" "$REFERENCE_VERSION"
  } | sha256sum | cut -c1-40)
  BUILD_ID=$INPUT_FINGERPRINT
  [[ -z ${KYRN_BUILD_SALT:-} ]] || BUILD_ID=$(printf '%s\n' "$INPUT_FINGERPRINT" "$KYRN_BUILD_SALT" | sha256sum | cut -c1-40)
  SOURCE_TAG=src-$BUILD_ID
  IMAGE_REFERENCE=kyrn.local/reference:$SOURCE_TAG
}

image_labels() {
  docker image inspect "$IMAGE_REFERENCE" 2>/dev/null |
    jq -r '.[0].Config.Labels | "\(.["kyrn.local/build-id"]) \(.["kyrn.local/source-fingerprint"])"'
}

build_reference_image() {
  local labels build_log=$STATE_DIR/build.log
  labels=$(image_labels || true)
  if [[ $labels == "$BUILD_ID $INPUT_FINGERPRINT" ]]; then log "ok    image $SOURCE_TAG already built"; return 0; fi
  log "building $IMAGE_REFERENCE from $KYRN_ROOT/apps/reference"
  docker build --progress=plain --platform linux/amd64 --provenance=false -t "$IMAGE_REFERENCE" \
    --build-arg "BUILDER_IMAGE=$(image_repo "$IMAGE_GO_BUILDER")@$(image_digest "$IMAGE_GO_BUILDER")" \
    --build-arg "RUNTIME_IMAGE=$(image_repo "$IMAGE_RUNTIME")@$(image_digest "$IMAGE_RUNTIME")" \
    --build-arg "VERSION=$REFERENCE_VERSION" --build-arg "SOURCE=$BUILD_ID" --build-arg "INPUTS=$INPUT_FINGERPRINT" \
    "$KYRN_ROOT/apps/reference" > "$build_log" 2>&1 || { tail -20 "$build_log" >&2; die "image build failed"; }
  labels=$(image_labels)
  [[ $labels == "$BUILD_ID $INPUT_FINGERPRINT" ]] || die "the built image does not carry its identity"
}

# Copy the exact build to every eligible node and compare config digests.
load_reference_image() {
  local archive=$STATE_DIR/reference-image.tar node pids=()
  docker save -o "$archive" "$IMAGE_REFERENCE"
  REFERENCE_CONFIG_DIGEST=sha256:$(tar -xOf "$archive" manifest.json | jq -r '.[0].Config' | sed -E 's#^blobs/sha256/##; s#\.json$##')
  [[ $REFERENCE_CONFIG_DIGEST =~ ^sha256:[0-9a-f]{64}$ ]] || die "could not read the image identity"
  for node in $(expected_workers); do load_reference_on_node "$node" "$archive" & pids+=($!); done
  wait_all "${pids[@]}" || die "reference image could not be loaded"
  rm -f "$archive"
  log "ok    $SOURCE_TAG (${REFERENCE_CONFIG_DIGEST:0:19}) verified on $(expected_workers | wc -l) worker(s)"
}

node_image_id() { docker exec "$1" crictl inspecti -o json "$IMAGE_REFERENCE" 2>/dev/null | jq -r .status.id; }

load_reference_on_node() {
  local i
  [[ $(node_image_id "$1" || true) == "$REFERENCE_CONFIG_DIGEST" ]] && return 0
  docker exec -i "$1" ctr -n k8s.io images import - < "$2" >/dev/null || return 1
  for ((i = 0; i < 50; i++)); do
    [[ $(node_image_id "$1" || true) == "$REFERENCE_CONFIG_DIGEST" ]] && return 0
    sleep 0.2
  done
  log "image on $1 does not match the local build"; return 1
}

# --- database credentials -------------------------------------------------------
# PostgreSQL reads the passwords only while it initializes an empty volume.
# Afterwards a regenerated file would lock the application out, so credentials
# are created exactly once and every later run only verifies them.

CREDENTIAL_ROLES=(postgres owner api worker)

# Print what is wrong with a credential directory, nothing if it is complete.
credential_problem() {
  local role f seen=' ' value
  [[ -d $1 && ! -L $1 && -O $1 ]] || { echo "the directory is missing or unsafe"; return; }
  for role in "${CREDENTIAL_ROLES[@]}"; do
    f=$1/$role-password
    [[ -e $f || -L $f ]] || { echo "$role-password is missing"; return; }
    [[ -f $f && ! -L $f && -O $f && $(stat -c %a -- "$f") == 600 ]] || { echo "$role-password is not a private regular file"; return; }
    [[ -s $f ]] || { echo "$role-password is empty"; return; }
    value=$(< "$f")
    [[ $value =~ ^[0-9a-f]{48}$ ]] || { echo "$role-password is damaged"; return; }
    [[ $seen != *" $value "* ]] || { echo "$role-password repeats another password"; return; }
    seen+="$value "
  done
}

# yes if a database volume or its Secret exists. A failed lookup stops the run.
database_exists() {
  local claim secret
  claim=$(kc -n kyrn-data get persistentvolumeclaim data-postgres-0 --ignore-not-found -o name)
  secret=$(kc -n kyrn-data get secret postgres-credentials --ignore-not-found -o name)
  if [[ -n $claim || -n $secret || $STACK == reference ]]; then echo yes; else echo no; fi
}

# Both sides as sorted "<file> <base64>" lines, compared in memory only.
local_credentials() { local r; for r in "${CREDENTIAL_ROLES[@]}"; do echo "$r-password $(base64 -w0 < "$1/$r-password")"; done | sort; }
cluster_credentials() { kc -n kyrn-data get secret postgres-credentials -o json | jq -er '.data|to_entries[]|"\(.key) \(.value)"' | sort; }

ensure_credentials() {
  local d=$STATE_DIR/credentials existing problem secret new role ours theirs
  existing=$(database_exists)
  if [[ $existing == no && ! -e $d && ! -L $d ]]; then
    new=$(mktemp -d "$STATE_DIR/.credentials.XXXXXX")
    (umask 077; for role in "${CREDENTIAL_ROLES[@]}"; do openssl rand -hex 24 | tr -d '\n' > "$new/$role-password"; done)
    problem=$(credential_problem "$new")
    [[ -z $problem ]] || die "credential generation failed: $problem"
    mv -T "$new" "$d"
    log "ok    new database credentials generated"
    return 0
  fi
  problem=$(credential_problem "$d")
  if [[ -n $problem && $existing == yes ]]; then
    die "the local credentials of the existing database are unusable: $problem. Nothing was changed. Run: make recover-credentials INSTANCE=$INSTANCE"
  elif [[ -n $problem ]]; then
    die "$d is unusable: $problem. No database exists yet and nothing was changed. Remove that directory to generate a new set"
  fi
  secret=$(kc -n kyrn-data get secret postgres-credentials --ignore-not-found -o name)
  if [[ -n $secret ]]; then
    ours=$(local_credentials "$d") theirs=$(cluster_credentials)
    [[ $ours == "$theirs" ]] ||
      die "the local credentials differ from those of the existing database. Nothing was changed. Run: make recover-credentials INSTANCE=$INSTANCE"
  fi
}

apply_secret() {  # <namespace> <name> <key=file>...
  local ns=$1 name=$2 args=() pair; shift 2
  for pair in "$@"; do args+=("--from-file=$pair"); done
  kc -n "$ns" create secret generic "$name" "${args[@]}" --dry-run=client -o yaml | kapply -
}

render_gateway_crds() {
  helm_template kyrn-crds "$KYRN_CACHE/manifests/gateway-crds-helm-$ENVOY_GATEWAY_VERSION.tgz" \
    --set crds.gatewayAPI.enabled=true --set crds.gatewayAPI.channel=standard --set crds.envoyGateway.enabled=true
}

render_backend() {
  helm_template reference "$KYRN_ROOT/charts/reference-backend" -n kyrn-data --set "image=$IMAGE_REFERENCE" \
    --set "postgresImage=$IMAGE_POSTGRES" "$@"
}

render_workload() {  # <output-directory>
  local out=$1 values
  values=$(mktemp "$STATE_DIR/.values.XXXXXX")
  render_gateway_crds > "$out/50-gateway-crds.yaml"
  cp "$KYRN_ROOT/policies/namespaces.yaml" "$out/60-namespaces.yaml"
  cp "$KYRN_ROOT/policies/network/default-deny.yaml" "$out/61-default-deny.yaml"
  render "$KYRN_ROOT/platform/gateway/controller-values.yaml" "IMAGE_ENVOY_GATEWAY=$IMAGE_ENVOY_GATEWAY" > "$values"
  # The certificate Job is a self-deleting hook and is applied separately.
  helm_template eg "$KYRN_CACHE/manifests/gateway-helm-$ENVOY_GATEWAY_VERSION.tgz" -n envoy-gateway-system --skip-crds \
    --set crds.enabled=false -f "$values" --no-hooks > "$out/70-gateway-controller.yaml"
  render "$KYRN_ROOT/platform/gateway/gateway.yaml" "IMAGE_ENVOY=$IMAGE_ENVOY" "GATEWAY_NODEPORT=$GATEWAY_NODEPORT" > "$out/80-gateway.yaml"
  # Separate files, because they are applied in separate steps.
  render_backend -s templates/network-policies.yaml > "$out/90-backend-policies.yaml"
  render_backend -s templates/postgres.yaml > "$out/91-postgres.yaml"
  render_backend -s templates/migrate.yaml > "$out/92-migrate.yaml"
  render_backend -s templates/worker.yaml > "$out/93-worker.yaml"
  helm_template api "$KYRN_ROOT/charts/http-service" -n kyrn-app -f "$KYRN_ROOT/clusters/reference-api.values.yaml" \
    --set "image.sourceTag=$SOURCE_TAG" --api-versions gateway.networking.k8s.io/v1/HTTPRoute > "$out/94-api.yaml"
  rm -f "$values"
}

ensure_gateway_certificates() {
  local values name
  kc -n envoy-gateway-system get secret envoy-gateway >/dev/null 2>&1 && return 0
  values=$(mktemp "$STATE_DIR/.values.XXXXXX")
  render "$KYRN_ROOT/platform/gateway/controller-values.yaml" "IMAGE_ENVOY_GATEWAY=$IMAGE_ENVOY_GATEWAY" > "$values"
  helm_template eg "$KYRN_CACHE/manifests/gateway-helm-$ENVOY_GATEWAY_VERSION.tgz" -n envoy-gateway-system --skip-crds \
    --set crds.enabled=false -f "$values" -s templates/certgen-rbac.yaml -s templates/certgen.yaml | kapply -
  rm -f "$values"
  wait_for 120 "gateway certificates" kc -n envoy-gateway-system get secret envoy-gateway envoy
}

gateway_programmed() {
  kc -n kyrn-gateway get gateway kyrn -o json | jq -e '
    .metadata.generation as $g | any(.status.conditions[]?; .type=="Programmed" and .status=="True" and .observedGeneration==$g)'
}
route_accepted() {
  kc -n kyrn-app get httproute api -o json | jq -e '
    .metadata.generation as $g | [.status.parents[]?.conditions[]? | select(.status=="True" and .observedGeneration==$g) | .type] | contains(["Accepted","ResolvedRefs"])'
}
api_answers() {
  [[ $(curl -fsS --noproxy '*' -m 5 --resolve "api.kyrn.localhost:$HTTP_PORT:127.0.0.1" "http://api.kyrn.localhost:$HTTP_PORT/version" | jq -r .source) == "$BUILD_ID" ]]
}

# --- schema migration -----------------------------------------------------------

# "<version>|<checksum>" of every migration in this source tree.
expected_migrations() {
  local f n
  for f in "$KYRN_ROOT"/apps/reference/migrations/[0-9]*.sql; do
    n=${f##*/}; n=${n%%_*}
    printf '%d|%s\n' "$((10#$n))" "$(sha256sum < "$f" | cut -d' ' -f1)"
  done
}
applied_migrations() {
  kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -v ON_ERROR_STOP=1 \
    -c 'SELECT version, checksum FROM schema_migrations ORDER BY version'
}
# The database holds exactly this release's migrations, or those plus newer ones.
schema_is_current() {
  local have want
  have=$(applied_migrations 2>/dev/null) || return 1
  want=$(expected_migrations)
  [[ -n $want && $have$'\n' == "$want"$'\n'* ]]
}

migration_status() {  # <job>
  local job; job=$(kc -n kyrn-data get job "$1" --ignore-not-found -o json)
  [[ -n $job ]] || { echo absent; return 0; }
  jq -er --arg image "$IMAGE_REFERENCE" '
    def is($t): any(.status.conditions[]?; .type==$t and .status=="True");
    if .spec.template.spec.containers[0].image!=$image then "foreign" elif is("Complete") then "complete" elif is("Failed") then "failed" else "running" end' <<<"$job"
}

# Run this release's migration and return only when the database proves it. An
# earlier Job says nothing about a database that lacks the schema, so it is
# replaced instead of trusted.
run_migration() {  # <manifest>
  local job status start=$SECONDS
  job=$(sed -n 's/^  name: \(migrate-[0-9a-f]\{12\}\)$/\1/p' "$1")
  [[ $job == migrate-* && $job != *$'\n'* ]] || die "the migration manifest names no single Job"
  status=$(migration_status "$job")
  if [[ $status == failed || $status == foreign ]] || { [[ $status == complete ]] && ! schema_is_current; }; then
    log "replacing migration Job $job ($status)"
    kc -n kyrn-data delete job "$job" --wait=true >/dev/null
  fi
  kapply "$1"
  while :; do
    status=$(migration_status "$job")
    case $status in
      complete) break ;;
      running) ;;
      *) kc -n kyrn-data logs "job/$job" --tail=3 >&2 || true
         die "migration Job $job is $status. The API and the worker were not changed" ;;
    esac
    ((SECONDS - start < ${MIGRATION_TIMEOUT:-330})) || die "migration Job $job did not finish. The API and the worker were not changed"
    sleep 1
  done
  schema_is_current || die "migration Job $job completed, but the database does not have this release's schema. The API and the worker were not changed"
  log "ok    schema migrated ($job, $((SECONDS - start))s)"
}

install_workload() {
  local out c=$STATE_DIR/credentials
  ensure_credentials
  reference_image
  build_reference_image
  out=$(mktemp -d "$STATE_DIR/.manifests.XXXXXX")
  render_workload "$out"
  load_images "$(expected_workers)" "$IMAGE_ENVOY_GATEWAY" "$IMAGE_ENVOY" "$IMAGE_POSTGRES"
  load_reference_image

  kapply "$out/50-gateway-crds.yaml"
  KC_TIMEOUT=0 kc wait --for=condition=Established --timeout=60s crd/gateways.gateway.networking.k8s.io \
    crd/httproutes.gateway.networking.k8s.io crd/envoyproxies.gateway.envoyproxy.io >/dev/null
  kapply "$out/60-namespaces.yaml"
  kapply "$out/61-default-deny.yaml"
  ensure_gateway_certificates
  kapply "$out/70-gateway-controller.yaml"

  apply_secret kyrn-data postgres-credentials "postgres-password=$c/postgres-password" "owner-password=$c/owner-password" \
    "api-password=$c/api-password" "worker-password=$c/worker-password"
  apply_secret kyrn-data migrate-database "password=$c/owner-password"
  apply_secret kyrn-app api-database "password=$c/api-password"
  apply_secret kyrn-app worker-database "password=$c/worker-password"
  rollout envoy-gateway-system deployment/envoy-gateway
  kapply "$out/80-gateway.yaml"

  # Strict order: database, then schema, then the processes that use it. While
  # the migration runs, or if it fails, the previous API and worker stay as they are.
  kapply "$out/90-backend-policies.yaml"
  kapply "$out/91-postgres.yaml"
  rollout kyrn-data statefulset/postgres
  run_migration "$out/92-migrate.yaml"
  kapply "$out/93-worker.yaml"
  kapply "$out/94-api.yaml"
  rm -rf "$out"

  rollout kyrn-app deployment/api
  rollout kyrn-app deployment/worker
  wait_for 120 "gateway programmed" gateway_programmed
  wait_for 60 "route accepted" route_accepted
  wait_for 60 "API answers through 127.0.0.1:$HTTP_PORT with this build" api_answers
}
