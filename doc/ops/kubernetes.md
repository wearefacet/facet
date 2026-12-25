# Kubernetes — one pod per tenant

Run Facet as many backend pods on a Kubernetes cluster of a few bare-metal
servers. Each pod serves one tenant. This page gives the pod shape, the
memory cap, the tenant selection, and the readiness checks. It assumes the
release image from [`container-images.md`](container-images.md).

## What one pod serves

A backend pod is stateless. It keeps no tenant state on local disk that it
cannot rebuild: PostgreSQL is the durable store, Redis is the event bus, and
the artifact store is the configured object backend. A pod can restart or
move to another node at any time.

One pod serves one tenant through `domains.included`. When the list is set,
the pod answers only for those domains and returns `404` for every other
domain. A tenant's documents live in one or more domains; put those domain
names in the list. The domain filter is documented in
[`doc/backend/config.md`](../backend/config.md) → Sections (`domains`).

## The pod shape

- **One container.** The backend image (`ghcr.io/wearefacet/facet`), command
  `server`. The entrypoint renders the config when absent, runs
  `facet migrate` and `facet seed:core`, then starts the server. Both steps
  are idempotent, so a restart is safe.
- **No local volume for the database.** PostgreSQL and Redis are separate
  services. Point `DATABASE_URL`, the `event.url`, and the artifact backend
  at them.
- **A config source.** Mount a per-tenant `config.production.yml` (or set
  `FACET_CONFIG_FILE`), and supply the secrets from a Kubernetes `Secret`.
- **A memory limit.** Set `resources.limits.memory` and `memory.max_heap_mb`
  together (see below).

## Memory cap

The Crystal (Boehm) garbage collector reads `GC_MAXIMUM_HEAP_SIZE` once at
process start. The entrypoint derives it from `memory.max_heap_mb` before
the server starts:

```yaml
memory:
  max_heap_mb: 512
```

The production example sets `max_heap_mb: 512`. The entrypoint exports
`GC_MAXIMUM_HEAP_SIZE` in bytes (`max_heap_mb * 1024 * 1024`) from the same
config file that the application loads. When `FACET_CONFIG_FILE` is set, the
entrypoint reads that explicit file and skips the default render. An explicit
`GC_MAXIMUM_HEAP_SIZE` in the environment wins over the config key — set it
directly if the manifest controls the cap. The boot log names the resolved
file and the effective cap source.

Keep the pod memory limit **above** the heap cap. The process still holds
non-heap memory: the binary, the Lua interpreter, sockets, and thread stacks.
The example below pairs a 512 MiB heap cap with a 768 MiB pod limit. This
reserves 256 MiB for non-heap memory. Adjust the limit from the observed
non-heap use so the kernel does not kill the pod for an out-of-memory
condition.

Uploads and downloads do not buffer whole files. The upload spools the body
to a temp file and streams the SHA-256 and the object put; the serve path
streams the object from storage, and an S3 backend applies the byte range on
the server. A large transfer therefore keeps a flat heap. See
[`doc/backend/artifact.md`](../backend/artifact.md) → S3 byte paths.

## Example Deployment

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: facet-acme
spec:
  replicas: 1
  selector:
    matchLabels: {app: facet, tenant: acme}
  template:
    metadata:
      labels: {app: facet, tenant: acme}
    spec:
      containers:
        - name: facet
          image: ghcr.io/wearefacet/facet:0.3.0
          args: ["server"]
          ports:
            - containerPort: 3000
          env:
            - name: APP_ENV
              value: production
            - name: DATABASE_URL
              valueFrom: {secretKeyRef: {name: facet-acme, key: database-url}}
            - name: FACET_REDIS_URL
              valueFrom: {secretKeyRef: {name: facet-acme, key: redis-url}}
            - name: FACET_ARTIFACT_GRANT_SECRET
              valueFrom: {secretKeyRef: {name: facet-acme, key: artifact-grant-secret}}
          resources:
            requests: {memory: "512Mi", cpu: "500m"}
            limits:   {memory: "768Mi"}       # 256 MiB non-heap headroom above the 512 MiB heap cap
          readinessProbe:
            httpGet: {path: /Healthcheck, port: 3000}
            initialDelaySeconds: 20
            periodSeconds: 10
          livenessProbe:
            httpGet: {path: /Healthcheck/live, port: 3000}
            initialDelaySeconds: 30
            periodSeconds: 15
          volumeMounts:
            - {name: config, mountPath: /app/config.production.yml, subPath: config.production.yml}
      volumes:
        - name: config
          configMap: {name: facet-acme-config}
```

The matching `ConfigMap` carries the per-tenant config with
`domains.included: [acme]` and `memory.max_heap_mb: 512`.

## Readiness and liveness

- `GET /Healthcheck` is the readiness probe. It checks the database pools
  (including a configured read replica), Redis, and the subsystems. A pod
  that fails it is taken out of service.
- `GET /Healthcheck/live` is the liveness probe. It answers while the
  process runs. Use it to restart a wedged pod.

SIGTERM drains HTTP and WebSockets (`src/shutdown.cr`), so the default
termination path needs no `preStop` hook.

## Rules

- One tenant per pod: set `domains.included` to that tenant's domains. An
  empty list serves every domain — do not leave it empty on a multi-tenant
  cluster.
- Keep the memory limit above the heap cap. A limit below the cap makes the
  kernel kill the pod before the GC can apply pressure.
- The artifact backend must be shared. A local `filesystem` store on one pod
  is invisible to another, so use an object store (`s3`) for a multi-pod
  deployment.
