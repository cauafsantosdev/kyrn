#!/usr/bin/env bash
# One envelope for the evidence of every gate. A run is a directory with
#   run.json       what ran, on which sources, tools and instance, and the outcome
#   results.jsonl  one line per check, carrying the ID of the run
#   <group>.log    complete output of each group
#   sources.txt    mode, SHA-256 and path of every source file at the start
# A run whose sources changed on the way is kept, but it proves nothing about one
# revision: it is marked as invalidated and never ends with status 0. An interrupted
# run is closed as inconclusive. If it was killed, run.json has no "finished".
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
  local fingerprint
  : > "$EVIDENCE_DIR/.started"   # before the first file is read
  source_manifest > "$EVIDENCE_DIR/sources.txt"
  fingerprint=$(functional < "$EVIDENCE_DIR/sources.txt" | sha256sum | cut -d' ' -f1)
  jq -n --arg run "$EVIDENCE_RUN" --arg command "$2" --arg started "$(date -u +%FT%TZ)" --arg src "$fingerprint" \
    --arg lock "$(sha256sum < "$KYRN_ROOT/versions.env" | cut -d' ' -f1)" --arg docker "$(docker version -f '{{.Server.Version}}')" \
    --arg kernel "$(uname -r)" --arg kube "$KUBERNETES_VERSION" --arg node "$KIND_NODE_IMAGE" \
    --arg id "${INSTANCE_ID:-}" --arg name "${INSTANCE:-}" --arg profile "${PROFILE:-}" \
    '{run:$run,command:$command,started:$started,source_fingerprint:$src,versions_sha256:$lock,docker:$docker,kernel:$kernel,
      kubernetes:$kube,node_image:$node} + (if $id=="" then {} else {instance:$name,instance_id:$id,profile:$profile} end)' > "$EVIDENCE_DIR/run.json"
}

# Names of the sources that are not what they were when the run started. A file that
# was changed and changed back has the old content, but a new change time. The same goes
# for a directory that was replaced and put back, or in which something was added and
# removed again: its files look untouched, so the directory is named, with a final "/".
# Directories without functional sources do not count. The project directory itself
# counts only when it was moved, because local output and prose come and go in it: a file
# that was added there and removed again is not noticed, nor is a replaced parent.
changed_sources() {
  local now files
  now=$(source_manifest 2>&1) || { echo "(${now##*$'\n'})"; return 0; }
  files=$(changed_files "$now")
  {
    [[ -z $files ]] || echo "$files"
    cd "$KYRN_ROOT"
    find . -maxdepth 0 -cnewer "$EVIDENCE_DIR/.started" ! -newer "$EVIDENCE_DIR/.started" -print
    functional <<<"$now" | cut -d' ' -f3- | awk -F/ '{d=""; for (i=1; i<NF; i++) {d=d $i "/"; if (!(d in was)) {was[d]; print d}}}' | tr '\n' '\0' |
      find -files0-from - -maxdepth 0 -cnewer "$EVIDENCE_DIR/.started" -print | while IFS= read -r d; do
        awk -v d="$d" 'index($0, d)==1 && substr($0, length(d)+1) !~ "/" {found=1} END {exit !found}' <<<"$files" || echo "$d"
      done
  } | LC_ALL=C sort -u
}
changed_files() {  # <manifest now>
  local now=$1
  {
    diff <(functional < "$EVIDENCE_DIR/sources.txt") <(functional <<<"$now") | sed -nE 's/^[<>] [0-7]{6} [0-9a-f]{64} //p' || true
    (cd "$KYRN_ROOT" && functional <<<"$now" | cut -d' ' -f3- | tr '\n' '\0' | find -files0-from - -maxdepth 0 -cnewer "$EVIDENCE_DIR/.started" -print)
  } | LC_ALL=C sort -u
}

