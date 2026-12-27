# Operations and troubleshooting

## Inspecting an instance

`scripts/kubectl.sh` runs kubectl after the same identity checks as every other command, and holds the instance lock meanwhile. Your own kubeconfig is not involved.

```bash
export INSTANCE=dev
k() { scripts/kubectl.sh "$@"; }

k get pods -A -o wide                                             # placement
k describe pod -n kyrn-app -l app.kubernetes.io/name=api          # scheduling events
k get endpointslices -n kyrn-app -l kubernetes.io/service-name=api  # ready addresses
k get networkpolicy -A                                            # allowed flows
k get storageclass,pv && k get pvc -A                             # binding and node affinity
k get gateway,httproute -A                                        # route status
k logs -n kyrn-app deploy/worker                                  # structured logs with job_id
k top nodes && k top pods -A
```

DNS from inside the cluster, using the image that the tests load:

```bash
image=$(sed -n 's/^IMAGE_AGNHOST=//p' versions.env)     # loaded by make verify
k create namespace dns-check
k -n dns-check run dns --image="$image" --restart=Never --rm -i --command -- \
  dig +short api.kyrn-app.svc.cluster.local
k delete namespace dns-check
```

## Expected states

- `make up` ends with `is ready`. Run `make up` again at any time: it changes nothing if there is no drift.
- Completed `migrate-…` Pods in `kyrn-data` are normal.
- `make verify` ends with only `PASS` (plus one `SKIP` on `lite`, which has no second worker).
- `INCONCLUSIVE` means that a test could not observe what it needs. It counts as a failure of the run, not of the platform.
- Evidence is written to `~/.local/state/kyrn/evidence/`. It survives `make down` and can be deleted freely.

The first start downloads about 1 GB. Later starts reuse `.cache/` and the node image in Docker.

## Problems

