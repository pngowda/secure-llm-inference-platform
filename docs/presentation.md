# Deploying and Operating an AI Inference Service

Technical design: architecture, release, configuration.
Configuration appendix: `docs/appendix/` and the Helm chart in `charts/` (model-server workload, network policies, release manifest).

---

## 0. Assumptions (stated where the requirements are silent)

| # | Assumption |
|---|---|
| A1 | Platform is OpenShift/Kubernetes ≥1.27 with Argo CD (GitOps controller) installed in-cluster; offline site has the same. |
| A2 | The model server exposes `GET /health/live`, `GET /health/ready` (model loaded **and** not draining), `POST /admin/drain`, `GET /metrics` (active request count). Paths are **assumptions**. |
| A3 | The model server can enforce a hard local concurrency cap (`MAX_CONCURRENT=10`) and returns `503` **before sending response headers** if exceeded. |
| A4 | The IdP issues OIDC JWTs with a `groups` claim mapping callers to `team-a` / `team-b`. |
| A5 | Storage → node throughput ≈ 300 MB/s ⇒ 30 GB download ≈ 2 min; sha256 verify ≈ 1–2 min; init 5 min. Worst case cold start ≈ **10 min**, warm (cached) ≈ **6–7 min**. |
| A6 | Each GPU node has ≥ 100 GB of local disk for a model cache (two model versions). |
| A7 | Latency target is defined per streamed request; 10 active requests/replica is the hard ceiling. |

---

## 1. Architecture

```mermaid
flowchart LR
  subgraph Clients["Internal network (Team A / Team B apps)"]
    CA[Team A client]; CB[Team B client]
  end
  IDP[(Internal IdP<br/>OIDC / JWKS)]

  subgraph Cluster["On-prem Kubernetes / OpenShift — namespace: inference"]
    direction LR
    ING[Ingress / Route<br/>TLS termination<br/>CPU nodes]
    subgraph GWs["API gateway — Deployment x3, CPU nodes, stateless"]
      GW1[gateway]; GW2[gateway]; GW3[gateway]
    end
    RED[(Admission store<br/>Redis + Sentinel x3<br/>CPU nodes<br/>ephemeral leases only)]
    subgraph GPU["GPU worker nodes (1 GPU each) — trust boundary: model-server SA"]
      N1["gpu-node-1<br/>model-server v1<br/>local model cache"]
      N2["gpu-node-2<br/>model-server v1<br/>local model cache"]
      N3["gpu-node-3<br/>SPARE GPU<br/>(surge / failover)<br/>local model cache"]
    end
    ARGO[Argo CD<br/>GitOps controller]
    PROM[Prometheus / logs<br/>metadata only]
  end

  S3[(Internal S3<br/>models/&lt;name&gt;/&lt;version&gt;/<br/>+ SHA256SUMS + signature)]
  REG[(Internal registry<br/>images by digest, signed)]
  GIT[(GitLab<br/>app repo + env repo)]
  VAULT[(Secret store<br/>S3 creds, Redis pwd)]

  CA & CB -->|HTTPS + Bearer JWT| ING --> GW1 & GW2 & GW3
  GW1 & GW2 & GW3 -.->|validate JWT, cached JWKS| IDP
  GW1 & GW2 & GW3 <-->|atomic admit / release<br/>Lua scripts, TLS| RED
  GW1 & GW2 & GW3 -->|mTLS, streaming, chosen replica| N1 & N2
  N1 & N2 & N3 -->|read-only creds, download + verify| S3
  N1 & N2 & N3 -->|pull by digest| REG
  ARGO -->|pull desired state| GIT
  ARGO -->|apply| GWs & GPU
  VAULT -.->|ExternalSecret| GPU & GWs & RED
  GWs & GPU -.-> PROM
```

**Where things run:** ingress, gateways, Redis, Argo CD on CPU nodes. Model servers only on GPU nodes (node selector + GPU request). The third GPU is held free by the replica count (2) + required pod anti-affinity — nothing else may request `nvidia.com/gpu` in the namespace (ResourceQuota `requests.nvidia.com/gpu: 3`).

**Persistent data and where it lives**

