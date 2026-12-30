#!/usr/bin/env bash
# B7: follow the public instructions from an isolated copy of the sources.
# Usage: reproduce.sh <profile>
# The copy is built from the explicit source inventory. It has no Git metadata,
# an empty home directory, a clean environment, an empty download cache (unless
# KYRN_CACHE_DIR is set) and newly generated credentials. A build salt gives the
# application image an identity of its own, so it is compiled from the copy
# instead of being found on the host. Docker's image store and its cache of
# base and module layers remain shared: this is not a test of an untouched host.
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
profile=${1:-full}
require_local_docker
unset EVIDENCE_DIR
evidence_open "reproduce-$profile" "experiments/reproduce.sh $profile"
OUT=$EVIDENCE_DIR; unset EVIDENCE_DIR
INSTANCE=$(random_name r) PORT=$(random_port) SALT=$(openssl rand -hex 16)
WORK=$KYRN_STATE_ROOT/reproduce-$INSTANCE IMAGE_ID='' RC=1
state=$WORK/home/.local/state/kyrn/instances/$INSTANCE
finish() { stop_sampler; EVIDENCE_DIR=$OUT evidence_close "$RC"; ((RC == 0)) || log "the copy is kept in $WORK"; exit "$EVIDENCE_STATUS"; }
trap finish EXIT
(umask 077; mkdir -p "$WORK/src" "$WORK/home")
cd "$KYRN_ROOT" || exit

export_sources() {
  scripts/source-files.sh > "$OUT/inventory.txt"
  tar -cf - -T "$OUT/inventory.txt" | tar -xf - -C "$WORK/src"
  diff <(cd "$WORK/src" && find . ! -type d -printf '%P\n' | LC_ALL=C sort) "$OUT/inventory.txt" || return 1
  if grep -E '(^|/)(AGENTS|CLAUDE|GEMINI)[^/]*\.md$|(^|/)\.(git|agents|claude|codex|agent)/|kubeconfig$|\.(pem|key)$' "$OUT/inventory.txt"; then echo "private files in the inventory"; return 1; fi
  (cd "$WORK/src" && xargs -a "$OUT/inventory.txt" -d '\n' sha256sum) > "$OUT/inventory.sha256"
  echo "$(wc -l < "$OUT/inventory.txt") files, inventory $(sha256sum < "$OUT/inventory.sha256" | cut -c1-16)"
}
# The scripts of the copy compute the same fingerprint for themselves.
same_sources() { equals "$(bash -c 'source "$1/scripts/lib.sh"; source_fingerprint' - "$WORK/src")" "$(source_fingerprint)"; }
check B7 "public sources exported without private files" export_sources
check B7 "the copy has the fingerprint of this revision" same_sources

in_copy() {  # <name> <command...>: one documented command, in the copy and a clean environment
  local name=$1; shift
  (cd "$WORK/src" && env -i PATH="$PATH" HOME="$WORK/home" INSTANCE="$INSTANCE" PROFILE="$profile" HTTP_PORT="$PORT" KYRN_BUILD_SALT="$SALT" \
    EVIDENCE_DIR="$OUT/$name" ${KYRN_CACHE_DIR:+KYRN_CACHE_DIR="$KYRN_CACHE_DIR"} "$@") > "$OUT/$name.log" 2>&1
}
step() {  # <name> <command...>
  local t rc=0; t=$(mono_ms)
  in_copy "$@" || rc=$?
  ((rc == 0)) || { tail -20 "$OUT/$1.log"; return "$rc"; }
  printf '{"step":"%s","ms":%d}\n' "$1" $(($(mono_ms) - t)) >> "$OUT/steps.jsonl"
  tail -1 "$OUT/$1.log"
}
downloads=empty; [[ -z ${KYRN_CACHE_DIR:-} ]] || downloads=shared
start_observation "kyrn-$INSTANCE" "$OUT"
check B7 "make doctor" step doctor make doctor
check B7 "make up ($profile, $downloads download cache)" step up make up
BUILD_START=$(date -u +%s)
check B7 "make deploy" step deploy make deploy

