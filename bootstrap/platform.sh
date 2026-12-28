#!/usr/bin/env bash
# The GitOps layer that bootstrap keeps in its own hands: Sealed Secrets, Argo CD,
# its projects and its root Application. Everything else comes from gitops/.
# shellcheck disable=SC2154

GITOPS_APPS=(gateway-crds network-defaults envoy-gateway kyverno admission-policies gateway reference)

# --- the source that Argo CD follows ----------------------------------------------

anonymous_git() { env -u GIT_ASKPASS -u SSH_ASKPASS GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0 git "$@"; }

# Repository and revision: explicit, else those of the running instance, else the
# repository of the approved publisher and its main branch.
select_source() {
  local live=''
  load_identity "$KYRN_ROOT/policies/supply-chain/identity.env"
  [[ $STACK != gitops ]] || live=$(kc -n argocd get applications.argoproj.io root --ignore-not-found -o json | jq -r '.spec.source | "\(.repoURL) \(.targetRevision)"')
  GIT_REPOSITORY=${GITOPS_REPOSITORY:-${live% *}} GIT_REVISION=${GITOPS_REVISION:-${live#* }}
  GIT_REPOSITORY=${GIT_REPOSITORY:-https://github.com/$ID_REPOSITORY.git} GIT_REVISION=${GIT_REVISION:-main}
  [[ $GIT_REPOSITORY =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]+$ ]] || die "GITOPS_REPOSITORY must be an https URL without credentials"
  [[ $GIT_REVISION =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || die "invalid GITOPS_REVISION"
}

# Argo CD reads the repository without credentials, so the same is tried here before
# anything changes. The files that bootstrap applies must be those of the revision.
check_source() {
  local d f err; d=$(mktemp -d "$STATE_DIR/.git.XXXXXX")
  anonymous_git init -q --bare "$d"
  if ! err=$(anonymous_git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30 -C "$d" fetch -q --depth=1 "$GIT_REPOSITORY" "$GIT_REVISION" 2>&1); then
    rm -rf "$d"; die "Argo CD could not read revision '$GIT_REVISION' of $GIT_REPOSITORY: $(tail -1 <<<"$err"). Nothing was changed"
  fi
  GIT_COMMIT=$(git -C "$d" rev-parse 'FETCH_HEAD^{commit}')
  for f in versions.env clusters/reference-image.yaml policies/namespaces.yaml policies/supply-chain/identity.env \
    platform/argocd/{access,namespaces,projects,root,values}.yaml platform/sealed-secrets/values.yaml; do
    [[ $(git -C "$d" rev-parse -q --verify "FETCH_HEAD:$f") == "$(git hash-object --no-filters "$KYRN_ROOT/$f")" ]] ||
      { rm -rf "$d"; die "$f differs between this checkout and revision '$GIT_REVISION' (${GIT_COMMIT:0:12}). Check out that revision. Nothing was changed"; }
  done
  rm -rf "$d"
  log "ok    $GIT_REPOSITORY at '$GIT_REVISION' is ${GIT_COMMIT:0:12}"
}

# The published image that this revision deploys.
published_image() {
  local f=$KYRN_ROOT/clusters/reference-image.yaml repository digest
  repository=$(sed -n 's/^repository: //p' "$f") digest=$(sed -n 's/^digest: //p' "$f")
  [[ $repository == "$ID_IMAGE" ]] || die "clusters/reference-image.yaml does not use the repository of the approved publisher"
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "clusters/reference-image.yaml has no digest"
  IMAGE_PUBLISHED=$repository@$digest
}
published_build() { "$KYRN_BIN/crane" config "$IMAGE_PUBLISHED" | jq -er '.config.Labels["kyrn.local/build-id"] | select(test("^[0-9a-f]{40}$"))'; }

# --- rendering --------------------------------------------------------------------

render_sealed_secrets() {  # <key ID>: a new ID restarts the controller
  local values; values=$(mktemp "$STATE_DIR/.values.XXXXXX")
  render_pinned "$KYRN_ROOT/platform/sealed-secrets/values.yaml" "KEY_ID=$1" > "$values"
  helm_template sealed-secrets "$KYRN_CACHE/manifests/sealed-secrets-$SEALED_SECRETS_VERSION.tgz" -n sealed-secrets --include-crds -f "$values"
  rm -f "$values"
}

render_platform() {  # <output-directory>
  local out=$1 values; values=$(mktemp "$STATE_DIR/.values.XXXXXX")
  cp "$KYRN_ROOT/policies/namespaces.yaml" "$out/50-namespaces.yaml"
  cp "$KYRN_ROOT/platform/argocd/namespaces.yaml" "$out/51-namespaces.yaml"
  render_sealed_secrets "$(sealing_key_id "$STATE_DIR/sealing")" > "$out/60-sealed-secrets.yaml"
  render_pinned "$KYRN_ROOT/platform/argocd/values.yaml" > "$values"
  helm_template argocd "$KYRN_CACHE/manifests/argo-cd-$ARGOCD_VERSION.tgz" -n argocd -f "$values" > "$out/70-argocd.yaml"
  cp "$KYRN_ROOT/platform/argocd/access.yaml" "$out/71-access.yaml"
  render "$KYRN_ROOT/platform/argocd/projects.yaml" "GIT_REPOSITORY=$GIT_REPOSITORY" > "$out/72-projects.yaml"
  render "$KYRN_ROOT/platform/argocd/root.yaml" "GIT_REPOSITORY=$GIT_REPOSITORY" "GIT_REVISION=$GIT_REVISION" \
    "GATEWAY_NODEPORT=$GATEWAY_NODEPORT" > "$out/80-root.yaml"
  rm -f "$values"
}

# --- Sealed Secrets -----------------------------------------------------------------

apply_sealing_key() {  # <sealing directory>
  offline_kubectl create secret tls "sealing-key-$(sealing_key_id "$1")" -n sealed-secrets --cert="$1/tls.crt" --key="$1/tls.key" \
    --dry-run=client -o json | jq '.metadata.labels={"sealedsecrets.bitnami.com/sealed-secrets-key":"active"}' | kapply -
}
# Remove every sealing key but the current one from the cluster.
remove_other_keys() {  # <sealing directory>
  local names; names=$(kc -n sealed-secrets get secrets -l sealedsecrets.bitnami.com/sealed-secrets-key -o json |
    jq -r --arg keep "sealing-key-$(sealing_key_id "$1")" '[.items[].metadata.name] | if index($keep) then .[]|select(.!=$keep) else error("the current key is not in the cluster") end')
  # shellcheck disable=SC2086  # one word for each Secret
  [[ -z $names ]] || kc -n sealed-secrets delete secret $names >/dev/null
}
sealed_secret_synced() {  # <namespace/name>
  kc -n "${1%/*}" get sealedsecrets.bitnami.com "${1#*/}" -o json |
    jq -e '.metadata.generation as $g | .status.observedGeneration==$g and any(.status.conditions[]?; .type=="Synced" and .status=="True")'
}
# The controller replaces only Secrets that allow it.
adopt_secrets() {
  local s
  for s in "${SEALED_SECRETS[@]}"; do
    [[ -z $(kc -n "${s%/*}" get secret "${s#*/}" --ignore-not-found -o name) ]] ||
      kc -n "${s%/*}" annotate secret "${s#*/}" sealedsecrets.bitnami.com/managed=true --overwrite >/dev/null
  done
}
apply_sealed() {  # <sealing directory>
  local s
  for s in "${SEALED_SECRETS[@]}"; do kapply "$1/$(sealed_file "$s")"; done
  for s in "${SEALED_SECRETS[@]}"; do wait_for 90 "$s unsealed" sealed_secret_synced "$s" || die "Sealed Secrets could not open $s"; done
}
install_sealed_secrets() {  # <key ID>
  render_sealed_secrets "$1" | kapply -
  KC_TIMEOUT=0 kc wait --for=condition=Established --timeout=60s crd/sealedsecrets.bitnami.com >/dev/null
  rollout sealed-secrets deployment/sealed-secrets
}

# --- Argo CD --------------------------------------------------------------------------

install_argocd() {  # <directory with the rendered manifests>
  if [[ -z $(kc -n argocd get secret argocd-redis --ignore-not-found -o name) ]]; then
    openssl rand -hex 24 | tr -d '\n' | kc -n argocd create secret generic argocd-redis --from-file=auth=/dev/stdin >/dev/null
  fi
  kapply "$1/70-argocd.yaml"
  KC_TIMEOUT=0 kc wait --for=condition=Established --timeout=60s crd/applications.argoproj.io crd/appprojects.argoproj.io >/dev/null
  # Access rules and projects exist before anything can be synchronized.
  kapply "$1/71-access.yaml"
  kapply "$1/72-projects.yaml"
  rollout argocd deployment/argocd-redis
  rollout argocd deployment/argocd-repo-server 300s
  rollout argocd statefulset/argocd-application-controller 300s
  rollout argocd deployment/argocd-server 300s
}

applications() { kc -n argocd get applications.argoproj.io -o json; }
applications_ready() {
  applications | jq -e --args '[.items[]|select(.status.sync.status=="Synced" and .status.health.status=="Healthy" and
    (.status.operationState.phase // "Succeeded")=="Succeeded")|.metadata.name] as $ok | [$ARGS.positional[]|select(IN($ok[])|not)]==[]' root "${GITOPS_APPS[@]}"
}
report_applications() {
  applications 2>/dev/null | jq -r '.items[] | "\(.metadata.name): \(.status.sync.status // "unknown"), \(.status.health.status // "unknown")",
    (.status.conditions[]? | "    \(.type): \(.message[0:400])"),
    (select(.status.operationState.phase? as $p | $p!=null and $p!="Succeeded") | "    sync \(.status.operationState.phase): \(.status.operationState.message[0:400])")' >&2 || true
}
# Ask for a new comparison at once instead of waiting for the next poll.
refresh_applications() { kc -n argocd annotate applications.argoproj.io "$@" argocd.argoproj.io/refresh=normal --overwrite >/dev/null; }

# --- handover ---------------------------------------------------------------------------

# Every object of the child Applications as "<Kind.version.group> <namespace> <name> <Application>".
# The group of core kinds is empty and leaves a final dot, which kubectl needs.
managed_objects() {
  applications | jq -r '.items[]|select(.metadata.name!="root")|.metadata.name as $app|.status.resources[]?|select(.hook!=true)|
    "\(.kind).\(.version).\(.group // "") \(.namespace // "-") \(.name) \($app)"' | sort -u
}
has_manager() { jq -e --arg m "$1" 'any(.metadata.managedFields[]?; .manager==$m)' >/dev/null; }

# with_managers <function>: call it with the object of every line as standard input
# and "<kind> <namespace> <name> <Application>" as arguments.
with_managers() {
  local kind ns name app object args list
  list=$(managed_objects); [[ -n $list ]] || { log "Argo CD reports no managed objects"; return 1; }
  while read -r kind ns name app <&3; do
    args=(); [[ $ns == - ]] || args=(-n "$ns")
    object=$(kc "${args[@]}" get "$kind" "$name" --show-managed-fields -o json) || return 1
    "$1" "$kind" "$ns" "$name" "$app" <<<"$object" || return 1
  done 3<<<"$list"
}
unclaimed() { has_manager argocd-controller || echo "$4"; }
leftover() { ! has_manager kyrn-bootstrap || echo "$1 $2/$3"; }

# Argo CD does not write an object that already matches Git. One explicit full
# synchronization makes it an owner of every field that Git contains.
claim_objects() {
  local app apps started
  apps=$(with_managers unclaimed | sort -u) || return 1
  for app in $apps; do
    started=$(date -u +%FT%TZ)
    kc -n argocd patch applications.argoproj.io "$app" --type=merge -p '{"operation":{"initiatedBy":{"username":"kyrn-bootstrap"},"sync":{"prune":false,"syncOptions":["ServerSideApply=true"]}}}' >/dev/null
    wait_for 180 "Application $app took over all its objects" sync_finished_since "$app" "$started"
  done
}
sync_finished_since() {
  applications | jq -e --arg n "$1" --arg t "$2" '.items[]|select(.metadata.name==$n)|(.operation==null) and .status.operationState.phase=="Succeeded" and .status.operationState.startedAt>=$t'
}

# Give up the fields that "make deploy" owned. An object without fields is applied
# in the old name: what Argo CD also owns stays, and what only bootstrap had set and
# Git does not contain is removed.
release_object() {
  local object; object=$(cat)
  has_manager kyrn-bootstrap <<<"$object" || return 0
  has_manager argocd-controller <<<"$object" || { log "Argo CD does not own any field of $1 $2/$3"; return 1; }
  jq '{apiVersion, kind, metadata: (.metadata | {name} + (if .namespace then {namespace} else {} end))}' <<<"$object" | kapply -
  echo "$1 $2/$3"
}
release_bootstrap_fields() {
  local released left
  claim_objects
  released=$(with_managers release_object)
  left=$(bootstrap_leftovers)
  [[ -z $left ]] || die "bootstrap still owns fields of: $(paste -sd, <<<"$left")"
  log "ok    bootstrap released $(sed '/^$/d' <<<"$released" | wc -l) object(s) to Argo CD"
}
bootstrap_leftovers() { with_managers leftover; }
# The Sealed Secrets controller writes a Secret without claiming equal values, so an
# empty apply would delete them. Only the entries of the old manager are removed.
release_secret_fields() {
  local s object patch left
  for s in "${SEALED_SECRETS[@]}"; do
    object=$(kc -n "${s%/*}" get secret "${s#*/}" --show-managed-fields -o json)
    # From the last entry to the first, so that the positions stay valid.
    patch=$(jq -c '[.metadata.managedFields // []|to_entries[]|select(.value.manager=="kyrn-bootstrap").key]|reverse|map({op:"remove",path:"/metadata/managedFields/\(.)"})' <<<"$object")
    [[ $patch != '[]' ]] || continue
    jq -c --argjson remove "$patch" '[{op:"test",path:"/metadata/resourceVersion",value:.metadata.resourceVersion}]+$remove' <<<"$object" |
      kc -n "${s%/*}" patch secret "${s#*/}" --type=json --patch-file=/dev/stdin >/dev/null
  done
  left=$(secret_leftovers)
  [[ -z $left ]] || die "bootstrap still owns fields of: $(paste -sd, <<<"$left")"
}
# Argo CD neither manages nor sees the four Secrets, so managed_objects does not
# contain them. Prints names only, never data. A Secret that cannot be read, or that
# nobody owns, is an error and not a clean answer.
secret_leftovers() {
  local s object
  for s in "${SEALED_SECRETS[@]}"; do
    object=$(kc -n "${s%/*}" get secret "${s#*/}" --show-managed-fields -o json) || return 1
    jq -e '(.metadata.managedFields // [])|length>0' <<<"$object" >/dev/null || { log "no owner is recorded for Secret $s"; return 1; }
    leftover Secret "${s%/*}" "${s#*/}" <<<"$object"
  done
}
# The migration Job of the last "make deploy" is not in Git. It has finished.
remove_bootstrap_migration() {
  local jobs
  jobs=$(kc -n kyrn-data get jobs -l app.kubernetes.io/name=migrate -o json | jq -r '.items[]|select(any(.status.conditions[]?; .type=="Complete" and .status=="True"))
    |select(.metadata.annotations["argocd.argoproj.io/tracking-id"]==null)|.metadata.name')
  # shellcheck disable=SC2086  # one word for each Job
  [[ -z $jobs ]] || kc -n kyrn-data delete job $jobs --wait=true >/dev/null
}
