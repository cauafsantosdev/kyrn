# kyrn

A local Kubernetes platform that can be built, checked, broken, repaired and removed with a few commands. It runs entirely on one Linux machine. Its commands change and remove only what Kyrn created, but creating an instance puts load on the disk that [other clusters can notice](results/README.md#effect-on-other-clusters).

This repository is under development. There is no tagged release yet. It currently contains:

- **Foundation**: a [kind](https://kind.sigs.k8s.io) cluster with Calico, local persistent storage and a Metrics API with verified certificates.
- **Workload**: Envoy Gateway, a Go API and worker, PostgreSQL, and default-deny network isolation. A reusable Helm chart describes further HTTP services through values alone. A second service has been rendered and validated against the API server, but not run.

- **Supply chain**: every pull request is tested and scanned with read-only rights. A push to `main` publishes the scanned image to GHCR by digest, signed without a stored key and with an SBOM. See [supply chain](docs/supply-chain.md).
- **GitOps**: Argo CD takes over an instance and runs the published image. Admission control accepts only images with the expected signature, and the database passwords are stored as Sealed Secrets. See [GitOps](docs/gitops.md).

GitOps is a separate step. Without it, an instance runs a local build and checks no signatures. Dashboards, progressive delivery and backups are not implemented.

## Requirements

| | |
|---|---|
| Host | Linux amd64, cgroup v2, Docker usable by your account |
| Commands | bash 5+, make, docker with buildx, curl, jq, openssl 3.2+, tar, awk, sed, flock, ip, ss, realpath, sha256sum |
| Free memory | 8 GiB for `lite`, 12 GiB for `full` |
| Docker | Version 28 or later is recommended, because older versions can expose ports published on `127.0.0.1` to hosts on the same network. The daemon must run on this machine and be reached through a local socket. |
| Free disk | 30 GiB on the filesystems of Docker and of this directory |
| For the tests | Go 1.27+ with cgo and a C compiler (race detector), `pgrep` and `setsid` |

`kubectl`, `kind`, `helm` and the other tools are downloaded into `.cache/` at pinned versions and verified by checksum. Nothing is installed system-wide.

## Quick start

```bash
make doctor     # read-only checks of host, ports, address ranges and names
make up         # cluster foundation, about 2 minutes
make deploy     # gateway and reference workload, about 1.5 minutes
make verify     # test the running instance
```

To run the published image under Argo CD, use `make gitops` instead of `make deploy`, or after it. It needs access to GitHub and to the registries.

Submit a job through the gateway:

```bash
API=http://api.kyrn.localhost:18080
ID=$(curl -fsS "$API/v1/jobs" \
  -H 'Content-Type: application/json' -H 'Idempotency-Key: demo-1' \
  -d '{"observations": [4, -7, 10]}' | jq -r .id)
sleep 1   # a worker computes the result; until then the answer is 409 not_ready
curl -fsS "$API/v1/jobs/$ID/result"
# {"job_id":"…","count":3,"min":-7,"max":10,"sum":7,…}
```

Inspect and remove:

```bash
make status                   # nodes, Pods and claims
scripts/kubectl.sh get pods -A    # any kubectl command, after an identity check
make down CONFIRM=dev         # CONFIRM is required because the database holds data
```

## Commands

| Command | Effect |
|---|---|
| `make doctor` | Reports every host problem at once. Changes nothing. |
| `make up` | Creates an instance or reconciles an existing one. Safe to repeat. |
| `make deploy` | Builds the local image and installs the workload. Safe to repeat. |
| `make gitops` | Hands the instance to Argo CD, with or without a previous `make deploy`. Safe to repeat. See [GitOps](docs/gitops.md). |
| `make rekey` | Replaces the key of the Sealed Secrets. |
| `make verify` | Runs non-disruptive tests in parallel and records evidence. |
| `make resilience` | Interrupts the database, API and worker on purpose, and tests slow, failing and repeated releases. It changes and restores the schema and the local credentials, so use it on disposable instances. Takes about 9 minutes, and up to 20 if it is repeated on the same Git revision. |
| `make repeat` | Repeats the setup and proves that nothing changed. Injects and removes drift, so use it on disposable instances. |
| `make recover-credentials` | Restores lost local database passwords from the cluster. See [operations](docs/operations.md#lost-database-credentials). |
| `make diff` | Shows drift between the cluster and the desired state. `scripts/diff.sh` exits with 0 for no drift, 1 for drift and 2 if the comparison failed. |
| `make test` | Lint, schema, chart, workflow, supply-chain, GitOps, safety and application tests without a cluster. |
| `make test-image` | Builds and scans the reference image and proves that a vulnerable one is refused. |
| `make status`, `make down` | Show or remove one instance. |

Settings: `INSTANCE` (default `dev`), `PROFILE` (`full`: two workers, default; `lite`: one worker), `HTTP_PORT` (default `18080`), `POD_CIDR`, `SERVICE_CIDR`. Profile, port and ranges are fixed at creation. Instances with different names and ports can run side by side, but creating one can briefly disturb the others through the shared disk ([measurements](results/README.md#effect-on-other-clusters)).

## Safety

- Your kubeconfig and current context are never used or changed. Some tests and experiments compute a checksum of `~/.kube/config` to check that it did not change. Each instance has its own kubeconfig and kubectl cache in `~/.local/state/kyrn`, readable only by your account.
- Every change first proves ownership, while holding a lock on the instance: a random instance ID in private state must match the Docker network, the recorded node containers, the API endpoint with its certificate authority, and a marker inside the cluster. A matching name is not enough. Kyrn refuses to adopt or remove anything else.
- The API server and the gateway are published on `127.0.0.1` only. The job API has no authentication, see the Docker version above.
- Removal lists the claims that would be destroyed and requires `CONFIRM=<instance>`. The recovery copy of the sealing key stays in `~/.local/state/kyrn/recovery`.

## Documentation

- [Architecture and decisions](docs/architecture.md)
- [Operations and troubleshooting](docs/operations.md)
- [GitOps: Argo CD, admission and sealed secrets](docs/gitops.md)
- [Deploying another HTTP service](docs/http-service.md)
- [Security model and limits](docs/security.md)
- [Supply chain: checks, publishing and verification](docs/supply-chain.md)
- [Measured results](results/README.md)

Versions, checksums and digests live in one file: [versions.env](versions.env).

## License

Kyrn is licensed under the [Apache License 2.0](LICENSE). The tools, charts, manifests and images that it downloads keep their own licenses.