| Data | Store | Notes |
|---|---|---|
| Model artifacts (30 GB, versioned, immutable) | Internal S3, `models/<name>/<version>/` | Source of truth, object lock / versioning on |
| Node-local model cache | hostPath `/var/lib/model-cache/<version>` on each GPU node | Disposable; re-verified by sha256 on every pod start |
| Images | Internal registry | Referenced by digest only |
| Desired state / release record | GitLab env repo | Release manifest = image digest + model version + config hash |
| Admission leases & queues | Redis (in memory, no persistence) | Ephemeral by design; loss = recompute from TTL'd leases |
| Metrics, logs | Prometheus / log store | Metadata only, no content |
| Documents/prompts/responses | **Not persisted anywhere** | Exist only in memory during a request |

### 1.1 Where team and queue limits are enforced

**Enforced in the gateway, coordinated through a shared admission store (Redis), with a hard backstop in each model server.**

- Gateways are stateless; all counters live in Redis and are changed only by **atomic Lua scripts** (`admit`, `release`, `renew`). Any gateway replica sees the same state, so limits hold with N gateways.
- Each admitted request holds a **lease** `{request_id, team, replica, expiry}` with 90 s TTL, renewed every 15 s by the gateway streaming it. If a gateway crashes, its leases expire and the slots return automatically — no leaked capacity.
- **Capacity** `C = 10 × ready replicas` (gateways watch EndpointSlices of the model-server Service; the admit script receives `C` and the ready replica list).
- **Entitlement** `E = floor(C / 2)` per team (normal: C=20, E=10; one node lost: C=10, E=5).
- **Admission rule (work-conserving, no preemption):**
  1. If total active < C and the *other* team has no waiters → admit (borrowing allowed immediately).
  2. If the other team has waiters **and** is below its entitlement → the free slot goes to the other team first.
  3. When a slot is released, the release script hands it to the head of the queue of the team **furthest below its entitlement**; ties → the longer-waiting request.
  - Consequence: a borrowing team can never block the other team's entitlement for more than one request lifetime (≤ 60 s); every completion above entitlement is returned to the under-served team first.
- **Replica choice:** the same script assigns the replica with the fewest active leases (< 10). The gateway never sends more than 10 to a replica.
- **Backstop:** model server `MAX_CONCURRENT=10` returns `503` before headers if the gateway ever over-admits (e.g. Redis failover race). The gateway treats that as "not started" and re-routes or re-queues.

**Queue limits and behaviour when exhausted**

| Parameter | Value | Reasoning |
|---|---|---|
| Max queued per team | 10 | ≈ one replica's worth; beyond that waits exceed the time limit anyway |
| Max wait in queue | 30 s | Half of max request duration; client still gets a useful answer within ~90 s |
| Queue full | `429 Too Many Requests`, `Retry-After: 10` | Team-specific: one team flooding never fills the other's queue |
| Wait limit exceeded | `503 Service Unavailable`, `Retry-After: 15` | Response sent **before** any streaming, safe to retry by client |
| Redis unavailable | Fail to **local static mode**: each gateway admits `floor(E / gateways)` per team, model-server backstop caps per replica | Degraded but safe; no over-admission beyond 10/replica |
| Per-caller fairness | Optional per-client sub-limit inside a team (e.g. 6) | Prevents one client starving teammates |

Capacity check: normal C=20 ≥ peak 16 ⇒ no queuing at peak with all nodes healthy.

### 1.2 Node failure

- **Active requests on the failed node:** the stream breaks. The gateway emits a terminal SSE error event (`event: error, code: upstream_lost, retryable: true`) and closes the stream; the lease is released. These requests are **lost** — the client must resubmit (≤ 10 requests).
- **Active requests on healthy nodes:** unaffected.
- **Queued requests:** live in the gateway/Redis, not on the node, so they survive. C drops to 10, E to 5. They are admitted as slots free, or time out after 30 s with `503`.
- **Recovery:** the Deployment controller reschedules the lost pod onto the spare node (gpu-node-3). With the model already cached there (pre-warmed, see 3), ready in ~6–7 min; cold ≈ 10 min. Then C=20 again. Node-unreachable toleration is set to 30 s (default is 300 s) to start this sooner.
- During this window peak demand (16) exceeds capacity (10): each team is guaranteed 5, excess queues/gets rejected. **This is a capacity limit of the given hardware, stated explicitly.**

### 1.3 Preventing unsafe retries

