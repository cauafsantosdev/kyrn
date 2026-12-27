#!/usr/bin/env bash
# C5, C7, C8, C9: identity, exceptions, verification and the order of publishing.
# Publishing runs against a registry on loopback and a simulated cosign. Real
# signatures are checked on public third-party images; nothing is signed here.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --dev
"$KYRN_ROOT/bootstrap/tools.sh" --supply
W=$(mktemp -d) REGISTRY='' LISTENER=''
trap 'rc=$?; for p in $REGISTRY $LISTENER; do kill "$p" 2>/dev/null || true; done; rm -rf -- "$W"; exit "$rc"' EXIT
POLICY=$KYRN_ROOT/policies/supply-chain REAL_BIN=$KYRN_BIN
status() {  # <status> <expected message> <command...>: exact status and reason
  local want=$1 text=$2 rc=0 out; shift 2
  out=$("$@" 2>&1) || rc=$?
  [[ $rc == "$want" ]] || { echo "status $rc instead of $want: $out"; return 1; }
  grep -F -m1 -- "$text" <<<"$out" || { echo "wrong reason: $out"; return 1; }
}

changed() { local rc=0; cmp -s "$1" "$2" || rc=$?; ((rc == 1)) || { echo "nothing changed"; exit 1; }; }

# --- approved identity ------------------------------------------------------------
ID=$POLICY/identity.env
identity() { (load_identity "$1" && echo "$CERTIFICATE_IDENTITY for $ID_IMAGE"); }
check C8 "the identity file is valid" identity "$ID"
variant() { sed -E "$1" "$ID" > "$W/id"; changed "$ID" "$W/id"; status 1 "$2" identity "$W/id"; }
check C8 "rejects a missing key" variant '/^REF=/d' "REF is missing"
check C8 "rejects a repeated key" variant 's/^REF=.*/&\n&/' "REF appears twice"
check C8 "rejects an unknown key" variant 's#^REF=.*#&\nSKIP=1#' "unexpected line"
check C8 "rejects a pattern as repository" variant 's#^(REPOSITORY=).*#\1.*/kyrn#' "invalid REPOSITORY"
check C8 "rejects a pattern as ref" variant 's#^(REF=).*#\1refs/heads/*#' "invalid REF"
check C8 "rejects an issuer without TLS" variant 's#^ISSUER=https#ISSUER=http#' "invalid ISSUER"
check C8 "rejects an image with a tag" variant 's#^IMAGE=.*#&:latest#' "invalid IMAGE"
not_code() { sed "s#^REF=.*#REF=refs/heads/\$(touch $W/ran)#" "$ID" > "$W/id"; status 1 "invalid REF" identity "$W/id" && [[ ! -e $W/ran ]]; }
check C8 "the file is data, not code" not_code

