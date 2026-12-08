# Cheat Sheet — AI Inference Service

## The core idea
**3 GPUs (kitchens), 1 model each, 10 requests each. Keep 2 working (20 slots ≥ 16 peak). Third = spare for updates and failures.**

## Key numbers
| What | Value | Why |
|---|---|---|
| Normal capacity | 2 × 10 = **20** | ≥ 16 peak |
| After node failure | **10** (5 per team) | Hardware limit, say it openly |
| Team entitlement | **half** of capacity | Borrow unused instantly |
| Queue | **10** per team, **30 s** max wait | Then 429 / 503 + Retry-After |
| Max request | **60 s** | Borrowed slots return within 1 min |
| Grace period | **90 s** | 60 s request + margin |
| Startup | cold ~**10 min**, cached ~**7 min** | Download + verify + 5 min init |
| Update deadline | **20 min** | Then update halts |
| Node-dead reaction | **30 s** (default 300 s) | Faster failover |

## Architecture (request path)
Client → **badge check** (OIDC JWT, team from group) → **gateway** ×3 → **shared whiteboard** (Redis: who's using what, atomic) → **least-busy model server** (mTLS) → model from **local cache**, verified from S3.
- Limits hold with many gateways because **state is in Redis, not the gateways**. Leases expire if a gateway dies.
- Backstop: each model server refuses an 11th request.
- Freed slot → team **furthest below its half**. No killing requests.

## End-to-end flow
**Getting ready:** Git release card → Argo CD → Kubernetes places 2 pods (1 per GPU node) → pull signed image from registry → init container downloads model from S3 to local cache + checks every file → model loads (~5 min) → "ready" → gateways see 20 slots.

**One request:**
1. App sends HTTPS + token → **Ingress**
2. → any **Gateway** checks token with the identity provider → Team A/B (else 403)
3. Gateway asks **Redis**: admit / wait in line (10, 30 s) / reject (429/503)
4. Admitted → **least busy model server** over mTLS (it refuses an 11th request)
5. Answer streams back: model server → gateway → app (same server till done, ≤60 s)
6. Done → slot released → goes to the team furthest below its half
7. Logs: metadata only, no content

> **In short:** "The request comes through the ingress to any gateway. The gateway checks the token to find the team, asks Redis whether the team can go, and sends admitted requests over mTLS to the least busy model server. The answer streams back. When a request finishes, its slot goes to the team furthest below its half. The model comes from S3 through a verified local cache, and nothing leaves the cluster or reaches the logs."

## Failures
- **Node dies:** its active requests lost (error event, client resends); **queued requests survive**; spare takes over in ~7 min.
- **Retry rule:** only **before the first byte** is sent. After streaming starts: never.
- **Redis down:** each gateway uses a fixed share; model server cap still protects.

## Security
OIDC at gateway · mTLS inside · default-deny network · **no internet** · secrets from secret store (references only) · logs = metadata only, **never prompts/answers** · non-root, no API token.

## Release
**CI proves → humans approve → Argo applies.**
CI: build, scan, SBOM, sign, **compat test (image × model on GPU)**, opens MR. → 2 approvers. → Argo CD syncs, rejects unsigned images, rolls out, smoke test.
**Release = image digest + model version + config hash, in Git.**

## Update (surge first, drain second)
| Step | Ready | GPUs |
|---|---|---|
| Start | 2 | 2 |
| New pod loading on spare | 2 | 3 |
| New ready | 3 | 3 |
| Old drains (≤60 s) | 2 | 3 |
| 2nd new loading / ready | 2 → 3 | 3 |
| Last old drains, done | 2 | 2 |
**Never below 20 slots. A stalled update costs zero capacity.**

**Stops on:** not ready in 20 min · bad checksum · probe failures · smoke test fails · errors/latency up · no spare GPU.
**Rollback:** `git revert` → same sequence backwards → old model still cached → serving in ~7 min. Verify: version labels, smoke test, metrics normal 15 min.

## Config values to point at
`replicas: 2` · anti-affinity per node · `nvidia.com/gpu: 1` · `maxSurge 1 / maxUnavailable 0` · init container: signed checksums → download → verify every file · startup 15 min / readiness 5 s / liveness 10 s · `terminationGracePeriodSeconds: 90` + drain · image **@sha256 digest** · credentials via `secretKeyRef`.

## Offline
Same bits, not rebuilt: images (OCI archives), model + signed checksums, chart, git bundle, public key → verify → import → Argo deploys. Only hostnames differ.

## Known weak spots
Peak not met with one node down · Redis admission logic not implemented/tested · queue sizes need load testing.

## Three things
1. **Two working, one spare.**  2. **New in first, old out second.**  3. **Retry only before the first byte.**