| Symptom | Cause and action |
|---|---|
| `resources use this name without private state` | Something else owns the name, or its state directory was deleted. Choose another `INSTANCE`. Kyrn will not remove it. |
| `is in phase 'creating'` or `'removing'` | Creation or removal was interrupted. `make down INSTANCE=… CONFIRM=…`, then `make up`. Confirmation is required because the contents cannot be checked. |
| `state file …`, `unsafe state directory` | The private state was changed, has other permissions or is a link. Kyrn does not act on it. Restore the original file; removal by hand is then your decision. |
| `is not a local socket`, `does not run on this machine` | `DOCKER_HOST`, `DOCKER_CONTEXT` or the selected Docker context points elsewhere. Kyrn works only with a local daemon. |
| `could not be determined` in `make doctor` | `ip`, `ss` or Docker failed or gave an unreadable answer. An unknown state is treated as a conflict. |
| `migration Job … is failed` | The new release was not rolled out and the previous one still runs. See the printed log, remove the cause and run `make deploy` again. |
| `the local credentials of the existing database are unusable` | See [below](#lost-database-credentials). |
| `another operation is running` | Another command, or a child of an interrupted one, holds the lock of this instance. Wait for it. |
| `overlaps … host route` | A VPN, Docker or host network uses the range. Set `POD_CIDR` or `SERVICE_CIDR` for a new instance. |
| `TCP 18080 is already in use` | Set `HTTP_PORT` for a new instance. |
| `recorded control plane is not running` | The node containers stopped, for example after a host restart. See below. |
| `checksum mismatch` | The download differs from the pinned artifact. Do not bypass it. Retry once, then check the network path and the upstream release. |
| API returns 503 | No API Pod is ready, usually because PostgreSQL is not. Check `k get pods -n kyrn-data` and the API logs. |
| API returns 404 without an `X-Kyrn-Version` header | The gateway has no route for that host or path. |
| `Argo CD manages the workload` | `make deploy` does not apply to this instance any more. Change Git, or run `make gitops`. |
| `differs between this checkout and revision` | The checkout and the revision that Argo CD reads must agree. Check out that revision, or push your commits. |
| `make gitops` stops while Applications are not ready | It prints their messages. Argo CD already controls the instance and keeps trying. Correct the cause and run `make gitops` again. |
| Pods refused with `failed calling webhook` or a registry error | Admission could not check the signature. See [admission](gitops.md#admission). |
| `a key change was interrupted` | Run `make rekey` again. |
| Pod `Pending` with a volume | The volume exists on another node. The Pod must run there. |
| Controllers of an instance restart with `leader election lost` | The disk was too slow for etcd, for example while another instance was being created. They recover without help. Avoid creating instances while others matter. |
| A connection times out | Usually a network policy. A closed port is refused instead. Check the labels on both sides. |

**After a host restart** the node containers do not start by themselves, and Docker may assign them other addresses. Resuming such an instance is not supported. A stopped cluster cannot prove its identity, so removal needs one more explicit value, which `make down` prints: `make down INSTANCE=… CONFIRM=… OFFLINE_ID=<instance ID>`. It removes only the recorded containers. Then create the instance again. There is no backup yet, so treat all data as disposable. The passwords of an instance under GitOps can be [recovered](gitops.md#rebuilding-an-instance), the data cannot.

**Certificates.** Kubelet and metrics certificates last more than a year. If a kubelet requests a new one, `make up` checks and approves it.

## Lost database credentials

PostgreSQL reads its passwords only when it creates an empty database. If files in `credentials/` of the private state are missing, empty or different, `make deploy` stops before it changes anything, and the running workload continues.

```bash
make recover-credentials INSTANCE=dev
```

This reads the Secret `kyrn-data/postgres-credentials`, tests every password against the running database, and only then replaces the local files. Previous files are kept beside them as `credentials.replaced-<time>`.

If that Secret is lost as well, the passwords are gone, but the data is not. Inside the database Pod the local socket needs no password, so new passwords can be set without touching data:

```bash
scripts/kubectl.sh -n kyrn-data exec -it postgres-0 -- psql -U postgres -d kyrn
# \password postgres    \password kyrn_owner    \password kyrn_api    \password kyrn_worker
```

Use four different passwords of 48 lowercase hexadecimal characters (`openssl rand -hex 24`). Write each to `credentials/<postgres|owner|api|worker>-password` without a line break, directory mode 700 and file mode 600. Then create the Secret again and restart the Pods, which read their password only when they start:

```bash
make deploy
scripts/kubectl.sh -n kyrn-app rollout restart deployment/api deployment/worker
```

Without the restart everything seems to work until a database connection has to be renewed. This manual path was tried once on a disposable instance, including forced reconnection. The automated tests do not cover it.

## Interrupted application tests

`make test` starts PostgreSQL containers with synthetic passwords. If the tests fail, are stopped with Ctrl-C or `SIGTERM`, or lose their terminal (`SIGHUP`), they remove their containers and their private directory and end with a nonzero status. `tests/preflight.sh` does the same with its test network and container, which hold no passwords.

**An interruption is not always immediate.** Docker completes a creation that has begun, even if its client is gone. The tests therefore wait for it and then remove the result. On a slow disk this can take a minute or more, and pressing Ctrl-C again does not shorten it. After a closed terminal, or when the tests were started through `make`, the cleanup can continue for a while in the background after the prompt has returned. A signal that reaches only `make` or `tests/run.sh`, for example from `kill`, takes effect when the running test group has finished. Do not use `SIGKILL` to speed this up. The wait has no limit while the script itself is creating a container. For the short-lived containers of the credential checks it ends after 60 seconds. If Docker needs longer than that, the container can remain, and the commands below find it.

`SIGKILL`, a crash of the machine or a loss of power leaves no chance to clean up:

- A server that was started ends and removes itself after 30 minutes.
- A container that was created but not started stays until it is removed.
- The private directory stays. It holds four passwords that are valid only for the servers of that run.

After `SIGKILL`, `tests/preflight.sh` can leave its network, its container, which never ran, a private directory without passwords, and an `openssl s_server` process that listens on a loopback port.

Find and remove the remains when no test is running:

```bash
docker ps -a --filter label=kyrn.local/test-run      # then: docker rm -f -v <ID>
docker ps -a --filter label=kyrn.local/fixture       # then: docker rm -f -v <ID>
docker network ls --filter label=kyrn.local/fixture  # then: docker network rm <ID>
pgrep -af 'openssl s_server -accept 127.0.0.1:'      # then: kill <PID>, if no other program of yours uses it
ls -d "${TMPDIR:-/tmp}"/tmp.*/secrets                # then: remove that tmp.* directory
```

Check that a directory contains `secrets/postgres-password` before you remove it. Other programs use the same name pattern.

## Experiments next to a running instance

Creating an instance has [disturbed another one on the same disk](../results/README.md#effect-on-other-clusters). This rule applies to every activity that creates or removes an instance, builds images, applies load or injects faults while an instance that must be preserved is running. Below, *protected* means that instance.

**Before the start.** Record the restart count of every container, the leader changes and the start time of every node container of the protected instance. Start only if all its nodes and Pods are ready, its API answers, and none of the signs below occurred in the last 10 minutes. Run one such activity at a time.

**During the activity and for 5 minutes after it**, observe at least every 30 seconds. **Stop at the first of these signs:**

| Sign in the protected instance | Limit |
|---|---|
| Container restarted, Pod replaced or node container restarted | any |
| Leader election lost, or a new leader | any |
| Node or Pod not ready | in two consecutive observations |
| API request through its gateway fails or takes more than 2 s | in two consecutive observations |
| etcd reports `slow fdatasync` | one of 2 s or more |
| The observation itself fails | in two consecutive observations. Unknown counts as disturbed. |

The limit of 2 s comes from recorded cases. Over about 23 hours without creations the longest reported flush was 1.7 s. In each of the five creations that made controllers restart, the longest was between 2.1 and 7.63 s. In one of the other two it reached 3.5 s without a restart. By this rule six of those seven creations would have been stopped, so plan to create instances while nothing on the same disk needs protection.

**To stop** means:

1. Start no further step. End the current one with `SIGTERM` and let it clean up.
2. Remove only what the activity created, by recorded identity. If the removal itself would cause heavy load, wait until the protected instance is stable.
3. Do not restart, repair or change the protected instance. Observe it until it recovers. If it has not recovered after 10 minutes, report it and leave the decision to its owner.
4. Record the time, the sign, the running step and the state before and after.

The interrupted activity is `INCONCLUSIVE`. It is neither a pass nor a failure of what it tested, and its partial results do not count as evidence.

**Resume** only after 10 minutes without any sign, with a changed plan: less load, fewer nodes or another time. After a second stop for the same activity, do not try again without a decision of the owner of the protected instance. Limits are not changed during an activity. An exception, for example an accepted restart of controllers, is decided and recorded by that owner beforehand, with its own limits.

These commands only read. No script enforces the rule as a whole yet.

```bash
experiments/controllers.sh list ~/.local/state/kyrn      # restarts and leader changes; run before and after
scripts/kubectl.sh get nodes,pods -A                     # readiness and Pod names
scripts/kubectl.sh -n kube-system logs etcd-kyrn-dev-control-plane --since=1m | grep 'slow fdatasync'
curl -fsS -m 2 http://api.kyrn.localhost:18080/version   # through the gateway
```

## Instances from earlier revisions

The commands that change or remove an instance have been tested only on instances that the same revision created. The only exception is one `make down` of a healthy instance from an earlier revision, on 2026-12-26, which removed exactly its own resources. Run the read-only `make status INSTANCE=…` first. If it reports a problem with the state or identity, do not continue with `make up`, `make deploy` or `make down`.

## Cleaning up

`make down` removes the node containers, their volumes, the network and the private state of one instance. It keeps shared caches:

```bash
rm -rf .cache                                                   # tools, manifests, image archives
docker images --filter label=kyrn.local/source-fingerprint      # local builds; remove by ID
docker images kindest/node                                      # node image; other kind users may need it
```