- Gateway retries **only** if nothing has been sent to the client: connection refused, `503` from backstop, or timeout **before the upstream response headers**. Max 1 retry, to a different replica, within the same lease.
- Once the first byte is forwarded to the client, the request is **non-retryable** at every layer: gateway sets a `streamed=true` flag; ingress/route retries are disabled (`haproxy.router.openshift.io/...` / `proxy-next-upstream off`); no service-mesh retries on this route.
- Clients send an `Idempotency-Key`; the gateway rejects a duplicate key that is still active (`409`) so a client-side retry cannot double-consume capacity.

### 1.4 Access controls, network restrictions, secret references

**Authentication / authorization**
- Gateway validates OIDC JWT (signature via cached JWKS from internal IdP, `iss`, `aud=inference-api`, `exp`). Team derived from `groups` claim; a caller in neither team → `403`; in both → must send `X-Team` and be a member.
- Gateway → model server: mTLS (service CA / mesh). Model server accepts only the gateway's identity.

**Kubernetes RBAC / service accounts**
- `model-server` SA: no API permissions, `automountServiceAccountToken: false`.
- `gateway` SA: `get/list/watch` on `endpointslices` in `inference` only.
- Argo CD: write access to `inference` namespace only (AppProject restricted). Humans: read-only in prod; changes only through the env repo.
- Pod security: `restricted` profile, non-root, read-only root FS, no privilege escalation, drop ALL capabilities.

**Network policies (default deny, ingress and egress)** — see `appendix/networkpolicy.yaml`
- ingress → gateway :8080
- gateway → model-server :8443, → Redis :6379, → IdP :443, → DNS
- model-server ← gateway only; model-server → S3 endpoint :443, DNS only. **No internet egress** from any pod (also enforced by cluster egress firewall).
- Prometheus → `/metrics` ports.

**Secret references (never values in Git)**
- `model-s3-readonly` — S3 read-only access key for `models/` prefix (ExternalSecret from the secret store).
- `redis-auth` — Redis password / TLS client cert for gateways.
- `registry-pull` — pull secret for internal registry.
- `gateway-tls`, mesh/service-CA certs — issued by cert-manager / service CA.

**Logging rules (data protection)**
- Gateway and model server log an **allowlist** of fields only: `request_id, team, client_id (hashed), replica, status, queue_ms, ttft_ms, duration_ms, tokens_in, tokens_out, error_code`.
- Request/response bodies never logged; `Authorization` header stripped; debug body logging compiled out / blocked by config validation in CI. Ingress access logs omit query strings.
- Traces carry no payload attributes. Core dumps disabled on model-server pods (could contain prompts).

---

## 2. Deployment and release

### 2.1 Release identity

A release is one file in the env repo, `releases/<env>.yaml` (`appendix/release-manifest.yaml`):

```
release: 2026.12.05-1
image:  registry.example.com/ai/model-server@sha256:<digest>
model:  llm-x / 3.2.0   (s3://models/llm-x/3.2.0/, SHA256SUMS digest sha256:<...>)
config: chart 1.8.0 + values hash sha256:<...>
compat: tested image <digest> × model 3.2.0 → pass (pipeline #1234)
```

Git tag on the env repo = release ID. Every pod carries these as labels/annotations and exports them as a `build_info` metric, so "what exactly is running" is answered from the cluster, not from memory.

### 2.2 Commit → running service

```
 Developer commit (app repo)
   │
   ▼ ───────────────────────── CI (GitLab) ─────────────────────────
 1. Lint, unit tests, Helm template + kubeconform, config policy check
    (no :latest, digest-pinned, no body logging flags)
 2. Build image → push to internal registry → record digest
 3. Image checks: Trivy/Grype CVE scan (block critical), SBOM (syft),
    sign with cosign (internal key)
 4. Model artifact (separate pipeline when a model version is published):
    upload to s3://models/<name>/<ver>/ (immutable), generate SHA256SUMS,
    sign SHA256SUMS with cosign
 5. Compatibility test on a GPU CI runner/test namespace:
    pull image by digest + model by version, verify checksums,
    load model, run golden prompts (non-sensitive synthetic data),
    check output schema + latency at 10 concurrent requests
    → writes result into compat matrix (image digest × model version)
 6. CI opens a Merge Request on the env repo: release manifest with
    digest + model version + values change
   │
   ▼ ───────────────────────── Approval ───────────────────────────
 7. Protected branch: MR requires compat=pass and 1 approver from
    the platform team + 1 from service owners (4-eyes). Merge = release.
   │
   ▼ ──────────────── Deployment controller (Argo CD, in-cluster) ──
 8. Argo CD detects the commit, renders Helm, verifies image signature
    (admission policy: Kyverno/Sigstore policy-controller rejects
    unsigned or non-digest images)
 9. Applies Deployment → Kubernetes rolling update (2.3)
10. Init container downloads + verifies model (sha256 + signature)
11. PostSync smoke Job: authenticated synthetic request through the
    gateway for each team; checks build_info labels match the manifest
12. Argo CD reports Healthy/Synced; release tag recorded
```

