# Supply chain: checks, publishing and verification

## What runs where

| Workflow | Trigger | Rights | Work |
|---|---|---|---|
| `ci.yaml` | pull request | read the repository | all test groups, build and scan of the image, proof that the run can neither publish nor sign |
| `publish.yaml` | push to `main` | only the job `publish`: write packages, request an identity token | the same tests, then build, scan, publish, sign, attest, verify |
| `checks.yaml` | called by both | read the repository | the test groups |

`ci.yaml` is also the only workflow that a pull request from a fork would start. `pull_request_target` is not used. No pull request from a fork has been received so far, so what GitHub does with one was not observed here. Two things are known, and they differ in kind: `ci.yaml` asks only for read access, which the tests check in the file and in every run of it, and the settings of this repository require approval before workflows of any external contributor run. That setting was read through the API of GitHub on 2026-12-28. It is not part of the sources, a fork does not inherit it, and no real case has shown its effect.

Actions are pinned by commit, tools by checksum in [versions.env](../versions.env). `tests/workflows.sh` checks these rules, and altered copies prove that a violation is found. Every step of the jobs in its order, with the commit and inputs of each action, and the outputs and test matrix must also match [workflows.contract.yaml](../tests/workflows.contract.yaml) literally, so a change to them has to be made in both places. Containers and services are refused in every job.

## From source to signed digest

1. The job `build`, without write access, builds the image once, scans that archive and writes the SBOM (SPDX, by Trivy).
2. The digest and the checksums of archive and SBOM travel as job outputs, separately from the files. The job `publish` compares them. It builds nothing and runs no tests.
3. The image is pushed by digest, signed with [Cosign](https://docs.sigstore.dev/) without a stored key, and the SBOM is attached as a signed attestation.
4. Signature and attestation are verified. Only then the tag `src-<fingerprint>` is set, so the workflow never gives this tag to an unverified image, even if a run stops in the middle.
5. A separate job verifies the digest again and shows that another issuer, repository, workflow or ref is refused.

If the tag names an image that verifies and was built from the same sources, nothing is signed again. Every signature and attestation adds a permanent public record to the transparency log of Sigstore. It contains repository, workflow, ref, commit and run, but no e-mail address. While several pushes wait, GitHub keeps only the newest waiting run, so an intermediate commit may have no image.

## Verifying an image

```bash
scripts/verify-image.sh ghcr.io/cauafsantosdev/kyrn-reference@sha256:<digest>
```

No login is needed for a public package. The status is 0 if the image is trusted, 3 if it is refused, and anything else if the check itself failed, for example because the registry is unreachable. A tag is refused, because it can change. There is no option to skip a part.

The approved identity is in [identity.env](../policies/supply-chain/identity.env): exact issuer, repository, workflow and ref, without patterns. Instances under [GitOps](gitops.md#admission) run the published image and check the same identity at admission. `make deploy` builds its own image, and nothing checks a signature there.

## Severity policy

| Finding | Effect |
|---|---|
| HIGH or CRITICAL with a fix | The run fails, unless a valid exception accepts it |
| HIGH or CRITICAL without a fix, and all lower ones | Reported in `report.json` and the summary |
| Scan failed, database older than 48 hours, or base system or programs not recognized | The run fails as an error, not as a verdict |

An exception in [exceptions.yaml](../policies/supply-chain/exceptions.yaml) needs one identifier, the exact packages, a reason and an expiry at most 90 days ahead. An expired entry fails the tests until it is removed.

Images are scanned when they are published, not afterwards. Findings that become known later appear with the next push. Third-party images of the platform are pinned but not scanned.

## Using a fork

1. Change `REPOSITORY` and `IMAGE` in `identity.env` to your names. `IMAGE` must be in lower case.
2. Enable Actions in the fork and push to `main`.
3. Check who can read the package. Do not assume it: GitHub documents a new package as private, but the package of this repository was public from its first publication, without any change of settings. The check needs no login and must not use one that you have:

   ```bash
   (export DOCKER_CONFIG=$(mktemp -d); echo '{}' > "$DOCKER_CONFIG/config.json"; scripts/verify-image.sh <IMAGE>@sha256:<digest>)
   ```

   The empty `config.json` matters: without that file, the tools fall back to a login of Podman.

   Status 0 means that everybody can read and verify the image. An error that says `DENIED` or `UNAUTHORIZED` means that the package is not public. If the answer is not what you want, change the visibility in the settings of the package. GitHub does not allow making a public package private again.

4. To run your image under [GitOps](gitops.md), put your repository and digest into [clusters/reference-image.yaml](../clusters/reference-image.yaml). `make gitops` then follows the repository in `identity.env`, and admission accepts only your signature.

Until step 1 is done, `publish` stops before it contacts the registry. After it, the fork trusts only its own images. The tests cover this with changed identity files: publishing stops or continues, and admission with the identity of another publisher accepts its image and denies the one of Kyrn. It has not been tried with a real fork, neither publishing from one nor a pull request that comes from one.

## Limits

- The repository has one maintainer. Changes to `main` need a pull request with passing checks, but nobody else can approve them. The review of an exception is the maintainer's merge together with the recorded reason and expiry.
- A pull request can change the tests and workflows that check it. One line in `tests/run.sh` is enough to make every group pass, and no rule notices that. Read changes in `.github/`, `policies/`, `scripts/` and `tests/` before merging.
- Anyone who can push a branch to this repository can add a workflow with write access, publish a package or move a tag. Such an image has another identity and is refused. This is why only the digest and the exact identity count, never a tag.
- The build is not proven to be reproducible. Two builds of the same sources can have different digests.
- A signature says who built an image and from which commit. It does not say that the image is free of defects.

## Running the tests locally

```bash
tests/run.sh workflows supply    # part of make test
make test-image                  # builds and scans, needs Docker and Go
```

The first run downloads the vulnerability database, about 2 GB on disk, to `.cache/trivy`.
