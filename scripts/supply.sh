#!/usr/bin/env bash
# Trust in published images: the approved identity, verification and publishing.
# Sourced by verify-image.sh, publish-image.sh and the tests.
# shellcheck disable=SC2154

REFUSED=3   # the answer is clear and negative; every other nonzero status is an error
DIGEST_RE='sha256:[0-9a-f]{64}'
IDENTITY_KEYS=(ISSUER REPOSITORY WORKFLOW REF IMAGE)

refuse() { log "REFUSED $*"; return "$REFUSED"; }

# load_identity <file>: every key exactly once, nothing else, no patterns.
load_identity() {
  local file=$1 line key value seen=' '
  [[ -f $file ]] || die "no identity file: $file"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -n $line && $line != \#* ]] || continue
    key=${line%%=*} value=${line#*=}
    [[ " ${IDENTITY_KEYS[*]} " == *" $key "* && $line == *=* ]] || die "unexpected line in $file: ${key:0:40}"
    [[ $seen != *" $key "* ]] || die "$key appears twice in $file"
    seen+="$key "
    printf -v "ID_$key" '%s' "$value"
  done < "$file"
  for key in "${IDENTITY_KEYS[@]}"; do [[ $seen == *" $key "* ]] || die "$key is missing in $file"; done
  [[ $ID_ISSUER =~ ^https://[a-z0-9.-]+(/[A-Za-z0-9._/-]*)?$ ]] || die "invalid ISSUER"
  [[ $ID_REPOSITORY =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "invalid REPOSITORY"
  [[ $ID_WORKFLOW =~ ^\.github/workflows/[a-z0-9-]+\.yaml$ ]] || die "invalid WORKFLOW"
  [[ $ID_REF =~ ^refs/(heads|tags)/[A-Za-z0-9._/-]+$ ]] || die "invalid REF"
  [[ $ID_IMAGE =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$ ]] || die "invalid IMAGE (lower case, no tag)"
  CERTIFICATE_IDENTITY=https://github.com/$ID_REPOSITORY/$ID_WORKFLOW@$ID_REF
}

cosign() { TUF_ROOT=$KYRN_CACHE/sigstore timeout 120 "$KYRN_BIN/cosign" "$@"; }

# trusted <verify|verify-attestation> <image> [option...]: prints the verified
# records. cosign reports a missing signature with 10 and a foreign one with 12.
trusted() {
  local what=$1 ref=$2 out err rc=0; shift 2
  err=$(mktemp)
  out=$(cosign "$what" "$ref" --certificate-identity "$CERTIFICATE_IDENTITY" --certificate-oidc-issuer "$ID_ISSUER" "$@" 2> "$err") || rc=$?
  local message; message=$(grep -m1 '^Error: ' "$err" || tail -1 "$err"); rm -f "$err"
  case $rc in
    0) printf '%s\n' "$out" ;;
    10) refuse "$what: no signature: $message" ;;
    12) refuse "$what: not the approved identity: $message" ;;
    *) log "ERROR $what failed with status $rc: $message"; return 1 ;;
  esac
}

# verify_image <image@digest>: signature and SBOM attestation of the approved
# identity. There is deliberately no option to relax or skip a part.
verify_image() {
  local ref=$1 digest sbom
  [[ $ref =~ ^(.+)@($DIGEST_RE)$ ]] || { refuse "an image needs a digest, a tag can change: $ref"; return; }
  digest=${BASH_REMATCH[2]}
  [[ ${BASH_REMATCH[1]} == "$ID_IMAGE" ]] || { refuse "not the approved repository $ID_IMAGE: ${BASH_REMATCH[1]}"; return; }
  # An unreachable registry or a missing image must not look like a missing signature.
  [[ $(timeout 60 "$KYRN_BIN/crane" digest "$ref") == "$digest" ]] || { log "ERROR the registry does not return $ref"; return 1; }
  trusted verify "$ref" >/dev/null || return
  sbom=$(trusted verify-attestation "$ref" --type spdxjson) || return
  jq -ers --arg d "${digest#sha256:}" '[.[]|.payload|@base64d|fromjson|select(.predicateType=="https://spdx.dev/Document" and any(.subject[];.digest.sha256==$d))]
    |if length>0 then "ok" else error("no SBOM for this digest") end' <<<"$sbom" >/dev/null || { log "ERROR the attestation could not be read"; return 1; }
  log "ok    $ref"
  log "ok    signed by $CERTIFICATE_IDENTITY, SBOM attested"
}

# tag_digest <image:tag>: prints the digest, or nothing if the tag does not exist.
tag_digest() {
  local out rc=0
  out=$(timeout 60 "$KYRN_BIN/crane" digest "$1" 2>&1) || rc=$?
  if ((rc == 0)); then printf '%s\n' "$out"; return 0; fi
  [[ $out == *MANIFEST_UNKNOWN* || $out == *NAME_UNKNOWN* || $out == *"404 Not Found"* ]] || { log "ERROR the registry cannot be read: $(tail -1 <<<"$out")"; return 1; }
}

sum_is() {
  if ! [[ $2 =~ ^[0-9a-f]{64}$ ]] || ! sha256sum -c --status <<<"$2  $1"; then die "$(basename "$1") is not the file that was built and scanned"; fi
}

# publish_image <directory> <digest> <sha256 of image.tar> <of sbom.spdx.json> <source tag>
# The tag comes last: it only ever names an image that is signed, attested and
# verified. A digest is signed only if this run built it.
publish_image() {
  local dir=$1 digest=$2 tag=$5 ref known rc=0
  [[ $digest =~ ^$DIGEST_RE$ && $tag =~ ^src-[0-9a-f]{40}$ ]] || die "invalid digest or tag"
  sum_is "$dir/image.tar" "$3"; sum_is "$dir/sbom.spdx.json" "$4"
  [[ $("$KYRN_BIN/crane" digest --tarball "$dir/image.tar") == "$digest" ]] || die "the archive does not have the expected digest"
  known=$(tag_digest "$ID_IMAGE:$tag") || die "cannot tell whether $tag exists"
  if [[ -n $known ]]; then
    verify_image "$ID_IMAGE@$known" || rc=$?
    case $rc in
      0) PUBLISHED=$known OUTCOME=already-published; log "ok    these sources are already published; nothing was signed"; return 0 ;;
      "$REFUSED") log "$tag names an image that is not trusted; it will not be signed, the tag will move" ;;
      *) die "the published image could not be checked" ;;
    esac
  fi
  ref=$ID_IMAGE@$digest
  "$KYRN_BIN/crane" push "$dir/image.tar" "$ref" >/dev/null
  [[ $("$KYRN_BIN/crane" digest "$ref") == "$digest" ]] || die "the registry returned another digest"
  cosign sign --yes "$ref" >/dev/null || die "signing failed"
  cosign attest --yes --type spdxjson --predicate "$dir/sbom.spdx.json" "$ref" >/dev/null || die "the attestation failed"
  verify_image "$ref" || die "the published image does not verify"
  "$KYRN_BIN/crane" tag "$ref" "$tag"
  [[ $(tag_digest "$ID_IMAGE:$tag") == "$digest" ]] || die "the tag does not name the published image"
  # shellcheck disable=SC2034  # read by publish-image.sh
  PUBLISHED=$digest OUTCOME=published
}
