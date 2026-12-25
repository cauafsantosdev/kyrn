# Deploying another HTTP service

`charts/http-service` needs only a values file. [ci/second-service.values.yaml](../charts/http-service/ci/second-service.values.yaml) is a complete example. The tests render it and validate it against the API server, but do not run it.

## Contract

| Value | Meaning |
|---|---|
| `image.repository` with `image.digest` or `image.sourceTag` | Exactly one immutable identity. Tags such as `latest` are rejected. `sourceTag` is for images built and loaded locally. |
| `port` | Container port, 1024 or higher |
| `probes.*Path` | Startup, liveness and readiness paths. Only readiness should depend on other systems. |
| `resources` | CPU and memory requests and a memory limit are required. Accepted units are whole cores or `m`, and `Mi` or `Gi`. Values must be positive and a request may not exceed its limit. |
| `replicas` or `autoscaling` | Mutually exclusive. With autoscaling the chart does not set a replica count. |
| `route.*` | Attachment to the shared gateway. An enabled route needs a gateway, at least one exact hostname and at least one path prefix. Wildcards are rejected. |
| `network.allowFrom`, `network.allowTo` | Named peers. Everything else is denied, except DNS. |
| `env`, `secretMounts` | Plain settings, and references to existing Secrets mounted below `/run/secrets`. Names that look like credentials are rejected in `env` unless they end in `_FILE`. |
| `workload.kind` | `Deployment`, or `Rollout` if Argo Rollouts is installed. Rollouts are only rendered in this release, never run. |
| `metrics.enabled` | Adds a ServiceMonitor if its CRD exists, otherwise nothing |

Unknown keys are rejected, and so is removing a default with `null`. The rules for routes, resources and the scrape interval also hold with `--skip-schema-validation`.

The container must run as a non-root user with a read-only root filesystem and no capabilities.

## Steps

1. Create a namespace with these labels. `gateway-access` allows it to attach routes.

   ```yaml
   apiVersion: v1
   kind: Namespace
   metadata:
     name: second
     labels:
       kyrn.local/gateway-access: "true"
       pod-security.kubernetes.io/enforce: restricted
   ```

2. Allow the gateway in your values. Without this peer the route is accepted but requests time out.

   ```yaml
   network:
     allowFrom:
       - namespace: envoy-gateway-system
         podLabels: {gateway.envoyproxy.io/owning-gateway-name: kyrn}
   ```

3. Render, review and apply:

   ```bash
   .cache/bin/helm template second charts/http-service -n second -f my-values.yaml \
     --api-versions gateway.networking.k8s.io/v1/HTTPRoute > second.yaml
   scripts/kubectl.sh apply --server-side --dry-run=server -f second.yaml
   scripts/kubectl.sh apply --server-side -f second.yaml
   ```

`scripts/kubectl.sh` checks the identity of the instance (`INSTANCE`, default `dev`) before it runs kubectl. `--api-versions` tells Helm which optional APIs the cluster offers. Helm does not contact the cluster here.
