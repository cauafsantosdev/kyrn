#!/usr/bin/env bash
# Publish the candidate of this workflow run. Runs only in the approved workflow
# of the approved repository and ref; everywhere else it stops before the registry.
# Usage: scripts/publish-image.sh <directory>, with EXPECTED_DIGEST, IMAGE_SHA256,
# SBOM_SHA256 and SOURCE_TAG from the build job and a registry login.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=scripts/supply.sh
source "$KYRN_ROOT/scripts/supply.sh"
(($# == 1)) || die "usage: scripts/publish-image.sh <directory>"
load_identity "$KYRN_ROOT/policies/supply-chain/identity.env"
[[ ${GITHUB_ACTIONS:-} == true ]] || die "images are published only by the workflow $ID_WORKFLOW"
[[ ${GITHUB_REPOSITORY:-} == "$ID_REPOSITORY" ]] ||
  die "policies/supply-chain/identity.env names $ID_REPOSITORY, but this is ${GITHUB_REPOSITORY:-unknown}. A fork must set its own identity first."
[[ ${GITHUB_EVENT_NAME:-} == push && ${GITHUB_WORKFLOW_REF:-} == "$ID_REPOSITORY/$ID_WORKFLOW@$ID_REF" ]] ||
  die "this run is not a push to $ID_REF in $ID_WORKFLOW"
"$KYRN_ROOT/bootstrap/tools.sh" --publish
publish_image "$1" "${EXPECTED_DIGEST:?}" "${IMAGE_SHA256:?}" "${SBOM_SHA256:?}" "${SOURCE_TAG:?}"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then printf 'digest=%s\noutcome=%s\n' "$PUBLISHED" "$OUTCOME" >> "$GITHUB_OUTPUT"; fi
# shellcheck disable=SC2016  # Markdown, not a command
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then printf '### %s\n\n`%s@%s`\n\nIdentity: `%s`\n' "$OUTCOME" "$ID_IMAGE" "$PUBLISHED" "$CERTIFICATE_IDENTITY" >> "$GITHUB_STEP_SUMMARY"; fi