# --- verification against real registries --------------------------------------------
ref() { echo "$(image_repo "$1")@$(image_digest "$1")"; }
SIGNED=$(ref "$IMAGE_RUNTIME")
UNSIGNED=$(ref "$IMAGE_BUSYBOX")
as() {  # <issuer> <certificate identity> <image>
  # shellcheck disable=SC2034  # read by trusted
  ID_ISSUER=$1 CERTIFICATE_IDENTITY=$2
  trusted verify "$3" >/dev/null && echo "trusted as $2"
}
load_identity "$ID"; KYRN_ID=$CERTIFICATE_IDENTITY KYRN_ISSUER=$ID_ISSUER
GOOGLE=https://accounts.google.com DISTROLESS=keyless@distroless.iam.gserviceaccount.com
check C8 "control: a foreign image verifies as its own publisher" as "$GOOGLE" "$DISTROLESS" "$SIGNED"
check C8 "the same valid signature is refused as Kyrn" status 3 "not the approved identity" as "$KYRN_ISSUER" "$KYRN_ID" "$SIGNED"
check C8 "the right identity from another issuer is refused" status 3 "not the approved identity" as "$KYRN_ISSUER" "$DISTROLESS" "$SIGNED"
check C8 "an unsigned image is refused as unsigned" status 3 "no signature" as "$KYRN_ISSUER" "$KYRN_ID" "$UNSIGNED"
BUNDLE=$(ref "$IMAGE_SIGNED_BUNDLE") AQUA=https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v0.77.0
check C8 "control: a bundle signature verifies as its own publisher" as "$KYRN_ISSUER" "$AQUA" "$BUNDLE"
check C8 "the same bundle signature is refused as Kyrn" status 3 "not the approved identity" as "$KYRN_ISSUER" "$KYRN_ID" "$BUNDLE"
check C8 "a bundle signature of another issuer is refused" status 3 "not the approved identity" as "$GOOGLE" "$AQUA" "$BUNDLE"
# shellcheck disable=SC2034  # read by trusted
sbom_as() { ID_ISSUER=$KYRN_ISSUER CERTIFICATE_IDENTITY=$1; trusted verify-attestation "$2" --type spdxjson; }
check C6 "a signature is not taken for an SBOM" status 3 "no signature" sbom_as "$AQUA" "$BUNDLE"
check C6 "a foreign attestation is refused as foreign" status 3 "not the approved identity" sbom_as "$KYRN_ID" "$BUNDLE"
check C6 "an image without attestations is refused" status 3 "no signature" sbom_as "$KYRN_ID" "$UNSIGNED"
check C8 "an unreachable registry is an error, not a refusal" status 1 "ERROR" as "$KYRN_ISSUER" "$KYRN_ID" "127.0.0.1:1/x@$(image_digest "$IMAGE_BUSYBOX")"
VERIFY=$KYRN_ROOT/scripts/verify-image.sh
check C7 "a tag is refused" status 3 "needs a digest" "$VERIFY" "$ID_IMAGE:latest"
check C8 "another repository is refused" status 3 "not the approved repository" "$VERIFY" "$UNSIGNED"

# --- reading without a login ----------------------------------------------------------
# The command in docs/supply-chain.md must not use any login. This server asks for one
# and records what it receives.
record_logins() {
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", Listen => 9) or die; $| = 1; print $s->sockport, "\n";
    while (my $c = $s->accept) { my $auth = "none"; my $first = <$c> // "";
      $first =~ /^[A-Z]+ \/.* HTTP/ or next;   # an attempt with TLS
      while (<$c>) { $auth = $1 if /^Authorization: (.*?)\r?$/i; last if /^\r?$/ } print "$auth\n";
      print $c "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"; close $c }' >> "$W/logins" &
  LISTENER=$!
}
record_logins
LISTEN_PORT=$(eventually 5 grep -m1 . "$W/logins")
mkdir -p "$W/run/containers"; LOGIN=$(printf 'nobody:not-a-password' | base64)
printf '{"auths":{"127.0.0.1:%s":{"auth":"%s"}}}\n' "$LISTEN_PORT" "$LOGIN" > "$W/run/containers/auth.json"
sed -E "s#^(IMAGE=).*#\1127.0.0.1:$LISTEN_PORT/x#" "$ID" > "$W/listener.env"
# anonymous <command>: run it for a user who has only a login of Podman, and print what
# was sent.
anonymous() {
  : > "$W/logins"
  (cd "$KYRN_ROOT" && env -u DOCKER_CONFIG -u REGISTRY_AUTH_FILE HOME="$W/run" XDG_RUNTIME_DIR="$W/run" bash -c "$1") >/dev/null 2>&1 || true
  sort -u "$W/logins"
}
TARGET="127.0.0.1:$LISTEN_PORT/x@$(image_digest "$IMAGE_BUSYBOX") $W/listener.env"
DOCUMENTED=$(sed -n 's/^ *\((export DOCKER_CONFIG=.*\)$/\1/p' "$KYRN_ROOT/docs/supply-chain.md")
no_login() { [[ $DOCUMENTED == *"<IMAGE>@sha256:<digest>"* ]] || { echo "the command was not found"; return 1; }; yields none anonymous "${DOCUMENTED/<IMAGE>@sha256:<digest>/$TARGET}"; }
sends_login() {
  local sent; sent=$(anonymous "DOCKER_CONFIG=\$(mktemp -d) scripts/verify-image.sh $TARGET")
  grep -F -x -q "Basic $LOGIN" <<<"$sent" && echo "the login was sent"
}
check C11 "control: without the empty config.json a login of Podman is sent" sends_login
check C11 "the documented check of a public package sends no login" no_login
kill "$LISTENER"; LISTENER=''

