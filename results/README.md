# Measured results

Measured on 2026-12-23 for version 0.2.0 of the workload, which is not a published release, on one Linux amd64 machine: 12 logical CPUs, 31 GiB of memory, one SATA SSD, Docker 29.10.2 with overlay2. The machine was in normal desktop use and ran other containers, including a permanent Kyrn instance. Expect other times elsewhere. These are observations from a few runs, not guarantees.

Unless stated otherwise, the results below, 24 recorded runs, belong to one revision of the sources. Its functional fingerprint (every public file except Markdown) is given below. It was a development revision that is not in the public history, so the numbers cannot be reproduced from a commit, only repeated with the commands at the end.

`f54073d3a0d343a7354b621e1cdbc6d843d7752171b7ea7c4d7e5c8df3b4e137`

## Tests without a cluster

`tests/run.sh static charts controls safety deploy-order app preflight`: 472 pass in 134 s. This includes 159 safety checks against simulated Docker, kind and kubectl commands, and 45 unit and 26 integration tests of the application with the race detector.

### Interrupted tests

Measured on 2026-12-24 with real containers. `tests/app.sh` and `tests/preflight.sh` were stopped after fixed times and at chosen moments, among them while passwords were being written and while Docker was creating a container or network. Signals went to the script alone, to its whole process group as with Ctrl-C, or came from a terminal that was closed. The scripts were started directly, through `tests/run.sh` and, for the application tests, through `make`.

| Revision (functional fingerprint) | Signals | Interruptions | Something left behind |
|---|---|---|---|
| `f54073d3…`, the one above | `INT`, `TERM` | 30, application tests only | 5 |
| `af0e0316…` | `INT`, `TERM` | 34, application tests only | 0 |
| `af0e0316…` | `HUP`, repeated `INT` and `TERM`, and the preflight tests | 37, aimed at suspected gaps | 15 |
| `2fbc71e5…`, the latest one measured | `INT`, `TERM`, `HUP`, also repeated | 214 | 0 |

The rows aim at different moments, so their rates cannot be compared. Three causes were corrected, all of them in these two test scripts: Docker completes a creation after its client was killed, `SIGHUP` was not handled, and a repeated Ctrl-C could end the Docker commands of the cleanup itself. In that revision all 214 interruptions ended with status 130, 143 or 129 and left no container, network, volume, process or private directory.

