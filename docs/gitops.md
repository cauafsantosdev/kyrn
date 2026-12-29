# GitOps: Argo CD, admission and sealed secrets

`make gitops` gives an instance to [Argo CD](https://argo-cd.readthedocs.io). From then on the workload follows a Git revision and runs the published, signed image instead of a local build. It works on an instance right after `make up` and on one that `make deploy` set up. In the second case nothing is recreated: volumes, Services, the Gateway and the database stay the same objects.

```bash
make up
make gitops            # about 3 minutes on top of make up
make verify            # includes projects, admission and drift
```

`make gitops` can be repeated at any time. After it, `make deploy` refuses to run, because two writers would undo each other. There is no way back to `make deploy` for the same instance.

## Who owns what

| Owner | Objects |
|---|---|
| `make up` | Cluster, Calico, storage, metrics |
| `make gitops` | Namespaces and their Pod Security labels, Argo CD with its projects and accounts, the Sealed Secrets controller, the sealing key, the sealed secrets, the Application `root` |
| Argo CD | Everything in [gitops/](../gitops): Gateway API and Envoy Gateway, default network policies, Kyverno, admission policies, the gateway, PostgreSQL, migration, API and worker |

A commit can therefore not change what Argo CD itself is allowed to do.

`root` creates the other Applications in waves: CRDs and network policies, Envoy Gateway, Kyverno, admission policies, gateway, workload. Each wave waits until the one before is healthy. Within the workload the order is network policies, PostgreSQL, migration, then API and worker. No Application has a deletion finalizer, so removing one leaves its objects in place.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `GITOPS_REVISION` | `main`, later the revision in use | Branch, tag or commit to follow |
| `GITOPS_REPOSITORY` | the repository in [identity.env](../policies/supply-chain/identity.env) | Public HTTPS address. Argo CD reads it without credentials. |
| `RECOVERY` | none | Directory with the sealing key of a lost instance, see [below](#rebuilding-an-instance) |
| `GITOPS_TIMEOUT` | 900 | Seconds to wait for all Applications |

Before anything changes, the command reads the revision as Argo CD will and compares the files that both sides use. A revision or repository that does not exist, or a checkout that differs from the revision, stops it.

## Changing the workload

Change Git. Argo CD notices a commit on a followed branch within about 3 minutes. `make gitops` asks for it at once.

**Promoting an image.** Put the digest that the `publish` workflow reported into [clusters/reference-image.yaml](../clusters/reference-image.yaml). Admission refuses anything that the approved workflow did not sign.

**Changing something by hand** does not last: Argo CD restores fields that Git contains. Fields that Git does not contain are left alone. This is why a chart with an autoscaler does not set `replicas`. If the same revision has to be repaired again and again, Argo CD waits longer each time: 2 s after its last synchronization, then 6, 18, 54, 162 and at most 300 s. Time alone does not reset this; a new commit does.

**Pausing** one Application for an investigation:

```bash
scripts/kubectl.sh -n argocd annotate applications.argoproj.io reference argocd.argoproj.io/skip-reconcile=true
scripts/kubectl.sh -n argocd annotate applications.argoproj.io reference argocd.argoproj.io/skip-reconcile-      # continue
```

**A failed migration** leaves the Application `Degraded` while the previous API and worker keep running. Read the log of the Job, remove the cause, delete the Job and run `make gitops`:

```bash
scripts/kubectl.sh -n kyrn-data get jobs
scripts/kubectl.sh -n kyrn-data logs job/<name>
scripts/kubectl.sh -n kyrn-data delete job <name>
```

**Looking at Argo CD.** `scripts/kubectl.sh -n argocd get applications` shows the state, and `make status` includes it. The web interface runs but is not published, and its account may not read other namespaces, so it shows less than kubectl.

## What each project may do

| Project | Sources | May change |
|---|---|---|
| `root` | this repository | Applications in `argocd` |
| `platform` | this repository and three pinned charts | listed cluster-wide kinds and five namespaces |
| `reference` | this repository | listed kinds in `kyrn-app` and `kyrn-data`: no Secret, no RBAC, nothing cluster-wide |
| `default` | none | nothing |

Two barriers apply. The project refuses a source, target or kind. In addition every synchronization acts as the service account of its project, never as the controller. The controller itself can change nothing in the workload and cannot read its Secrets. The account of `platform` installs cluster roles and is as powerful as an administrator: whoever can change `platform` in Git controls the cluster.

## Admission

[Kyverno](https://kyverno.io) checks Pods when they are created and when their images change:

| Namespace | Accepted images |
|---|---|
| `kyrn-app`, `kyrn-data` | signed by the exact workflow in `identity.env`, by digest; and PostgreSQL by its pinned digest |
| `envoy-gateway-system` | the two pinned digests of Envoy and Envoy Gateway |
| all others | not checked |

This covers the images of containers, init containers and ephemeral containers, and images that a Pod only mounts (`spec.volumes[].image`). Kyverno 1.20.0 did not look at the last kind by itself, so the policies name it and do not depend on the version. Kubernetes 1.37 always allows such volumes, and Pod Security does not refuse them.

Pod Security is a separate barrier and refuses privileged Pods even with an approved image.

**The check fails closed.** Verifying a signature needs the registry and the public keys of Sigstore. If Kyverno, GHCR or the network is not available, new Pods in these namespaces are refused. Running Pods continue. So after an outage without network, a crashed Pod is replaced only when the network is back, although its image is on the node.

**One way to open it: scaling Kyverno to zero, or deleting its Deployment.** Kyverno then removes its own webhooks, and nothing is checked. Only an administrator or a change to the platform part in Git can do that. Argo CD restores a change made by hand. In tests, which did this once in several minutes, the check was missing for 37 to 53 s. If it is repeated within minutes, Argo CD [waits up to 5 minutes](#changing-the-workload) before it restores the Deployment, and the check is missing for that long. While Argo CD is stopped or paused, it stays missing. Pods accepted in that time keep running.

**A start of Kyverno was a second way, up to version 1.20.0.** The process answered requests before it had loaded its policies, and accepted everything for a moment, although its webhooks fail closed ([kyverno/kyverno#16281](https://github.com/kyverno/kyverno/issues/16281)). Version 1.20.1 loads them first. Kyrn uses **a release candidate** of it, because the release does not exist yet. A policy that cannot be compiled is still skipped at the start, and then nothing is checked against it.

What the tests can show about this is limited:

- During a hang, a crash, a deleted Pod and `rollout restart`, a forbidden Pod is tried every 250 ms, for each of the two policies in turn, so every 500 ms for one policy. A shorter opening can be missed.
- Every change of the webhook configurations is recorded: rules, selectors, conditions, target and what happens on failure. An opening inside Kyverno does not appear there.
- During the starts of Kyverno, both policies are asked without a pause, past the Service at the Pod itself. A few milliseconds between two answers remain unobserved.
- No accepted Pod in a number of starts makes an opening rare, not impossible. With none in 60 starts, up to 5 % of the starts could still have one (95 % confidence).

The measurements are in [results](../results/README.md#later-corrections).

`argocd`, `sealed-secrets` and `kyverno` are not checked on purpose: a broken policy could otherwise block the components that would repair it. Their images are pinned by digest.

**Exceptions** are listed in [policies/image-exceptions.yaml](../policies/image-exceptions.yaml) with exact digest, reason and last valid day. An expired entry has no effect on the next rendering, and Argo CD removes it within a day.

## Secrets

The four database Secrets exist in the cluster as Sealed Secrets. The sealing key is generated on this machine, not by the controller. Neither the key nor the sealed files are in Git, because they belong to one instance.

| Place | Content |
|---|---|
| `~/.local/state/kyrn/instances/<instance>/sealing` | key and sealed secrets in use, removed by `make down` |
| `~/.local/state/kyrn/recovery/<instance>-<id>` | copy of the same, **kept by `make down`** |

The recovery copy opens all database passwords. Protect it like the passwords, and keep a copy on another disk if the instance matters: Kyrn does not do that.

**Replacing the key:** `make rekey`. It seals everything for a new key, waits until the controller has opened all of it, and only then removes the old key. The passwords do not change and no Pod restarts. After an interruption, run it again. The former copy stays as `recovery/<instance>-<id>.replaced-<time>`. Delete it once nothing sealed for the old key is needed. If a key was exposed, the passwords were exposed too, and a new key alone does not help.

### Rebuilding an instance

The key brings back the passwords. **It does not bring back data**: `make down` deletes the database, and there is no backup yet.

```bash
make up INSTANCE=new
make gitops INSTANCE=new RECOVERY=~/.local/state/kyrn/recovery/<instance>-<id>
```

This is accepted only while the new instance has neither a database nor credentials of its own.

## Limits

- Argo CD does not verify commit signatures. Whoever can push to the followed revision decides what runs, within the projects above.
- One replica of each controller. While Argo CD is down, drift stays. While Kyverno fails, no new workload Pod starts.
- Namespaces, projects and Argo CD itself are updated by `make gitops`, not by Git alone.
- The signature is checked when a Pod is created, not continuously.
