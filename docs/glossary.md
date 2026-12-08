# Glossary — Terms Used in the Design

## Security and identity

| Term | Simple meaning | In this design |
|---|---|---|
| **HTTPS** | Web traffic (HTTP) with encryption | Apps talk to the cluster only over HTTPS |
| **TLS** | The encryption under HTTPS: encrypts data + proves server identity with a certificate | Used on every connection |
| **TLS termination** | Where the encrypted connection is unwrapped | At the ingress (front door) |
| **Certificate** | Digital ID card for a server, signed by a trusted issuer | Issued by cert-manager / service CA |
| **mTLS (mutual TLS)** | **Both** sides show ID cards | Gateway ⇄ model server; model server accepts only gateways |
| **Identity provider (IdP)** | Central login system (Keycloak, Azure AD, Okta) | Issues tokens with team groups |
| **OIDC (OpenID Connect)** | Standard way to log in with an IdP and get a token | Apps get JWTs via OIDC |
| **JWT (JSON Web Token)**, "jot" | Signed digital badge: who you are, groups, audience, expiry, signature | Sent as `Authorization: Bearer <token>`; gateway verifies it and reads the team |
| **JWKS** | IdP's public keys for checking JWT signatures | Gateway caches them, no IdP call per request |
| **Bearer token** | "Whoever holds it gets in" | Only over HTTPS, never logged |
| **401 / 403** | 401 = don't know who you are; 403 = known but not allowed | 403 if not in Team A/B |
| **RBAC** | Kubernetes permissions: who can do what | Model server: none; gateway: read ready-pod list only |
| **Service account (SA)** | Identity for a program, not a person | `model-server`, `gateway` |
| **Secret** | Kubernetes object holding a password/key | S3 key, Redis password, pull secret |
| **Secret store (Vault)** | The safe where real passwords live | Source of all credentials |
| **ExternalSecret** | Copies a password from the safe into Kubernetes | Git holds only references |
| **NetworkPolicy** | Firewall rules inside Kubernetes | Default deny + explicit allows |
| **Ingress / egress traffic** | Into a pod / out of a pod | No internet egress |

## Kubernetes basics

| Term | Simple meaning | In this design |
|---|---|---|
| **Kubernetes / OpenShift** | Runs containers across machines; OpenShift = Red Hat's version | The cluster |
| **Node** | One machine | 3 GPU nodes, 1 GPU each |
| **Image / container** | Packaged program / running copy of it | Model server, gateway |
| **Pod** | Smallest unit Kubernetes runs | 1 model-server pod = 1 GPU |
| **Replica** | A copy of a pod | 2 model servers, 3 gateways |
| **Deployment** | "Keep N replicas running" + handles updates | Model server Deployment |
| **Init container** | Runs before the main container, must succeed | Downloads + verifies the model |
| **Ingress (component) / Route** | Front door for outside traffic (Route on OpenShift) | TLS termination |
| **Service / EndpointSlice** | Fixed address for pods / live list of ready pods | Gateways watch it to know capacity |
| **Startup probe** | "Finished starting?" | 15 min budget for model load |
| **Readiness probe** | "Can it take requests now?" | False while loading or draining |
| **Liveness probe** | "Still alive?" → restart if not | Only for hung process |
| **preStop / drain** | Command before stop / stop new work, finish current | Calls `/admin/drain` |
| **Termination grace period** | Time allowed before force-stop | 90 s |
| **maxSurge / maxUnavailable** | Extra pods allowed / pods allowed missing during update | 1 / 0 |
| **Anti-affinity** | "Don't put these together" | One model server per node |
| **Taint / toleration** | Node "keep out" mark / pod's permission | GPU nodes only for GPU pods |
| **PodDisruptionBudget (PDB)** | Limit on planned pod stops | minAvailable 1 |
| **ResourceQuota** | Max resources per namespace | 3 GPUs |
| **Namespace** | Separate area in the cluster | `inference` |
| **hostPath** | Node's own disk folder mounted into a pod | Model cache |
| **GPU / device plugin** | AI processor / lets Kubernetes hand out GPUs | `nvidia.com/gpu: 1` |

