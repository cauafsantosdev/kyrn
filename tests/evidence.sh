#!/usr/bin/env bash
# One envelope for the evidence of every gate. A run is a directory with
#   run.json       what ran, on which sources, tools and instance, and the outcome
#   results.jsonl  one line per check, carrying the ID of the run
#   <group>.log    complete output of each group
# shellcheck disable=SC2154

# evidence_open <name> <command>
evidence_open() {
  prepare_state_root
  EVIDENCE_RUN=$1-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 3)
  EVIDENCE_DIR=${EVIDENCE_DIR:-$KYRN_STATE_ROOT/evidence/$EVIDENCE_RUN}
  (umask 077; mkdir -p "$EVIDENCE_DIR")
  [[ ! -e $EVIDENCE_DIR/run.json ]] || die "evidence directory already holds a run: $EVIDENCE_DIR"
  EVIDENCE_FILE=$EVIDENCE_DIR/results.jsonl
  export EVIDENCE_RUN EVIDENCE_DIR EVIDENCE_FILE
  EVIDENCE_START=$(mono_ms)
  : > "$EVIDENCE_FILE"
  local fingerprint; fingerprint=$(source_fingerprint)
  jq -n --arg run "$EVIDENCE_RUN" --arg command "$2" --arg started "$(date -u +%FT%TZ)" --arg src "$fingerprint" \
    --arg lock "$(sha256sum < "$KYRN_ROOT/versions.env" | cut -d' ' -f1)" --arg docker "$(docker version -f '{{.Server.Version}}')" \
    --arg kernel "$(uname -r)" --arg kube "$KUBERNETES_VERSION" --arg node "$KIND_NODE_IMAGE" \
    --arg id "${INSTANCE_ID:-}" --arg name "${INSTANCE:-}" --arg profile "${PROFILE:-}" \
    '{run:$run,command:$command,started:$started,source_fingerprint:$src,versions_sha256:$lock,docker:$docker,kernel:$kernel,
      kubernetes:$kube,node_image:$node} + (if $id=="" then {} else {instance:$name,instance_id:$id,profile:$profile} end)' > "$EVIDENCE_DIR/run.json"
}

# evidence_close <exit status>
evidence_close() {
  local seconds after
  seconds=$((($(mono_ms) - EVIDENCE_START) / 1000)) after=$(source_fingerprint)
  EVIDENCE_SUMMARY=$(jq -rs 'group_by(.status)|map("\(.[0].status)=\(length)")|join(" ")' "$EVIDENCE_FILE")
  jq --argjson rc "$1" --arg s "$EVIDENCE_SUMMARY" --argjson sec "$seconds" --arg after "$after" --arg finished "$(date -u +%FT%TZ)" \
    --slurpfile r "$EVIDENCE_FILE" '. + {finished:$finished,seconds:$sec,exit_status:$rc,summary:$s,sources_unchanged:(.source_fingerprint==$after),
      gates:($r|group_by(.gate)|map({(.[0].gate):(group_by(.status)|map({(.[0].status):length})|add)})|add)}' \
    "$EVIDENCE_DIR/run.json" > "$EVIDENCE_DIR/.run.json.tmp"
  mv -f "$EVIDENCE_DIR/.run.json.tmp" "$EVIDENCE_DIR/run.json"
  log "$EVIDENCE_RUN: $EVIDENCE_SUMMARY in ${seconds}s, exit status $1; evidence in $EVIDENCE_DIR"
}

# run_group <group> [argument...]: one test script with its complete output kept.
# The group's own children write to the log, so its end is the end of the script.
run_group() {
  local rc=0 name=${1//\//-}
  EVIDENCE_GROUP=$1 "$KYRN_ROOT/tests/$1.sh" "${@:2}" 2>&1 3>&- | tee "$EVIDENCE_DIR/$name.log" >&2 || rc=1
  return "$rc"
}
