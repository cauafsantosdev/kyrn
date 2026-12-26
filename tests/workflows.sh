#!/usr/bin/env bash
# C2, C3: rules for the GitHub workflows, and proof that each rule can fail.
# shellcheck disable=SC2016  # jq and perl programs
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
"$KYRN_ROOT/bootstrap/tools.sh" --supply
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
FLOWS=$KYRN_ROOT/.github/workflows

# yaml_json <file>: Helm is the pinned YAML parser of this project.
yaml_json() {
  local c; c=$(mktemp -d "$W/chart.XXXXXX"); mkdir "$c/templates"
  printf 'apiVersion: v2\nname: x\nversion: 0.0.0\n' > "$c/Chart.yaml"; cp "$1" "$c/in.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: x}\ndata:\n  json: {{ .Files.Get "in.yaml" | fromYaml | toJson | quote }}\n' > "$c/templates/x.yaml"
  helm_template x "$c" | sed -n 's/^  json: //p' | jq -ce 'fromjson|if .Error then error(.Error) else . end'
}

# The complete contract. Prints one line per violation.
RULES='
  def allowed: {"ci.yaml":["pull_request"],"publish.yaml":["push"],"checks.yaml":["workflow_call"]};
  def job_rights($f;$j): if $f=="publish.yaml" and $j=="publish" then {contents:"read",packages:"write","id-token":"write"}
    elif $f=="publish.yaml" and $j=="verify" then {contents:"read",packages:"read"} else {contents:"read"} end;
  . as $w | (.on // .["true"]) as $on
  | (if ($on|type)=="string" then {($on):null} elif ($on|type)=="array" then ([$on[]|{(.):null}]|add) else $on end) as $on
  | (if allowed[$f]==null then "unexpected workflow file" else empty end),
    (if ($on|keys)!=(allowed[$f]//[]) then "unexpected trigger: \($on|keys|join(","))" else empty end),
    (if $f=="publish.yaml" and (($w.jobs.publish.needs//[]|sort)!=["build","checks"] or $w.jobs.publish.if!="github.ref == '"'"'refs/heads/main'"'"'" or $w.jobs.verify.needs!="publish")
      then "publishing does not depend on tests, scan and main" else empty end),
    (if $f=="publish.yaml" and $on.push!={"branches":["main"]} then "publishing is not limited to main" else empty end),
    (if ($w.permissions|type)!="object" or (($w.permissions|del(.contents))!={}) or (($w.permissions.contents//"read")!="read") then "workflow permissions are not read-only" else empty end),
    ($w.jobs|to_entries[]|.key as $j|.value as $job|
      (if ($job.permissions|type)!="object" then "job \($j): no explicit permissions" else
        ($job.permissions|to_entries[]|select(job_rights($f;$j)[.key]!=.value)|"job \($j): permission \(.key)=\(.value)") end),
      (if $job.uses then (if $job.uses!="./.github/workflows/checks.yaml" then "job \($j): foreign workflow" else empty end),
          (if $job.secrets then "job \($j): passes secrets" else empty end)
        else (if $job["runs-on"]!="ubuntu-26.04" then "job \($j): unexpected runner" else empty end),
          (if ($job["timeout-minutes"]|type)!="number" then "job \($j): no time limit" else empty end) end),
      ($job.steps[]?|
        (select(.uses)|(if .uses|test("^actions/(checkout|setup-go|upload-artifact|download-artifact)@[0-9a-f]{40}$")|not then "job \($j): action is not pinned by commit: \(.uses)" else empty end),
          (if (.uses|startswith("actions/checkout@")) and .with["persist-credentials"]!=false then "job \($j): checkout keeps the token" else empty end)),
        (select(.run)|if .run|test("\\$\\{\\{") then "job \($j): expression inside a script" else empty end))),
    (if [$w|..|strings|select(test("\\bsecrets\\b"))]|length>0 then "uses a stored secret" else empty end)'
problems() { local json; json=$(yaml_json "$1") || return 1; jq -r --arg f "${2:-$(basename "$1")}" "$RULES" <<<"$json"; }
obeys() { equals "$(problems "$@")" ""; }

lint() { (cd "$KYRN_ROOT" && "$KYRN_BIN/actionlint" -no-color -shellcheck "$KYRN_BIN/shellcheck" -pyflakes= "$@") && echo "no findings"; }
check C3 "actionlint accepts the workflows" lint
mapfile -t flows < <(cd "$FLOWS" && LC_ALL=C ls -A)
check C2 "the workflows are the expected ones" equals "${flows[*]}" "checks.yaml ci.yaml publish.yaml"
for f in "${flows[@]}"; do check C2 "$f obeys the rules" obeys "$FLOWS/$f"; done
go_version() { equals "$(sed -n 's/^ *go-version: //p' "$FLOWS/checks.yaml")" "$(sed -E 's/.*golang:([0-9.]+)-.*/\1/' <<<"$IMAGE_GO_BUILDER")"; }
check C3 "CI uses the Go version of the image build" go_version

# mutated <file> <expected violation> <perl expression>: the rule must name the defect.
mutated() {
  local out; cp "$FLOWS/$1" "$W/$1"; perl -0pi -e "$3" "$W/$1"
  cmp -s "$FLOWS/$1" "$W/$1" && { echo "the mutation changed nothing"; return 1; }
  out=$(problems "$W/$1") || { echo "not readable"; return 1; }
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
extra() { equals "$(problems "$FLOWS/ci.yaml" other.yaml | head -1)" "unexpected workflow file"; }
check C2 "rejects an additional workflow file" extra
broken() { sed 's/runs-on:/runs-onn:/' "$FLOWS/ci.yaml" > "$W/broken.yaml"; refuses 'unexpected key "runs-onn"' lint "$W/broken.yaml"; }
check C3 "control: actionlint names a misspelled key" broken