The complete fingerprints are `af0e0316b2e4679ed4b8eca397a9d360f0d07e63633dbed24a19a75af1be154b` and `2fbc71e5af0c9dfd879260c64b04479952cb8041c1874cb9fbbb9a9fb8e4779f`. For the latter, `tests/run.sh static app preflight` was repeated: 130 pass. The other results on this page were not repeated, because nothing that is deployed and no other test uses these two scripts. `SIGKILL` cannot be handled; see [what remains](../docs/operations.md#interrupted-application-tests). Commit `41f203e` has exactly the functional files of `2fbc71e5…`. Later commits have other fingerprints and were not measured again for this page.

## Foundation cycles

Each cycle creates a cluster with a new identity, tests it, repeats setup, checks drift, and removes everything twice. Downloads were cached.

| Cycle | Setup | Tests | Repeat checks | Peak node memory | Peak CPU | Peak Docker disk growth | Result |
|---|---|---|---|---|---|---|---|
| full 1 | 110 s | 19 s | 24 s | 2.8 GiB | 5.6 cores | 6.7 GiB | 48 pass |
| full 2 | 139 s | 20 s | 25 s | 1.8 GiB | 7.9 cores | 6.9 GiB | 48 pass |
| full 3 | 126 s | 20 s | 24 s | 1.7 GiB | 6.8 cores | 6.8 GiB | 48 pass |
| lite 1 | 99 s | 21 s | 24 s | 1.4 GiB | 6.8 cores | 4.6 GiB | 46 pass, 1 skipped |

The skipped check needs two workers. Every cycle left the identities of all other Docker objects unchanged.

## Complete run from an isolated copy

`experiments/reproduce.sh` copies the public files, then follows the README with an empty home directory, new credentials and an application image compiled from that copy.

| | full, empty download cache | lite, shared downloads |
|---|---|---|
| `make up` | 176 s | 89 s |
| `make deploy` | 82 s | 47 s |
| `make verify` | 22 s | 28 s |
| `make resilience` | 260 s | 263 s |
| `make repeat` | 43 s | 40 s |
| Peak node memory | 2.6 GiB | 2.1 GiB |
| Peak Docker disk growth | 10.9 GiB | 6.6 GiB |
| Result | 201 pass | 199 pass, 1 skipped |

"Empty download cache" covers the tools, manifests and image archives of Kyrn. The kind node image and Docker's layers of the base image and Go modules were already on the machine, so a first run on a new machine takes longer. **No run on a second machine has been made.**

## Faults

One client sent about ten requests per second through the gateway during each fault. Three runs: full, full from the isolated copy, and lite.

| Fault | Observation |
|---|---|
| API Pod deleted | 0 of 50 requests failed in each run |
| One API Pod loses its database path | Removed from routing after 5.4 to 5.5 s. 18 to 22 of about 98 requests failed, spread over 11 to 13 short intervals of at most 0.4 s, because the other Pod kept answering. Returned 0.6 s after the fault ended. |
| Database stopped on purpose | The gateway answers 503 in under 1 s once no Pod is ready. No container restarts. 505 of about 520 requests failed within 50.5 s, the length of the planned outage plus recovery. |
| Database Pod replaced | API usable again after 3.9 to 4.5 s, data intact on the same volume |
| Worker killed during a job | Durable result after 12.8 to 13.4 s. First delivery expired, second succeeded, one result. |

With one PostgreSQL Pod, any database interruption interrupts the API. Until readiness removes a faulty API Pod, requests sent to it fail, and a request can take up to 3 s to do so.

## Effect on other clusters

**Creating an instance disturbs other clusters on the same disk.** During five of the seven creations, controllers of the permanent instance lost their leader election and restarted: scheduler five times, controller manager and Envoy Gateway four times each. Its etcd logged single disk flushes of up to 7.63 s in the same minutes. Everything recovered without help. No Pod was replaced, and its database, API and worker did not restart. In four of the seven creations, scheduler and controller manager of the new instance itself restarted once.

The correlation in time is strong and disk contention explains it, but no controlled experiment has isolated the cause. No process was killed for lack of memory. The compressed swap of the host was in use, up to its full 4 GiB; available memory never fell below 12.7 GiB.

## GitOps, admission and sealed secrets

Measured on 2026-12-27 on the same machine with the development revisions of the GitOps layer, on ordinary disk storage. Two instances were created one after the other and removed, a third one later for the handover: `full` from a working copy, first with `make deploy` and then handed over, and `lite` from an anonymous clone with an empty download cache. Another project used the machine at the same time.

| | full, handed over | lite, clean installation |
|---|---|---|
| `make up` | 146 s | 165 s with all downloads |
| `make gitops` | 192 s, see below | 264 s with all downloads, and passwords recovered from the sealing key |
| `make gitops` again | 22 s | not measured |
| `make verify` | 166 pass in 34 s | 164 pass, 1 skipped, in 39 s |
| `make resilience` | 85 pass in 332 s | 85 pass in 386 s |
| Peak node memory | 4.3 GiB | 4.7 GiB |
| Peak Docker disk growth, with that of the other project | 19.5 GiB | 9.4 GiB |

**Handover.** `experiments/handover.sh lite` on a third instance: one run of `make gitops` took 158 s after `make deploy`. All 322 external requests during it succeeded. 46 recorded objects kept their identity, among them volume, database, Services, Gateway and CRDs, and the 360 database records were identical. A second full synchronization changed none of 96 objects. On the `full` instance of the table the first run stopped with an error in its last step, when Argo CD already managed everything. After a correction the command was repeated there. Its 381 external requests succeeded as well.

| Event | Observation |
|---|---|
| Field changed by hand | Restored after 0.5 to 13.3 s in five runs |
| Kyverno hangs or its Pod is deleted | No unsigned Pod accepted in the attempts, which followed one another without a pause. Running Pods kept serving. |
| Kyverno scaled to zero | **Nothing is checked** until Argo CD has restored it, 39 s in each of three runs |
| Migration fails under Argo CD | API and worker unchanged and usable, Application `Degraded` |
| Sealing key replaced | Same passwords, no Pod replaced, old sealed file no longer opens |

**Failed and invalidated runs.** Before the results above, two runs of `make verify` and one of `make resilience` failed because of defects in the tests: groups that disturbed each other, a wrong container name, a wrong expected reason, and an outage of Kyverno that was none, because the API server kept its open connections. Another run of `make resilience` was invalidated: other tests started in parallel, the 99th percentile of WAL flushes of etcd reached 4 s, and scheduler and controller manager restarted once. Repeated alone, the same run passed with at most 0.13 s and no restart. etcd itself lost no leader in any of the three instances.

### Later corrections

Measured on 2026-12-28 with the revision after the results above, on ordinary disk storage: one `full` instance for the corrections, then two `lite` instances, one after the other, for the handover.

**Images that a Pod only mounts were not verified.** With the policies of the results above, a Pod with an approved container and an unsigned image in `spec.volumes[].image` was accepted in `kyrn-app`, and the program from that image ran there. The same image as a container was denied. The cause: Kyverno 1.20.0 collects the images of containers, init containers and ephemeral containers only, and Pod Security of Kubernetes 1.37 allows such volumes. After the correction the same Pods were denied on the same instance, for the missing signature, another signer, a missing digest or a digest that is not listed. The published image, and the pinned ones, are still accepted as volumes.

**Admission during disturbances.** A forbidden Pod was tried every 250 ms, against one of the two policies at random, while a watch recorded every change of the webhook configurations. These are samples of two runs, not a proof for every moment.

| Disturbance | Attempts | Refused without a judgement | Denied by the policy | Accepted |
|---|---|---|---|---|
| Kyverno hangs | 137 / 137 | 83 / 83 | 54 / 54 | 0 / 0 |
| Its process is killed | 53 / 107 | 24 / 78 | 29 / 29 | 0 / 0 |
| Its Pod is deleted | 179 / 179 | 119 / 80 | 60 / 99 | 0 / 0 |
| `rollout restart` | 163 / 184 | 0 / 1 | 163 / 183 | 0 / 0 |
| Scaled to zero, the known limit | 163 / 168 | 0 / 6 | 43 / 38 | **120 / 124** |

In the first four rows no webhook configuration changed. In the last one the watch saw them being deleted, so both observers can find an opening. A later review ran the same test twice, and in one run an unsigned Pod **was accepted** just after the process had been killed. The next section explains why.

**Handover of the four database Secrets.** Argo CD does not know them, so the earlier check for fields of the old owner did not include them. Now it does: before the handover bootstrap owned fields of all four, afterwards of none. They kept their identity and data, also after a second full synchronization. A Secret that bootstrap wrote again on purpose was noticed. `make gitops` took 186 s, and none of 379 external requests failed.

**An invalidated handover.** The first of the two handovers lost 13 of 540 external requests within 8 s. One minute before, the disk of the host had stalled for about 40 s, with a 99th percentile of WAL flushes of up to 4 s. Scheduler, controller manager and the controller of Envoy Gateway lost their leader election and stopped. That controller came back only after another minute. Until then Envoy did not learn that Argo CD was replacing the API Pods. Another project on the same disk finished building an image a few seconds after the stall. This is a correlation, no experiment has isolated the cause. The run does not count. It does show a limit: a release that meets a stopped gateway controller can lose requests.

**Failed runs.** Two runs of the new admission test, one new offline test and one run of `make repeat` failed because of defects in the tests, among them test Pods that were still ending when the next test started.

**Disk latency.** On the `full` instance the 99th percentile of WAL flushes stayed at or below 0.26 s in every test run, without a restart of the control plane. It reached 4 s, with restarts, twice outside of them: during the installation, and when other tests ran on the machine while the instance was idle. In the handover that counts it reached 2 s, without a restart. etcd changed no leader on any of the instances.

The fingerprint has another format since this revision. It covers the file mode and the target of a link, so it cannot be compared with the earlier ones.

### Openings at the start of Kyverno

Measured on 2026-12-28 and 29, on ordinary disk storage.

**Cause.** Kyverno 1.20.0 answers as soon as its caches are filled, but compiles its policies only afterwards. Until then it finds no matching policy and answers "allowed". Its webhooks fail closed only when there is no answer. Attempts every 250 ms mostly miss this moment. `experiments/admission-recovery.sh` therefore asks both policies without a pause, at the Pod itself and through the API server. Half of the starts were new Pods, the other half killed processes in the same Pod.

| | Kyverno 1.20.0, former revision | Kyverno 1.20.1-rc.2 |
|---|---|---|
| Starts observed | 20 | 60 |
| Starts in which the process answered "allowed" | **20** | 0 |
| "Allowed" among all direct answers | 321 of 30,772 | 0 of 79,495 |
| Length of an opening, for each policy | 90 to 110 ms | none seen |
| Starts in which the API server accepted a forbidden Pod | **3**, 9 Pods, all after a killed process | 0 |
| Longest time without a direct answer at a start | 8 ms | 8 ms |

In every start of both columns the same questions with approved images were answered with "allowed", and both policies denied in the end.

This supports the correction in the source, where the policies are now compiled before the first answer. It does not prove that no opening exists. With 0 of 60, up to 5 % of the starts could still have one (95 % confidence), and one shorter than the unobserved 8 ms would not be seen. A policy that cannot be compiled is skipped at the start, and that was not tested. The corrected version is a release candidate.

**The other disturbances with the corrected version.** Three complete runs of `make resilience` on one `full` instance. Now the policies are asked in turn, every 250 ms, and any change of the content of the webhook configurations counts.

| Disturbance | Attempts | Refused without a judgement | Denied by the policy | Accepted |
|---|---|---|---|---|
| Kyverno hangs | 137 / 137 / 137 | 83 / 83 / 83 | 54 / 54 / 54 | 0 / 0 / 0 |
| Its process is killed | 92 / 32 / 62 | 61 / 4 / 33 | 31 / 28 / 29 | 0 / 0 / 0 |
| Its Pod is deleted | 180 / 178 / 139 | 115 / 81 / 76 | 65 / 97 / 63 | 0 / 0 / 0 |
| `rollout restart` | 132 / 179 / 164 | 1 / 2 / 1 | 131 / 177 / 163 | 0 / 0 / 0 |
| Scaled to zero, the known limit | 166 / 166 / 173 | 0 / 0 / 6 | 43 / 42 / 39 | **123 / 124 / 128** |

Each policy was asked at least every 510 ms. In the first four rows no webhook configuration changed. After the scaling to zero nothing was checked for 38.2, 38.2 and 39.9 s, and for 36.8 to 53 s in all runs so far. That is not an upper limit: Argo CD waits [up to 5 minutes](../docs/gitops.md#changing-the-workload) before it repairs the same revision again.

**Handover and verification.** `experiments/handover.sh lite`, `make repeat` and `make verify` passed with the corrected version as well.

**Failed runs.** All of them are kept.

- Two installations stopped because `kubectl wait` fails at once on a resource definition that has no conditions yet. Another project was using the disk heavily. The installation now waits. One of them was repeated without removing the instance and stopped again: the server of Argo CD had meanwhile created its own project `default`, and bootstrap does not take over its fields. This is not corrected. `make down` and a new instance help.
- One `make resilience` failed directly after another on the same revision. Argo CD waited 300 s to restore the migration Job and the test only 240 s. `make repeat` and `make verify` then failed because that Job was missing.
- One `make resilience` was inconclusive: a single attempt lasted 26 s, as long as the whole outage of Kyverno, and was then denied. The observer had met the outage in 79 samples, without an accepted Pod.
- One `make verify` failed because Argo CD had finished a requested comparison within the same second as the one before.
- One `make resilience` was ended with a signal on purpose. It closed after 10 s as inconclusive and kept its observations.

The second, third and fourth were defects of the tests, which are corrected.

## Test sensitivity

26 defects were inserted into copies of the same revision, one at a time. The suites rejected 24. The other two disabled one of several checks that cover the same case, and the remaining checks still refused it. The suites therefore do not notice the loss of one such check alone. Both cases were rejected once more was disabled:

- Linked state directory: the tests for a link, for mode 700 and for the resolved path were disabled together. A separate check before deletion stayed active and still kept the foreign directory from being removed.
- Remote Docker endpoint: the whole check of the endpoint address, that is prefix and local socket, was disabled. The check that the daemon runs on this machine stayed active.

| Area | Inserted defects | Rejected alone |
|---|---|---|
| Job authority: lease deadline, clock, token, check after the row lock, early reclaim, payload conflict | 6 | 6 |
| Private state, cluster identity and removal | 9 | 8 |
| Locking | 2 | 2 |
| Docker endpoint and host checks | 2 | 1 |
| Test mode and drift detection | 2 | 2 |
| Deployment order, schema and credentials | 3 | 3 |
| Chart contract | 2 | 2 |

## Reproducing

The experiments expect cgroup v2 with the systemd cgroup driver of Docker. With another driver the memory and CPU of the nodes are recorded as 0. Labels such as `A2` or `B5` in the output name a group of checks: `A` stands for the foundation, `B` for the workload and for lint, chart and manifest checks.

```bash
make test
experiments/foundation-cycles.sh full 3
experiments/integration.sh full
experiments/reproduce.sh full
GITOPS_REVISION=<revision> experiments/handover.sh lite
INSTANCE=<fresh instance> experiments/restore.sh <recovery directory>
experiments/consolidate.sh ~/.local/state/kyrn/evidence   # totals per gate; fails on a failed run or another revision
```

Each run writes its raw results, versions and the fingerprint of the tested sources to `~/.local/state/kyrn/evidence/`.
