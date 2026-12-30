# Security model and limits

Kyrn is a local development and learning platform for one trusted operator. It is not hardened for shared or remote use.

## Enforced and tested

- **Network**: `kyrn-app` and `kyrn-data` deny all traffic by default in both directions. Allowed flows are DNS, gateway to API, API and worker to PostgreSQL, and migration to PostgreSQL. Tests open connections from the real network namespace of each Pod and distinguish a dropped packet from a refused one. For the short-lived migration a substitute Pod with the label that the policies select is tested.
- **Pods**: application, database and gateway namespaces enforce the `restricted` Pod Security level.
- **Processes and Kubernetes identity**, read from the running processes:

  | Process | Non-root, no capabilities, no-new-privs, seccomp | Root filesystem | Kubernetes API token |
  |---|---|---|---|
  | API, worker, PostgreSQL | yes | read-only | none |
  | Migration Job (declared in its manifest, only the identity is tested) | yes | read-only | none |
  | Envoy, the data plane | yes | writable | none |
  | Envoy Gateway, the controller | yes | read-only | yes, it configures Envoy from cluster objects |

  API, worker, PostgreSQL and migration have separate service accounts without permissions. Controllers in `kube-system` and `kyrn-storage` (Calico, metrics-server, Local Path Provisioner) hold tokens because they use the Kubernetes API. They are outside this table and are not checked process by process.
- **Database identity**: the API can create and read jobs. The worker can lease jobs and write results. Neither can delete records or change the schema. Only the migration Job has the owner's credential.
- **Job authority**: a worker can write only with the current token and before its lease expires, by the clock of the database.
- **Credentials**: four database passwords are generated once and never regenerated for an existing database.
- **Private state**: it is parsed as data with a fixed list of keys. Links, foreign owners, other permissions and unexpected values stop every command.
- **Exposure**: the API server and gateway bind to `127.0.0.1`. Docker before version 28 can still let hosts on the same network reach such ports. Probe endpoints are not routed.
- **Supply**: tools, charts, manifests and images are pinned by checksum or digest. The published reference image is scanned, signed and verified against one exact identity, see [supply chain](supply-chain.md).

Only on instances after `make gitops`, see [GitOps](gitops.md):

- **Admission**: Pods in `kyrn-app` and `kyrn-data` need the signature of the exact publishing workflow. Unsigned images, images signed by another identity, tags, unsigned init and ephemeral containers, and unsigned images that are only mounted as a volume are refused. The check fails closed when Kyverno crashes, hangs or is restarted, as far as [samples](gitops.md#admission) can show. This needs the pinned release candidate of Kyverno, because version 1.20.0 accepts everything for a moment after a start. It does [not fail closed when Kyverno is scaled to zero](gitops.md#admission).
- **Argo CD**: projects limit sources, targets and kinds. Each synchronization acts as the account of its project. The controller cannot read the Secrets of the workload.
- **Sealed Secrets**: after a key change the old key opens nothing in the cluster.

## Exceptions

| Exception | Reason |
|---|---|
| Node containers are privileged | Required by kind. A process that escapes a Pod to a node can reach the host kernel with high privileges. |
| `kube-system` is not restricted | Calico and kube-proxy configure the node network. |
| `kyrn-storage` allows privileged Pods | Short-lived helper Pods mount a hostPath to create and delete volume directories. The controller itself is hardened. |
| Images in `argocd`, `kyverno`, `sealed-secrets`, `kube-system` and `kyrn-storage` are not checked at admission | A broken policy could block the components that repair it. They are pinned by digest. |
| The account `sync-platform` is as powerful as an administrator | It installs CRDs and cluster roles. Whoever can change the platform part in Git controls the cluster. |
| `envoy-gateway-system` has no default denial | Its Pods need the Kubernetes API and receive external traffic. Connections from there to anything but the API Pods are denied at the destination. |

## Not covered

- The job API has no user authentication. Any local process can call it.
- Traffic inside the cluster, including PostgreSQL, is not encrypted. Passwords use SCRAM.
- Kubernetes Secrets are stored unencrypted in etcd inside the control-plane container. The generated passwords, the sealing key and the administrator kubeconfig are in `~/.local/state/kyrn`, readable only by your account.
- Anyone who can edit namespaces or Pod labels can satisfy a network policy or attach a route. Those permissions are a trust boundary.
- An instance after `make deploy` alone runs a locally built image and verifies no signature. Third-party images are pinned but not scanned.
- The recovery copy of the sealing key opens the database passwords. `make down` keeps it. Copies of replaced keys stay until you delete them.
- Argo CD does not verify commit signatures.
- Members of the `docker` group control all of this, as they control the host.