## Release and delivery

| Term | Simple meaning | In this design |
|---|---|---|
| **CI** | Automatic build + test on every change | GitLab CI |
| **GitOps** | Git is the truth; a controller makes the cluster match | Env repo |
| **Argo CD** | The GitOps controller | Applies releases |
| **MR (Merge Request)** | Proposed change for review | Release = merged MR |
| **Registry** | Storage for images | Internal registry |
| **Digest (`sha256:…`)** | Unchangeable fingerprint of an image (tags can move) | Deploy by digest only |
| **Checksum / SHA256** | Fingerprint of a file | Verifies the 30 GB model |
| **Signing / cosign** | Digital signature proving origin + no changes | Images and model checksums |
| **SBOM** | Ingredients list of an image | Produced in CI |
| **CVE scan (Trivy/Grype)** | Checks for known security holes | Blocks critical CVEs |
| **Admission policy (Kyverno)** | Cluster gatekeeper | Rejects unsigned / non-digest images |
| **Helm / chart** | Kubernetes templating / package of templates | Model server chart |
| **Smoke test** | Quick "does it basically work?" | PostSync Job after deploy |
| **Rollback / git revert** | Go back to previous release / undo a commit | How we roll back |
| **Release manifest** | File listing exact image, model, config | `releases/prod.yaml` |

## Traffic and capacity

| Term | Simple meaning | In this design |
|---|---|---|
| **Gateway** | Front desk: checks tokens, team limits, queue, picks server | 3 replicas |
| **Stateless** | No memory between requests | Gateways |
| **Redis** | Fast in-memory database | Shared slot counter |
| **Sentinel** | Redis high availability (3 copies, auto switch) | Redis ×3 |
| **Lua script (atomic)** | Runs inside Redis all at once, no races | admit / release / renew |
| **Lease / TTL** | Temporary claim / expiry time | 90 s, renewed every 15 s |
| **Admission** | Decide: start now, wait, or reject | In gateway via Redis |
| **Entitlement / borrowing** | Guaranteed half / use the other half when idle | floor(capacity / 2) |
| **Queue** | Waiting line | 10 per team, 30 s max |
| **429 / 503 / Retry-After** | Queue full / no capacity or timed out / wait N seconds | Sent before streaming |
| **Streaming / SSE** | Answer sent piece by piece | Up to 60 s per request |
| **First byte / TTFT** | Answer starts arriving / time to first word | No retry after first byte |
| **Idempotency key** | Unique ID so a duplicate isn't run twice | Client sends it |
| **Backstop** | Last safety limit | Model server refuses 11th request |
| **p95 latency** | 95% of requests are faster than this | Stop/rollback signal |

## Storage and offline

| Term | Simple meaning | In this design |
|---|---|---|
| **S3 (S3-compatible)** | Object storage (files in buckets) | Internal, model files |
| **Cache** | Nearby local copy for speed | Model on each node's disk (current + previous) |
| **OCI archive / skopeo** | Image saved as one file / tool to copy it | Offline transfer |
| **git bundle** | Git repo packed into one file | Offline transfer |
| **Air-gapped / offline** | No internet connection | Second installation |
| **`HF_HUB_OFFLINE=1`** | Stops AI libraries downloading from the internet | Set on model server |
| **Prometheus / metrics** | Monitoring system / numbers like counts and latency | Alerts, rollout checks |

## One request, using the terms

The app gets a **JWT** from the **IdP** via **OIDC** → sends it over **HTTPS** (**TLS**) → **ingress** → **gateway** checks the JWT with cached **JWKS** → asks **Redis** for a **lease** (**atomic Lua script**) → sends over **mTLS** to a pod that passed its **readiness probe** → answer **streams** back (**SSE**) → lease released.
