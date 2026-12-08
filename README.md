# Secure LLM Inference Platform — Design

Reference design and template project for deploying secure, GPU-backed LLM inference on
Kubernetes/OpenShift with GitOps: team-based admission control, zero-capacity-loss updates,
signed and pinned releases, and offline (air-gapped) installation.

> **Status:** design template. Manifests and pipeline are illustrative and **not executed or tested**.
> Application commands and endpoints are marked `ASSUMPTION`. Digests are placeholders.
> Hostnames (`*.example.com`) are placeholders. `.gitlab-ci.yml` is a reference pipeline
> (GitLab syntax); it does not run on GitHub.

## License

[MIT](LICENSE)

## Design in one paragraph

3 GPU nodes, one model replica per GPU, 10 active requests per replica. Two replicas serve
(20 slots ≥ 16 peak); the third GPU is spare for surge updates and failover. Stateless gateways
authenticate callers (OIDC/JWT), enforce per-team entitlement + borrowing through a shared
Redis slot counter, and stream requests over mTLS to the least-busy replica. Releases are
`image digest + model version + config hash` in Git; CI proves, humans approve, Argo CD applies.

## Repository layout

```
.
├── .gitlab-ci.yml                     # CI: validate, build, scan/sign, GPU compat test, propose release MR
├── charts/inference-service/          # Helm chart
│   ├── values.yaml                    # defaults (replicas, probes, admission limits)
│   └── templates/
│       ├── model-server.yaml          # Deployment, Service, PDB, GPU quota
│       ├── gateway.yaml               # Deployment, Service, RBAC
│       ├── configmap.yaml             # model-server + gateway config (admission, logging allowlist)
│       ├── networkpolicy.yaml         # default deny + explicit allows
│       ├── externalsecrets.yaml       # credential references only
│       └── smoke-test-job.yaml        # Argo CD PostSync check
├── gitops/
│   ├── argocd/                        # AppProject + Applications (prod, offline)
│   └── environments/
│       ├── prod/values.yaml           # environment settings
│       ├── prod/release.yaml          # RELEASE MANIFEST (written by CI, merged via MR)
│       └── offline/values.yaml        # offline hostnames only
├── ci/scripts/
│   ├── fetch-model.sh                 # init container: download + verify model
│   └── check-config-policy.sh         # CI policy: digests only, no body logging, no plain Secrets
└── docs/
    ├── presentation.md                # full design (architecture, release, config)
    ├── architecture-simple.md|.html   # simplified diagram
    ├── cheat-sheet.md                 # one-page summary
    ├── glossary.md                    # terms explained
    └── appendix/                      # flat (non-Helm) YAML examples
```

## Release flow

```
commit → CI: lint · schema · policy · secret scan → build images → scan · SBOM · sign
       → verify signed model checksums → GPU compat test (image × model)
       → MR updating gitops/environments/prod/release.yaml
       → approvals (platform + service owner) → merge + tag
       → Argo CD sync → rolling update (maxSurge 1 / maxUnavailable 0) → PostSync smoke test
```

Rollback: `git revert` the release commit; Argo CD rolls back with the same capacity-safe sequence.

## Not included (out of scope)

Application code (model server, gateway, admission Lua scripts), Containerfiles under `images/`,
compat test harness, Redis deployment, cluster/Argo CD installation.

## Key assumptions

See `docs/presentation.md` section 0.
