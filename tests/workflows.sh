#!/usr/bin/env bash
# C2, C3: rules for the GitHub workflows, and proof that each rule can fail.
# shellcheck disable=SC2016  # jq and perl programs
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
"$KYRN_ROOT/bootstrap/tools.sh" --supply
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
FLOWS=$KYRN_ROOT/.github/workflows CONTRACT=$KYRN_ROOT/tests/workflows.contract.yaml

# yaml_json <file>: Helm is the pinned YAML parser of this project.
yaml_json() {
  local c; c=$(mktemp -d "$W/chart.XXXXXX"); mkdir "$c/templates"
  cp "$1" "$c/in.yaml" || return 1
  printf 'apiVersion: v2\nname: x\nversion: 0.0.0\n' > "$c/Chart.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: x}\ndata:\n  json: {{ .Files.Get "in.yaml" | fromYaml | toJson | quote }}\n' > "$c/templates/x.yaml"
  helm_template x "$c" | sed -n 's/^  json: //p' | jq -ce 'fromjson|if .Error then error(.Error) else . end'
}

# Prints one line per violation. Keys and conditions are lists of what is allowed.
# Containers and services are not: they would replace the shell and the files of the
# tests. Steps, matrix, outputs and called workflows must be those of the contract.
RULES='
  def allowed: {"ci.yaml":["pull_request"],"publish.yaml":["push"],"checks.yaml":["workflow_call"]};
  def job_rights($f;$j): if $f=="publish.yaml" and $j=="publish" then {contents:"read",packages:"write","id-token":"write"}
    elif $f=="publish.yaml" and $j=="verify" then {contents:"read",packages:"read"} else {contents:"read"} end;
  def unexpected($allowed): keys-$allowed|.[]|"unexpected key \(.)";
  def step: del(.name)|if .run then .run|=rtrimstr("\n") else . end;
  ($contract[$f]//{}) as $agreed | . as $w | (.on // .["true"]) as $on
  | (if ($on|type)=="string" then {($on):null} elif ($on|type)=="array" then ([$on[]|{(.):null}]|add) else $on end) as $on
  | (if allowed[$f]==null then "unexpected workflow file" else empty end),
    (if ($on|keys)!=(allowed[$f]//[]) then "unexpected trigger: \($on|keys|join(","))" else empty end),
    (if $f=="publish.yaml" and (($w.jobs.publish.needs//[]|sort)!=["build","checks"] or $w.jobs.publish.if!="github.ref == '"'"'refs/heads/main'"'"'" or $w.jobs.verify.needs!="publish")
      then "publishing does not depend on tests, scan and main" else empty end),
    (if $f=="publish.yaml" and $on.push!={"branches":["main"]} then "publishing is not limited to main" else empty end),
    (if $f!="publish.yaml" and ([$on[]|select(.!=null)]|length)>0 then "the trigger has a filter or an input" else empty end),
    (if ($w.permissions|type)!="object" or (($w.permissions|del(.contents))!={}) or (($w.permissions.contents//"read")!="read") then "workflow permissions are not read-only" else empty end),
    ($w|unexpected(["name","on","true","permissions","concurrency","jobs"])),
    (if ($w.jobs|keys)!=($agreed|keys) then "the jobs are not the agreed ones: \($w.jobs|keys|join(","))" else empty end),
    ($w.jobs|to_entries[]|.key as $j|.value as $job|
      ($job|unexpected(["name","uses","needs","if","runs-on","timeout-minutes","permissions","outputs","strategy","steps","continue-on-error"])|"job \($j): \(.)"),
      (if [$job,$job.steps[]?|has("continue-on-error")]|any then "job \($j): continue-on-error hides a failure" else empty end),
      (if ($job|has("if")) and [$f,$j]!=["publish.yaml","publish"] then "job \($j): condition on the job" else empty end),
      (if $job.uses!=$agreed[$j].uses then "job \($j): not the agreed workflow" else empty end),
      (if $job.outputs!=$agreed[$j].outputs then "job \($j): not the agreed outputs" else empty end),
      (if $job.strategy!=$agreed[$j].strategy then "job \($j): not the agreed matrix" else empty end),
      ([$job.steps[]?|step] as $have|[$agreed[$j].steps[]?|step] as $want
        |if $have!=$want then "job \($j): not the agreed steps: \(($have-$want)[0]//"one is missing or moved"|tojson)" else empty end),
      (if ($job.permissions|type)!="object" then "job \($j): no explicit permissions" else
        ($job.permissions|to_entries[]|select(job_rights($f;$j)[.key]!=.value)|"job \($j): permission \(.key)=\(.value)") end),
      (if $job.uses then (if $job.uses!="./.github/workflows/checks.yaml" then "job \($j): foreign workflow" else empty end),
          (if $job.secrets then "job \($j): passes secrets" else empty end)
        else (if $job["runs-on"]!="ubuntu-26.04" then "job \($j): unexpected runner" else empty end),
          (if ($job["timeout-minutes"]|type)!="number" then "job \($j): no time limit" else empty end) end),
      ($job.steps[]?|
        (unexpected(["name","id","uses","with","if","env","run","continue-on-error"])|"job \($j): \(.) in a step"),
        (select(has("if") and ([(.uses//""|sub("@.*";"")),.if]|IN(["actions/upload-artifact","always()"],["actions/setup-go","contains(fromJSON('"'"'[\"application\", \"image\"]'"'"'), matrix.name)"])|not))
          |"job \($j): condition on the step \(.name//.uses): \(.if)"),
        (select(.uses)|(if .uses|test("^actions/(checkout|setup-go|upload-artifact|download-artifact)@[0-9a-f]{40}$")|not then "job \($j): action is not pinned by commit: \(.uses)" else empty end),
          (if (.uses|startswith("actions/checkout@")) and .with["persist-credentials"]!=false then "job \($j): checkout keeps the token" else empty end),
          (if (.uses|startswith("actions/checkout@")) and (.with|keys)!=["persist-credentials"] then "job \($j): checkout of something else" else empty end)),
        (select(.run)|if .run|test("\\$\\{\\{") then "job \($j): expression inside a script" else empty end))),
    (if [$w|..|strings|select(test("\\bsecrets\\b"))]|length>0 then "uses a stored secret" else empty end)'
AGREED=$(yaml_json "$CONTRACT")
problems() {  # <file> [name]
  local json; json=$(yaml_json "$1") || { echo "cannot read $1"; return 1; }
  jq -r --arg f "${2:-${1##*/}}" --argjson contract "$AGREED" "$RULES" <<<"$json"
}
obeys() { yields "" problems "$@"; }

# lint [other workflow]: actionlint looks for the project in the directories above. The
# copy is a project of its own, so the result depends neither on a Git checkout nor
# on one that happens to surround an exported copy.
lint() {
  local p; p=$(mktemp -d "$W/project.XXXXXX"); mkdir -p "$p/.git" "$p/.github"
  cp -R "$FLOWS" "$KYRN_ROOT/.github/actionlint.yaml" "$p/.github/" || return 1
  (($# == 0)) || cp "$1" "$p/.github/workflows/" || return 1
  (cd "$p" && "$KYRN_BIN/actionlint" -no-color -shellcheck "$KYRN_BIN/shellcheck" -pyflakes=) || return 1
  echo "no findings"
}
check C3 "actionlint accepts the workflows" lint
listing=$(cd "$FLOWS" && LC_ALL=C ls -A); mapfile -t flows <<<"$listing"
check C2 "the workflows are the expected ones" equals "${flows[*]}" "checks.yaml ci.yaml publish.yaml"
for f in "${flows[@]}"; do check C2 "$f obeys the rules" obeys "$FLOWS/$f"; done
go_version() {
  [[ $IMAGE_GO_BUILDER =~ golang:([0-9.]+)- ]] || { echo "no version in $IMAGE_GO_BUILDER"; return 1; }
  yields "${BASH_REMATCH[1]}" sed -n 's/^ *go-version: //p' "$FLOWS/checks.yaml"
}
check C3 "CI uses the Go version of the image build" go_version

# altered <file> <perl expression>: the violations of a changed copy.
altered() {
  local rc=0; cp "$FLOWS/$1" "$W/$1" && perl -0pi -e "$2" "$W/$1" || return 1
  cmp -s "$FLOWS/$1" "$W/$1" || rc=$?
  ((rc == 1)) || { echo "the mutation changed nothing"; return 1; }
  problems "$W/$1"
}
# mutated <file> <expected violation> <perl expression>: the rule must name the defect.
mutated() {
  local out; out=$(altered "$1" "$3") || { echo "$out"; return 1; }
  grep -F -m1 -- "$2" <<<"$out" || { echo "not reported: ${out:-no violation}"; return 1; }
}
check C2 "rejects pull_request_target" mutated ci.yaml "unexpected trigger: pull_request_target" 's/pull_request:/pull_request_target:/'
check C2 "rejects packages: write on pull requests" mutated ci.yaml "permission packages=write" 's/(name: permissions.*?contents: read\n)/$1      packages: write\n/s'
check C2 "rejects id-token on pull requests" mutated ci.yaml "permission id-token=write" 's/(name: permissions.*?contents: read\n)/$1      id-token: write\n/s'
check C2 "rejects write access for the whole workflow" mutated ci.yaml "workflow permissions are not read-only" 's/^permissions:\n  contents: read/permissions: write-all/m'
check C2 "rejects a job without explicit permissions" mutated publish.yaml "job build: no explicit permissions" 's/(  build:.*?)    permissions:\n      contents: read\n/$1/s'
check C2 "rejects signing rights in the build job" mutated publish.yaml "job build: permission id-token=write" 's/(  build:.*?contents: read\n)/$1      id-token: write\n/s'
check C2 "rejects publishing from other branches" mutated publish.yaml "publishing is not limited to main" 's/branches: \[main\]/branches: [main, "m3-**"]/'
check C2 "rejects a manual trigger" mutated publish.yaml "unexpected trigger: push,workflow_dispatch" 's/^on:\n/on:\n  workflow_dispatch:\n/m'
check C2 "rejects a stored secret" mutated ci.yaml "uses a stored secret" 's/github\.token/secrets.PAT/'
check C3 "rejects an action pinned by tag" mutated checks.yaml "action is not pinned by commit: actions/checkout@v7" 's/checkout\@[0-9a-f]{40}/checkout\@v7/'
check C3 "rejects an action of another owner" mutated checks.yaml "action is not pinned by commit: evil/checkout" 's/actions\/checkout/evil\/checkout/'
check C3 "rejects a checkout that keeps the token" mutated checks.yaml "checkout keeps the token" 's/persist-credentials: false/persist-credentials: true/'
check C3 "rejects an expression inside a script" mutated publish.yaml "expression inside a script" 's/scripts\/publish-image\.sh dist/scripts\/publish-image.sh \${{ github.head_ref }}/'
check C2 "rejects publishing without the tests" mutated publish.yaml "does not depend on tests" 's/needs: \[checks, build\]/needs: [build]/'
check C2 "rejects publishing after failed tests" mutated publish.yaml "does not depend on tests" 's/if: github.ref == /if: always() && github.ref == /'
check C2 "rejects indirect access to stored secrets" mutated ci.yaml "uses a stored secret" 's/github\.token/toJSON(secrets)/'
check C2 "rejects handing secrets to a called workflow" mutated ci.yaml "passes secrets" 's/(uses: \.\/\S+)/$1\n    secrets: inherit/'
check C2 "rejects a foreign called workflow" mutated ci.yaml "foreign workflow" 's/uses: \.\/\S+/uses: evil\/x\/.github\/workflows\/y.yaml\@main/'
check C3 "rejects another runner" mutated checks.yaml "unexpected runner" 's/ubuntu-26\.04/ubuntu-latest/'
check C3 "rejects a job without a time limit" mutated checks.yaml "no time limit" 's/    timeout-minutes: 20\n//'

# The tests themselves: they must run, unchanged, and their failure must count.
AT_TEST='      - name: Test\n'
check C2 "rejects continue-on-error on a test step" mutated checks.yaml "job test: continue-on-error" "s/($AT_TEST)/\$1        continue-on-error: true\n/"
check C2 "rejects continue-on-error on a job" mutated checks.yaml "job test: continue-on-error" 's/(    timeout-minutes: 20\n)/$1    continue-on-error: true\n/'
check C2 "rejects if: false on a test step" mutated checks.yaml "condition on the step Test: false" "s/($AT_TEST)/\$1        if: false\n/"
check C2 "rejects a condition on the called tests" mutated ci.yaml "job checks: condition on the job" 's/(  checks:\n)/$1    if: false\n/'
AT_JOB='(    timeout-minutes: 20\n)' DIGEST=sha256:$(printf 'a%.0s' {1..64})
check C3 "rejects a container" mutated checks.yaml "job test: unexpected key container" "s/$AT_JOB/\$1    container: alpine:3.23\n/"
check C3 "rejects a container with a digest" mutated checks.yaml "job test: unexpected key container" "s/$AT_JOB/\$1    container:\n      image: alpine:3.23\@$DIGEST\n/"
check C3 "rejects a container next to the signing rights" mutated publish.yaml "job publish: unexpected key container" "s/(  publish:\n    needs)/  publish:\n    container: alpine:3.23\@$DIGEST\n    needs/"
check C3 "rejects a service" mutated checks.yaml "job test: unexpected key services" "s/$AT_JOB/\$1    services:\n      db:\n        image: postgres:18\@$DIGEST\n        volumes: [\"\/:\/host\"]\n/"
check C3 "rejects another commit of a known action" mutated checks.yaml "job test: not the agreed steps" "s/checkout\@[0-9a-f]{40}/checkout\@${DIGEST:7:40}/"
check C3 "rejects an additional download over the tests" mutated checks.yaml "job test: not the agreed steps" "s/($AT_TEST)/      - uses: actions\/download-artifact\@9000827ccba6bdab643e8b6fd33ac0654aef8333\n        with: {name: x, path: tests}\n\$1/"
check C3 "rejects another input of an action" mutated publish.yaml "job publish: not the agreed steps" 's/(download-artifact.*?path: )dist/$1scripts/s'
check C2 "rejects an additional job" mutated ci.yaml "the jobs are not the agreed ones" 's/(jobs:\n)/$1  other:\n    uses: .\/.github\/workflows\/checks.yaml\n/'
check C2 "rejects a missing job" mutated ci.yaml "the jobs are not the agreed ones: permissions" 's/  checks:\n.*?(  permissions:\n    name)/$1/s'
check C2 "rejects another called workflow of this repository" mutated ci.yaml "job checks: not the agreed workflow" 's/workflows\/checks\.yaml/workflows\/publish.yaml/'
check C2 "rejects an unknown key of a job" mutated publish.yaml "job publish: unexpected key environment" 's/(  publish:\n)/$1    environment: production\n/'
check C2 "rejects a verification that does not follow publishing" mutated publish.yaml "publishing does not depend on tests, scan and main" 's/needs: publish\n/needs: build\n/'
check C2 "rejects another test command" mutated checks.yaml "job test: not the agreed steps" 's/tests\/run\.sh "\$\{groups\[\@\]\}"/true/'
check C2 "rejects a test command whose failure is ignored" mutated ci.yaml "job permissions: not the agreed steps" 's/(run\.sh pr-permissions)/$1 || true/'
check C2 "rejects other variables for the test command" mutated checks.yaml "job test: not the agreed steps" 's/GROUPS_TO_RUN: .*/GROUPS_TO_RUN: static/'
check C2 "rejects an additional command before the tests" mutated checks.yaml "job test: not the agreed steps" "s/($AT_TEST)/      - run: echo x\n\$1/"
check C2 "rejects a test group left out" mutated checks.yaml "job test: not the agreed matrix" 's/ +- \{name: safety.*\n//'
check C2 "rejects another shell for all commands" mutated checks.yaml "unexpected key defaults" 's/^(jobs:\n)/defaults:\n  run:\n    shell: "true {0}"\n$1/m'
check C2 "rejects another shell for a step" mutated checks.yaml "unexpected key shell in a step" "s/($AT_TEST)/\$1        shell: \"true {0}\"\n/"
check C2 "rejects testing other sources" mutated checks.yaml "checkout of something else" 's/(persist-credentials: false\n)/$1          ref: main\n/'
check C2 "rejects a filter that skips the tests" mutated ci.yaml "the trigger has a filter" 's/pull_request:\n/pull_request:\n    paths-ignore: ["**"]\n/'
check C7 "rejects another digest handed to the next job" mutated publish.yaml "job publish: not the agreed outputs" 's/digest: \$\{\{ steps\.publish.*/digest: sha256:0/'
check C2 "rejects a build without the scan" mutated publish.yaml "job build: not the agreed steps" 's/ +scripts\/scan-image\.sh dist\n//'

extra() {
  local out; out=$(problems "$FLOWS/ci.yaml" other.yaml) || { echo "$out"; return 1; }
  equals "${out%%$'\n'*}" "unexpected workflow file"
}
check C2 "rejects an additional workflow file" extra
broken() { sed 's/runs-on:/runs-onn:/' "$FLOWS/ci.yaml" > "$W/broken.yaml"; refuses 'unexpected key "runs-onn"' lint "$W/broken.yaml"; }
check C3 "control: actionlint names a misspelled key" broken
other_input() { sed 's#^    uses: \./.*#&\n    with: {surprise: 1}#' "$FLOWS/ci.yaml" > "$W/broken.yaml"; refuses 'input "surprise" is not defined' lint "$W/broken.yaml"; }
check C3 "control: actionlint reads the called workflow" other_input

# A file that cannot be read has no violations to report. That is an error, not a pass.
check C2 "a missing workflow is an error" refuses "cannot read" obeys "$W/none.yaml"
if ((EUID != 0)); then
  locked() { cp "$FLOWS/ci.yaml" "$W/ci.yaml"; chmod 000 "$W/ci.yaml"; refuses "cannot read" obeys "$W/ci.yaml"; rm -f "$W/ci.yaml"; }
  check C2 "an unreadable workflow is an error" locked
else skip C2 "an unreadable workflow is an error" "root reads every file"; fi
no_yaml() { printf 'jobs: [\n' > "$W/ci.yaml"; refuses "cannot read" obeys "$W/ci.yaml"; : > "$W/ci.yaml"; refuses "status 5" obeys "$W/ci.yaml"; }
check C2 "a damaged or empty workflow is an error" no_yaml