**CI owns:** build, test, scan, sign, compatibility proof, proposing the change. **The controller owns:** reconciling cluster to Git, enforcing signature/digest policy, the rollout itself, health checks, and drift correction. CI has **no** cluster credentials for prod.

### 2.3 One complete update (v1 → v2), all nodes healthy

Strategy: `maxSurge: 1`, `maxUnavailable: 0`, required anti-affinity (one pod per node). Capacity counts **ready, not draining** replicas.

| Step | Event | Ready replicas | Admission capacity | GPUs occupied |
|---|---|---|---|---|
| 0 | Steady state: v1-a (node1), v1-b (node2) | 2 (v1,v1) | 20 | 2 |
| 1 | Merge; Argo applies. Surge pod v2-a scheduled on node3 (only free GPU) | 2 | 20 | 3 |
| 2 | v2-a init: download (skipped if cached) + sha256 verify (~2–4 min), then model init 5 min; startupProbe allows up to 15 min | 2 | 20 | 3 |
| 3 | v2-a ready → added to endpoints, gateway starts assigning to it | 3 (v1,v1,v2) | 30* | 3 |
| 4 | Controller deletes v1-a: preStop calls `/admin/drain`, readiness fails, removed from endpoints; **no new admissions**; in-flight streams finish (≤ 60 s, grace 90 s) | 2 (v1,v2) | 20 | 3 (v1-a still draining) |
| 5 | v1-a exits; node1 GPU free. Surge pod v2-b scheduled on node1, init as step 2 | 2 | 20 | 3 |
| 6 | v2-b ready | 3 (v1,v2,v2) | 30* | 3 |
| 7 | v1-b drained (≤ 60 s) and terminated | 2 (v2,v2) | 20 | 3 → 2 |
| 8 | Done: v2 on node3 + node1; node2 becomes the spare | 2 | 20 | 2 |