# --- the image was really compiled from this copy ----------------------------------------
built_here() {
  local tag want inputs json created log_file=$OUT/build.log
  cp "$state/build.log" "$log_file"
  read -r tag want inputs < <(cd "$WORK/src" && KYRN_BUILD_SALT=$SALT bash -c 'source scripts/lib.sh; source bootstrap/workload.sh; reference_image; echo "$IMAGE_REFERENCE $BUILD_ID $INPUT_FINGERPRINT"')
  json=$(docker image inspect "$tag")
  jq -r '.[0].Id' <<<"$json" > "$OUT/image-id"
  equals "$(jq -r '.[0].Config.Labels|"\(.["kyrn.local/build-id"]) \(.["kyrn.local/source-fingerprint"])"' <<<"$json")" "$want $inputs" >/dev/null || return 1
  created=$(date -u +%s -d "$(jq -r '.[0].Created' <<<"$json")")
  ((created >= BUILD_START)) || { echo "the image is older than this run"; return 1; }
  # BuildKit prints "#<n> [build …] RUN go build" and, if it was reused, "#<n> CACHED".
  local n; n=$(sed -n 's/^\(#[0-9]*\) \[build [^]]*\] RUN go build .*/\1/p' "$log_file" | sort -u)
  [[ $n =~ ^#[0-9]+$ ]] || { echo "no compilation in the build log"; return 1; }
  ! grep -qx "$n CACHED" "$log_file" || { echo "the compilation came from the cache"; return 1; }
  grep -qE "^$n DONE " "$log_file" || { echo "the compilation did not finish"; return 1; }
  echo "compiled in this run; reused layers: $(grep -cE '^#[0-9]+ CACHED$' "$log_file" || true) (base image, modules or sources)"
}
check B7 "the application image was compiled from the copy" built_here
IMAGE_ID=$(< "$OUT/image-id")
runs_here() { equals "$(curl -fsS --noproxy '*' -m 5 --resolve "api.kyrn.localhost:$PORT:127.0.0.1" "http://api.kyrn.localhost:$PORT/version" | jq -r .source)" "$(docker image inspect "$IMAGE_ID" | jq -r '.[0].Config.Labels["kyrn.local/build-id"]')"; }
check B7 "the running API reports that build" runs_here
new_credentials() {
  local role other n=0
  for role in postgres owner api worker; do
    for other in "$KYRN_STATE_ROOT"/instances/*/credentials/"$role-password" "$OBSERVED_HOME"/instances/*/credentials/"$role-password"; do
      [[ -f $other ]] || continue
      n=$((n + 1)); ! cmp -s "$other" "$state/credentials/$role-password" || { echo "credentials were reused"; return 1; }
    done
  done; echo "different from $n existing files"
}
check B7 "credentials are new" new_credentials
sleep 20; awk -f experiments/summarize.awk "$OUT/resources.csv" > "$OUT/resources-idle.json"
check B7 "make verify" step verify make verify
check B7 "make resilience" step resilience make resilience
check B7 "make repeat" step repeat make repeat
"$KYRN_ROOT/experiments/controllers.sh" list "$WORK/home/.local/state/kyrn" > "$OUT/own-controllers"
unconfirmed() { if in_copy unconfirmed make down; then echo "data was destroyed without confirmation"; return 1; fi; grep -o 'nothing was removed' "$OUT/unconfirmed.log"; }
check B7 "make down keeps data without confirmation" unconfirmed
check B7 "make status" step status make status
check B7 "documented kubectl wrapper" step kubectl scripts/kubectl.sh get pods -A
check B7 "resource sampler still running" sampler_alive
check B7 "make down with confirmation" step down make down CONFIRM="$INSTANCE"
check B7 "make down again" step down-again make down
stray() { local s; s=$(find "$WORK/home" -mindepth 1 -maxdepth 1 ! -name .local ! -name .docker -printf '%f '); equals "$s" "" && echo "only Kyrn state and Docker client files"; }
check B7 "home directory stays clean" stray
stop_sampler
check B7 "unrelated objects preserved" tests/snapshot.sh compare "$OUT/before"
check B7 "resource samples are complete" resources
no_state() { [[ $WORK == "$KYRN_STATE_ROOT/reproduce-$INSTANCE" && ! -e $state ]] && echo "removed"; }
check B7 "no private state left" no_state
rm -rf -- "$WORK"
# Only the image compiled by this run, by its ID. It carries this run's salted identity.
docker rmi "$IMAGE_ID" >/dev/null
RC=0
jq -cn --arg i "$INSTANCE" --arg p "$profile" --arg c "$downloads" --slurpfile s "$OUT/steps.jsonl" --argjson r "$(resources)" --argjson n "$(neighbours)" \
  --slurpfile idle "$OUT/resources-idle.json" --argjson checks "$(cat "$OUT"/*/results.jsonl | jq -s 'group_by(.status)|map({(.[0].status):length})|add')" \
  '{instance:$i,profile:$p,download_cache:$c,ms:($s|map({(.step):.ms})|add),checks:$checks,neighbour_changes:$n,resources:$r,idle_node_mem_mib:$idle[0].node_mem_last_mib}' | tee "$OUT/summary.json"
