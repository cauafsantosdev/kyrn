#!/usr/bin/env bash
# C1: run inside a pull request workflow. The token of the run can read the
# repository, but it can neither publish a package nor obtain a signing identity.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
[[ ${GITHUB_ACTIONS:-} == true && ${GITHUB_EVENT_NAME:-} == pull_request ]] || die "this group runs only in a pull request workflow"
"$KYRN_ROOT/bootstrap/tools.sh" --publish
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
export DOCKER_CONFIG=$W
IMAGE=$(sed -n 's/^IMAGE=//p' "$KYRN_ROOT/policies/supply-chain/identity.env")
printf 'header = "Authorization: Bearer %s"\n' "${GITHUB_TOKEN:?}" > "$W/curl"
api() { curl -sS -o "$W/answer" -w '%{http_code}' -K "$W/curl" "$@"; }
reads() { equals "$(api "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/contents/README.md")" 200; }
check C1 "control: the token can read the repository" reads
writes() { equals "$(api -X POST -d "{\"ref\":\"refs/heads/must-not-exist\",\"sha\":\"$GITHUB_SHA\"}" "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/git/refs")" 403; }
check C1 "the token cannot create a branch" writes
no_identity() { equals "${ACTIONS_ID_TOKEN_REQUEST_URL:-}${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" "" && echo "no request address, no request token"; }
check C1 "the run cannot request an identity token" no_identity
"$KYRN_BIN/crane" auth login "${IMAGE%%/*}" -u "$GITHUB_ACTOR" --password-stdin <<<"$GITHUB_TOKEN" >/dev/null 2>&1
no_push() {
  local out; printf x > "$W/file"; tar -C "$W" -cf "$W/layer.tar" file
  "$KYRN_BIN/crane" append --oci-empty-base -f "$W/layer.tar" -t example.test/x:1 -o "$W/image.tar" >/dev/null 2>&1
  if out=$("$KYRN_BIN/crane" push "$W/image.tar" "$IMAGE:must-not-exist" 2>&1); then echo "the push succeeded"; return 1; fi
  grep -iE -m1 -o 'denied[^"]*|403 Forbidden|write_package[^"]*' <<<"$out" || { echo "wrong reason: $out"; return 1; }
}
check C1 "the token cannot publish an image" no_push