\* C = 10 × ready, so it is briefly 30 while the surge replica is ready (it's real capacity). **Capacity never drops below 20, which is at least the peak of 16.** Mixed versions (v1/v2) serve different requests during steps 3–6; each admitted request stays on its replica (no mid-stream re-routing).

Total duration ≈ 2 × (7–10 min startup + 1 min drain) ≈ 16–22 min.

**Model startup:** handled by the init container (download + verify), then `startupProbe` (failureThreshold 90 × 10 s = 15 min) so liveness never kills a loading model; readiness only true when the model is loaded. A **pre-pull Job** (optional, run on MR merge before rollout) warms the new model into the cache on all three nodes, reducing each surge step to ~6–7 min and making failover fast.

**Active requests:** drain = stop admitting (readiness false + gateway stops assigning) → wait until active=0 or 75 s → exit. `terminationGracePeriodSeconds: 90` > 60 s max request + margin.

### 2.4 Conditions that stop the update

Because `maxUnavailable: 0`, a stalled update **never reduces serving capacity** — old pods keep serving.

| Stop condition | Detection | Effect |
|---|---|---|
| New pod not Ready within 20 min | `progressDeadlineSeconds: 1200` → `ProgressDeadlineExceeded` | Rollout halts, alert |
| Checksum/signature mismatch | Init container exits non-zero | Pod never starts; halts |
| Startup/readiness probe failures, CrashLoop | Probes | Halts |
| Smoke Job fails | Argo PostSync hook fails → app Degraded | Alert, auto-revert MR opened |
| New replica error rate > 2 % or p95 TTFT > target for 5 min | Prometheus alert by `version` label | Alert → revert |
| Fewer than 3 schedulable GPU nodes (node failure / maintenance) | Surge pod Pending | Halts automatically; **do not** force with maxUnavailable — capacity first |
| Image unsigned / not digest-pinned | Admission policy | Rejected before rollout |

(Upgrade path: Argo Rollouts with an AnalysisTemplate to automate the abort; plain Deployment is sufficient and simpler for 2 replicas.)

### 2.5 Return to the previous release

- **How:** `git revert` the release commit in the env repo (or MR "promote release N-1"). Argo CD syncs; the same surge-then-drain sequence runs in the reverse direction. Never `kubectl rollout undo` in prod (would drift from Git; Argo would revert it).
- **Why it is fast:** the node cache keeps the **current and previous model version** (eviction keeps N-1); previous image digest is still in the registry and usually on the node. Rollback per replica ≈ verify (1–2 min) + init 5 min; ≈ 7 min to first previous-version replica ready, ≈ 15 min to complete.
- **When it serves again:** the previous version serves traffic as soon as its first pod passes readiness (model loaded) and is in the endpoints — capacity is still ≥ 20 throughout because a bad new pod that never got ready was never in rotation, and old pods were never removed.
- **If the bad release is already fully rolled out** (problem found later): rollback runs the normal sequence; capacity stays 20 at every step.
- **Verify recovery:** (1) `build_info` on every pod matches release N-1 manifest; (2) smoke Job passes for both teams; (3) error rate and p95 TTFT back to baseline for 15 min; (4) admission metrics: no rejections at normal load; (5) Argo Synced/Healthy.

### 2.6 Offline installation (short)

Transfer the **same release** — no rebuilds:
- **Artifacts:** images by digest (model-server, gateway, Redis, init/downloader tool, smoke job) exported with `skopeo copy … oci-archive:`; model directory + `SHA256SUMS` + signature; Helm chart; env repo as `git bundle`; cosign public key; SBOMs; compat test result.
- **Runtime dependencies to have locally:** internal registry, S3, IdP (JWKS), Argo CD, cert issuance, Kyverno/policy controller, NTP, DNS. Model server runs with `HF_HUB_OFFLINE=1`, no telemetry, no external package fetch at startup.
- **Process:** build a signed bundle + manifest of checksums → approved transfer medium (data diode/removable media) → at the offline side verify bundle checksums and cosign signatures → push images to the local registry (same digests), upload model to local S3 (same path/version), push git bundle to local GitLab → Argo CD deploys the identical release manifest (only an env overlay for registry/S3 hostnames).

---

## 3. Configuration

See `appendix/model-server.yaml` (Helm version: `charts/inference-service`) (annotated). Key values:

| Setting | Value | Why |
|---|---|---|
| `replicas` | 2 | Normal capacity 20 ≥ peak 16; third GPU kept for surge/failover |
| Pod anti-affinity | required, `kubernetes.io/hostname` | One model per GPU node; failure takes out at most one replica |
| `nvidia.com/gpu` | request = limit = 1 | Whole GPU, no sharing |
| `maxSurge / maxUnavailable` | 1 / 0 | Uses the spare GPU; never drops below 2 ready |
| `progressDeadlineSeconds` | 1200 | Cold start ~10 min + margin |
| `startupProbe` | 10 s × 90 = 15 min | Model init 5 min + slack; protects loading from liveness |
| `readinessProbe` | 5 s, fail 2 | Remove draining/broken pods quickly from routing |
| `livenessProbe` | 10 s, fail 3, timeout 5 | Restart only a truly hung process; not tied to load |
| `terminationGracePeriodSeconds` | 90 | 60 s max request + drain margin |
| `MAX_CONCURRENT` | 10 | Measured limit; backstop to gateway admission |
| Toleration `node.kubernetes.io/unreachable` | 30 s | Faster failover than default 300 s |
| Image | `@sha256:` digest | Immutable, signature-verified |
| Model | `MODEL_VERSION=3.2.0` + `MODEL_SHA256SUMS_DIGEST` | Exact artifact pinned and verified |

---

## 4. Unfinished / would do next (stopped at time box)

- Admission Lua scripts are specified as behaviour, not implemented; need a property test proving "entitlement restored within one request lifetime".
- Redis failover semantics (lease double-counting during Sentinel failover) — mitigated by model-server backstop, not formally analysed.
- Load test to confirm the 30 s queue wait and 10/team queue size against real arrival patterns.
- Cache eviction job for old model versions (keep N and N-1) and the optional pre-pull Job manifest are described but not written.
- Argo Rollouts automated analysis as an alternative to manual revert.
