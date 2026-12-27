# Architecture and decisions

```
 host 127.0.0.1:18080
        │ kind port mapping (control-plane node, NodePort 30080)
        ▼
 envoy-gateway-system ── Envoy ──► kyrn-app: api ×2 ──┐
        ▲ programs                          worker ───┤ TCP 5432
 Envoy Gateway ◄── Gateway (kyrn-gateway)             ▼
                   HTTPRoute (kyrn-app)      kyrn-data: postgres ── local PV
```

| Namespace | Contents | Pod Security |
|---|---|---|
| `kyrn-app` | API and worker | restricted |
| `kyrn-data` | PostgreSQL and the migration Job | restricted |
| `kyrn-gateway` | Gateway, EnvoyProxy and BackendTrafficPolicy objects | restricted |
| `envoy-gateway-system` | Envoy Gateway controller and Envoy | restricted |
| `kyrn-storage` | Local Path Provisioner | privileged, see [security](security.md) |
| `argocd`, `kyverno`, `sealed-secrets` | Only after `make gitops`, see [GitOps](gitops.md) | restricted |

## Decisions

**kind with one control plane and one or two workers.** All nodes are containers on one host. They share its kernel, CPU, memory and disk, so this topology shows scheduling and network behaviour but no hardware redundancy.

**Calico as the only CNI.** The bundled kind network is disabled. Nodes stay `NotReady` until Calico runs, so setup waits for the API server first and for the nodes later. All nodes share one Docker subnet, so Pod traffic between them is routed without encapsulation (`VXLAN: CrossSubnet`).

**One storage class.** `kyrn-local` creates PersistentVolumes with a `local` source and node affinity. Binding waits for the first consumer and the reclaim policy is `Delete`. A volume ties its Pod to one node. The requested capacity is not enforced. The provisioner that kind ships is removed while the cluster is created.

**Verified metrics.** Kubelets request serving certificates from the cluster CA. Setup approves a request only if requester, subject, usages, DNS name and IP address match one expected node. metrics-server verifies kubelets against that CA. The API server verifies metrics-server against a CA generated per instance. No insecure flag is used.

**Readiness decides routing.** Envoy by default uses unready backends once fewer than half are ready. The gateway disables this (`panicThreshold: 0`): with no ready Pod it answers 503 immediately.

**Images by digest.** Third-party images are pulled once, verified, cached as archives and imported into the nodes. The reference image is built locally. Its tag is a hash of every build input, and its config digest is compared on each worker after loading. Under GitOps the published image of the [supply chain](supply-chain.md) runs instead, and admission control checks its signature.

**Helm renders, server-side apply installs.** There are no Helm releases in the cluster. Re-applying is idempotent, and `make diff` compares the same rendered objects.

**Two ways to deploy, never at the same time.** `make deploy` serves development with a local build. `make gitops` hands the same charts to Argo CD. On a running instance Argo CD first applies every object itself, then bootstrap gives up its field ownership, so that no field keeps a second owner and no object is recreated.

**Bootstrap keeps the keys.** Argo CD, its projects, the namespaces and the sealed secrets are applied by `make gitops`. What Git can change does not include its own limits.

**One Application for the workload.** The order database, migration, API and worker holds only inside one synchronization.

## Job processing

1. `POST /v1/jobs` stores the job once per `Idempotency-Key`. The same key with the same values returns the original job. Different values give 409.
2. A worker leases the oldest available job with `FOR UPDATE SKIP LOCKED` and receives a random token. It renews the lease while working.
3. Every later write requires the current token and an unexpired lease, checked against the database clock after the row lock is held. An expired lease has no authority, even if nobody has taken the job over yet.
4. The result and the final state are written in one transaction. A job can have several delivery attempts but at most one result.
5. Expired leases are taken over. After five attempts a job is marked `failed`.

On `SIGTERM` a worker returns its job at once. This counts as an attempt, so a job interrupted on its fifth attempt fails.

Lease times use only the database clock. Observations are limited to 1000 integers of at most ±9,007,199,254,740, so every sum is exact in JSON clients that use doubles.

Lease durations of 1 to 300 seconds are accepted by the chart and by the worker.

## Releases and schema

This section describes `make deploy`. Under Argo CD the order and the migration Job are the same, but it does not compare the schema history separately: the migration itself refuses a history that does not match. A failed Job has to be [deleted](gitops.md#changing-the-workload).

`make deploy` works in a fixed order: PostgreSQL ready, migration Job complete, then API and worker. The Job is named after the image, so a new build never relies on an older Job. A Job alone is not trusted either: the applied versions and checksums in the database must match the migration files of the release. If the migration is slow or fails, the deployment stops and the running API and worker stay as they are. Running `make deploy` again replaces a failed Job.

Migrations run with the schema owner's credential. They are ordered, checksummed, transactional and serialized by an advisory lock. A migration may only add to what the previous release uses. API and worker therefore accept a schema that is newer than their own and report not ready on an older one. This allows a rollback of the application. The schema itself is never rolled back.

There is only one real application version so far. The tests use this version with synthetic additional migrations, first upgraded and then rolled back. Compatibility between two real versions remains to be tested once a second one exists.