# --- exceptions ---------------------------------------------------------------------
# exceptions_ok <file>: the rules stated at the top of the file.
exceptions_ok() {
  local c now end; c=$(mktemp -d "$W/x.XXXX"); mkdir "$c/templates"
  cp "$1" "$c/in.yaml" || { echo "cannot read $1"; return 1; }
  now=$(date -u +%F) || return 1; end=$(date -u -d '+90 days' +%F) || return 1
  printf 'apiVersion: v2\nname: x\nversion: 0.0.0\n' > "$c/Chart.yaml"
  printf 'kind: ConfigMap\napiVersion: v1\nmetadata: {name: x}\ndata:\n  json: {{ .Files.Get "in.yaml" | fromYaml | toJson | quote }}\n' > "$c/templates/x.yaml"
  helm_template x "$c" | sed -n 's/^  json: //p' | jq -er --arg now "$now" --arg end "$end" 'fromjson
    | if .Error or keys!=["vulnerabilities"] or (.vulnerabilities|type)!="array" then error("only a list of vulnerabilities is accepted") else . end
    | .vulnerabilities[] |= (if (keys-["expired_at","id","purls","statement"])!=[] then error("unknown key in \(.id)")
      elif (.id//""|test("^(CVE-[0-9]{4}-[0-9]{4,}|GHSA(-[0-9a-z]{4}){3})$")|not) then error("invalid id")
      elif (.purls//[]|length)==0 or any(.purls[];test("^pkg:[a-z]+/.+@.+")|not) then error("\(.id): exact packages are missing")
      elif (.statement//""|length)<20 then error("\(.id): no reason")
      elif (.expired_at//""|tostring|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}")|not) then error("\(.id): no expiry")
      elif (.expired_at|tostring|.[0:10])<$now then error("\(.id): expired")
      elif (.expired_at|tostring|.[0:10])>$end then error("\(.id): more than 90 days") else . end)
    | "\(.vulnerabilities|length) accepted"'
}
check C5 "the exceptions of this repository are valid" exceptions_ok "$POLICY/exceptions.yaml"
entry() {  # <id> <purls> <statement> <expiry>
  printf 'vulnerabilities:\n  - id: %s\n    purls: %s\n    statement: "%s"\n    expired_at: %s\n' "$@" > "$W/e.yaml"
}
SOON=$(date -u -d '+30 days' +%F)
PAST=$(date -u -d yesterday +%F)
LATE=$(date -u -d '+91 days' +%F)
WHY="the affected function is not called" PURL='["pkg:golang/golang.org/x/text@v0.3.0"]'
rejected() { status 5 "$1" exceptions_ok "$W/e.yaml"; }
entry CVE-2022-32149 "$PURL" "$WHY" "$SOON"; check C5 "control: a complete exception is accepted" exceptions_ok "$W/e.yaml"
entry CVE-2022-32149 "$PURL" "$WHY" "$PAST"; check C5 "rejects an expired exception" rejected "expired"
entry CVE-2022-32149 "$PURL" "$WHY" "$LATE"; check C5 "rejects an exception of more than 90 days" rejected "more than 90 days"
entry CVE-2022-32149 "$PURL" "later" "$SOON"; check C5 "rejects an exception without a reason" rejected "no reason"
entry CVE-2022-32149 "[]" "$WHY" "$SOON"; check C5 "rejects an exception for every package" rejected "exact packages are missing"
entry "CVE-*" "$PURL" "$WHY" "$SOON"; check C5 "rejects a pattern as identifier" rejected "invalid id"
check C5 "a missing exceptions file is an error" status 1 "cannot read" exceptions_ok "$W/none.yaml"

# --- where publishing may run -----------------------------------------------------------
in_run() {  # <repository> <workflow ref> <event>
  env GITHUB_ACTIONS=true GITHUB_REPOSITORY="$1" GITHUB_WORKFLOW_REF="$2" GITHUB_EVENT_NAME="$3" "$KYRN_ROOT/scripts/publish-image.sh" "$W/none"
}
R=$ID_REPOSITORY F=$ID_REPOSITORY/$ID_WORKFLOW
check C2 "does not publish outside a workflow" status 1 "published only by the workflow" env -u GITHUB_ACTIONS "$KYRN_ROOT/scripts/publish-image.sh" "$W/none"
check C9 "a fork with the original identity stops before the registry" status 1 "A fork must set its own identity" in_run "someone/kyrn" "someone/kyrn/$ID_WORKFLOW@$ID_REF" push
check C2 "does not publish from another branch" status 1 "is not a push to" in_run "$R" "$F@refs/heads/feature" push
check C2 "does not publish from another workflow" status 1 "is not a push to" in_run "$R" "$R/.github/workflows/ci.yaml@$ID_REF" push
check C2 "does not publish for a pull request" status 1 "is not a push to" in_run "$R" "$F@$ID_REF" pull_request
check C2 "control: the approved run passes this gate" status 1 "EXPECTED_DIGEST" in_run "$R" "$F@$ID_REF" push
fork_run() {
  mkdir "$W/fork"; (cd "$KYRN_ROOT" && cp -R scripts bootstrap policies versions.env "$W/fork/"); ln -s "$KYRN_CACHE" "$W/fork/.cache"
  sed -i -E 's#^(REPOSITORY=).*#\1Someone/kyrn#; s#^(IMAGE=).*#\1ghcr.io/someone/kyrn-reference#' "$W/fork/policies/supply-chain/identity.env"
  status 1 "EXPECTED_DIGEST" env GITHUB_ACTIONS=true GITHUB_REPOSITORY=Someone/kyrn GITHUB_WORKFLOW_REF="Someone/kyrn/$ID_WORKFLOW@$ID_REF" GITHUB_EVENT_NAME=push "$W/fork/scripts/publish-image.sh" "$W/none"
}
check C9 "a fork with its own identity passes the gate that stopped it" fork_run
fork() {
  sed -E 's#^(REPOSITORY=).*#\1Someone/kyrn#; s#^(IMAGE=).*#\1ghcr.io/someone/kyrn-reference#' "$ID" > "$W/fork.env"
  identity "$W/fork.env" >/dev/null && status 3 "not the approved repository" "$VERIFY" "$ID_IMAGE@$(image_digest "$IMAGE_BUSYBOX")" "$W/fork.env"
}
check C9 "a fork can name itself, and then refuses the images of the original" fork

# --- order and recovery of publishing ------------------------------------------------------
PORT=$((20000 + RANDOM % 9000)); "$REAL_BIN/crane" registry serve --address "127.0.0.1:$PORT" > "$W/registry.log" 2>&1 & REGISTRY=$!
eventually 10 curl -fsS "http://127.0.0.1:$PORT/v2/" >/dev/null
mkdir -p "$W/bin" "$W/signed" "$W/attested" "$W/dist"; ln -s "$REAL_BIN/crane" "$W/bin/crane"; KYRN_BIN=$W/bin
# The simulation keeps signatures in files, answers with the statuses of cosign and
# fails at the step named in $W/fail. It records whether the tag existed when signing.
cat > "$W/bin/cosign" <<'FAKE'
#!/usr/bin/env bash
W=$(dirname "$(dirname "$0")"); what=$1; shift
for a in "$@"; do case $a in *@sha256:*) d=${a##*:} ;; esac; done
echo "$what $d" >> "$W/calls"
[[ $(cat "$W/fail" 2>/dev/null) != "$what" ]] || { echo "Error: simulated" >&2; exit 1; }
case $what in
  sign) : > "$W/signed/$d" ;;
  attest) : > "$W/attested/$d" ;;
  verify) [[ -e $W/signed/$d ]] || { echo "Error: no signatures found" >&2; exit 10; } ;;
  verify-attestation) [[ -e $W/attested/$d ]] || { echo "Error: none of the attestations matched the predicate type: spdxjson, found: x" >&2; exit 1; }
    [[ ! -e $W/other-subject ]] || d=$(printf 'c%.0s' {1..64})
    printf '{"payload":"%s"}\n' "$(printf '{"predicateType":"https://spdx.dev/Document","subject":[{"digest":{"sha256":"%s"}}]}' "$d" | base64 -w0)" ;;