# evidence_close <exit status>: sets EVIDENCE_STATUS, the status to leave with
evidence_close() {
  local seconds changed
  EVIDENCE_STATUS=$1 seconds=$((($(mono_ms) - EVIDENCE_START) / 1000)) changed=$(changed_sources)
  rm -f -- "$EVIDENCE_DIR/.started"
  if [[ -n $changed ]]; then
    ((EVIDENCE_STATUS != 0)) || EVIDENCE_STATUS=75   # inconclusive
    jq -cn --arg t "$(date -u +%FT%TZ)" --arg run "$EVIDENCE_RUN" --arg detail "$(paste -sd' ' <<<"$changed" | cut -c1-600)" \
      '{time:$t,run:$run,group:"evidence",gate:"SRC",status:"INCONCLUSIVE",ms:0,check:"the sources stay the same during the run",detail:$detail}' >> "$EVIDENCE_FILE"
    log "INVALIDATED: sources changed during the run: $(paste -sd' ' <<<"$changed" | cut -c1-300)"
  fi
  EVIDENCE_SUMMARY=$(jq -rs 'group_by(.status)|map("\(.[0].status)=\(length)")|join(" ")' "$EVIDENCE_FILE")
  jq --argjson rc "$EVIDENCE_STATUS" --arg s "$EVIDENCE_SUMMARY" --argjson sec "$seconds" --arg changed "$changed" --arg finished "$(date -u +%FT%TZ)" \
    --slurpfile r "$EVIDENCE_FILE" '. + {finished:$finished,seconds:$sec,exit_status:$rc,summary:$s,sources_unchanged:($changed==""),
      changed_sources:($changed|split("\n")|map(select(.!=""))),
      gates:($r|group_by(.gate)|map({(.[0].gate):(group_by(.status)|map({(.[0].status):length})|add)})|add)}' \
    "$EVIDENCE_DIR/run.json" > "$EVIDENCE_DIR/.run.json.tmp"
  mv -f "$EVIDENCE_DIR/.run.json.tmp" "$EVIDENCE_DIR/run.json"
  log "$EVIDENCE_RUN: $EVIDENCE_SUMMARY in ${seconds}s, exit status $EVIDENCE_STATUS; evidence in $EVIDENCE_DIR"
}

# run_group <group> [argument...]: one test script with its complete output kept.
# The group's own children write to the log, so its end is the end of the script. It
# runs beside this shell, so that a signal can end it.
run_group() {
  local rc=0 name=${1//\//-} out
  out=$EVIDENCE_DIR/.output.$name; mkfifo "$out"
  tee "$EVIDENCE_DIR/$name.log" < "$out" >&2 & local reader=$!
  EVIDENCE_GROUP=$1 "$KYRN_ROOT/tests/$1.sh" "${@:2}" > "$out" 2>&1 3>&- & local script=$!
  echo "$script" > "$EVIDENCE_DIR/.running.$name"
  wait "$script" || rc=1
  wait "$reader" || rc=1
  rm -f -- "$out" "$EVIDENCE_DIR/.running.$name"
  return "$rc"
}

# end_on_signals: a run that is told to stop ends its groups, waits until they have
# cleaned up and closes the evidence. What was observed until then is already there.
end_on_signals() { trap 'evidence_interrupted INT 130' INT; trap 'evidence_interrupted TERM 143' TERM; }
evidence_interrupted() {
  local mark p pids=() end=$((SECONDS + 60))
  trap '' INT TERM
  for mark in "$EVIDENCE_DIR"/.running.*; do [[ ! -e $mark ]] || pids+=("$(< "$mark")"); done
  for p in "${pids[@]}"; do kill -TERM "$p" 2>/dev/null || true; pkill -TERM -P "$p" 2>/dev/null || true; done
  for p in "${pids[@]}"; do while kill -0 "$p" 2>/dev/null && ((SECONDS < end)); do sleep 0.2; done; done
  jq -cn --arg t "$(date -u +%FT%TZ)" --arg run "$EVIDENCE_RUN" --arg s "$1" \
    '{time:$t,run:$run,group:"evidence",gate:"RUN",status:"INCONCLUSIVE",ms:0,check:"the run reaches its end",detail:"ended by SIG\($s)"}' >> "$EVIDENCE_FILE"
  evidence_close "$2"
  rm -f -- "$EVIDENCE_DIR"/.output.* "$EVIDENCE_DIR"/.running.*
  exit "$EVIDENCE_STATUS"
}