esac
FAKE
chmod +x "$W/bin/cosign"
sed -E "s#^(IMAGE=).*#\1127.0.0.1:$PORT/kyrn-reference#" "$ID" > "$W/local.env"; load_identity "$W/local.env"
BUILD=$(printf 'a%.0s' {1..40}) T=src-$(printf 'a%.0s' {1..40})
candidate() {  # <content> [source identity]: another small image and its expected values
  printf '%s' "$1" > "$W/file"; tar -C "$W" --mtime=@0 -cf "$W/layer.tar" file; rm -f "$W/dist/image.tar"
  local base=127.0.0.1:$PORT/base:1
  "$REAL_BIN/crane" append --oci-empty-base -f "$W/layer.tar" -t "$base" >/dev/null 2>&1
  "$REAL_BIN/crane" mutate "$base" --label "kyrn.local/build-id=${2:-$BUILD}" -t "$base" -o "$W/dist/image.tar" >/dev/null 2>&1
  echo '{}' > "$W/dist/sbom.spdx.json"
  DIGEST=$("$REAL_BIN/crane" digest --tarball "$W/dist/image.tar")
  SUM=$(sha256sum < "$W/dist/image.tar" | cut -d' ' -f1)
  SBOM=$(sha256sum < "$W/dist/sbom.spdx.json" | cut -d' ' -f1)
}
tagged() { tag_digest "$ID_IMAGE:$T"; }
publish() { : > "$W/calls"; publish_image "$W/dist" "$DIGEST" "$SUM" "$SBOM" "$T"; echo "$OUTCOME $PUBLISHED"; }
steps() { cut -d' ' -f1 "$W/calls" | paste -sd' '; }
not_signed() {  # <digest>: grep must have read the calls and found none
  local rc=0; grep -E "^(sign|attest) ${1#*:}" "$W/calls" || rc=$?
  ((rc == 1)) || { echo "signed, or the calls cannot be read: status $rc"; return 1; }
}
fails_at() {  # <step> <message>: publishing stops and leaves no trusted name
  echo "$1" > "$W/fail"; local rc=0; status 1 "$2" publish || rc=1; rm -f "$W/fail"
  ((rc == 0)) || return 1
  yields "${3:-}" tagged
}
candidate one; FIRST=$DIGEST
wrong() { local SUM=$SUM SBOM=$SBOM DIGEST=$DIGEST; printf -v "$1" '%s' "$2"; status 1 "$3" publish; yields "" steps; }
check C7 "a changed archive is refused before the registry" wrong SUM "$(printf 'b%.0s' {1..64})" "image.tar is not the file"
check C6 "a changed SBOM is refused before the registry" wrong SBOM "$(printf 'b%.0s' {1..64})" "sbom.spdx.json is not the file"
check C7 "another digest is refused before the registry" wrong DIGEST "sha256:$(printf 'b%.0s' {1..64})" "does not have the expected digest"
one_byte() { cp "$W/dist/image.tar" "$W/keep"; printf x | dd of="$W/dist/image.tar" bs=1 seek=600 conv=notrunc status=none; local rc=0; status 1 "image.tar is not the file" publish || rc=1; mv "$W/keep" "$W/dist/image.tar"; return "$rc"; }
check C7 "one changed byte in the archive is refused" one_byte
check C7 "a failure while signing leaves no tag" fails_at sign "signing failed"
check C7 "a failure while attesting leaves no tag" fails_at attest "the attestation failed"
check C7 "a failure while verifying leaves no tag" fails_at verify "does not verify"
other_sources() { local DIGEST SUM SBOM; candidate zero "$(printf 'd%.0s' {1..40})"; status 1 "does not name these sources" publish; yields "" steps; }
check C7 "an image of other sources is not signed" other_sources
candidate one
other_subject() { touch "$W/other-subject"; local rc=0; status 1 "no SBOM for this digest" publish || rc=1; rm "$W/other-subject"; ((rc == 0)) || return 1; yields "" tagged; }
check C6 "an SBOM of another digest does not count" other_subject
published() { yields "published $FIRST" publish; yields "sign attest verify verify-attestation" steps; yields "$FIRST" tagged; }
check C7 "a repeated run completes, and tags last" published
again() { yields "already-published $FIRST" publish; yields "verify verify-attestation" steps; }
check C7 "published sources are not signed again" again
candidate two; SECOND=$DIGEST
other_build() { yields "already-published $FIRST" publish; yields "$FIRST" tagged; }
check C7 "another build of published sources is not signed" other_build
rm "$W/attested/${FIRST#*:}"
check C7 "a signature without SBOM does not count; a failed repair keeps the tag" fails_at sign "signing failed" "$FIRST"
foreign() {
  yields "published $SECOND" publish; yields "$SECOND" tagged; not_signed "$FIRST"; echo "only the digest of this run was signed"
}
check C7 "an untrusted tag is replaced, never signed" foreign
moved() {
  local old=$SECOND; T=src-$(printf 'e%.0s' {1..40}); "$REAL_BIN/crane" tag "$ID_IMAGE@$old" "$T"; candidate three "$(printf 'e%.0s' {1..40})"
  yields "published $DIGEST" publish; yields "$DIGEST" tagged; not_signed "$old"; echo "a tag moved to an older signed image is repaired"
}
check C7 "a trusted image of other sources does not count as published" moved
asked() { local KYRN_BIN=$W/$1; tag_digest "$ID_IMAGE:$T"; }
denied() { status 0 "no readable package" asked denied && status 1 "cannot be read" asked refused; }
mkdir "$W/denied" "$W/refused"
printf '#!/bin/sh\necho "Error: GET https://ghcr.io/token: DENIED: requested access to the resource is denied" >&2; exit 1\n' > "$W/denied/crane"
printf '#!/bin/sh\necho "Error: GET https://ghcr.io/token: UNAUTHORIZED: authentication required" >&2; exit 1\n' > "$W/refused/crane"; chmod +x "$W/denied/crane" "$W/refused/crane"
check C7 "the answer of GHCR for a new package is not a failure" denied
outage() { kill "$REGISTRY"; wait "$REGISTRY" 2>/dev/null || true; status 1 "cannot tell whether" publish; yields "" steps; }
candidate two
check C7 "an unreachable registry is not an unpublished image" outage
# The helpers above must not take a failed observation for an empty one.
blind() {
  refuses "the registry cannot be read" yields "" tagged
  mv "$W/calls" "$W/calls.away"; refuses "No such file" yields "" steps; refuses "cannot be read: status 2" not_signed "$FIRST"; mv "$W/calls.away" "$W/calls"
}
check C7 "control: an unreadable tag or record is not an empty one" blind
