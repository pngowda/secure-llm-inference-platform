# Simplified Architecture Diagram

Open the preview with **Ctrl+Shift+V** (or right-click the file tab → "Open Preview").

```mermaid
flowchart LR
  APP["Team A / Team B apps"]
  IDP["Identity provider"]

  subgraph CLUSTER["On-prem cluster - no internet access"]
    ING["Ingress - HTTPS"]
    GW["Gateway x3<br/>check token, team limits, queue"]
    RED[("Redis<br/>shared slot counter")]
    M1["Model server 1<br/>GPU, 10 slots"]
    M2["Model server 2<br/>GPU, 10 slots"]
    M3["Spare GPU<br/>updates / failover"]
  end

  S3[("Internal S3<br/>model files")]
  REG[("Registry<br/>images")]
  GIT[("GitLab + Argo CD<br/>release cards")]

  APP -->|"1. request + token"| ING
  ING --> GW
  GW -.->|"2. verify token"| IDP
  GW <-->|"3. admit / wait / reject"| RED
  GW -->|"4. mTLS, streaming"| M1
  GW -->|"4. mTLS, streaming"| M2
  S3 -.->|"model, verified"| M1
  S3 -.-> M2
  S3 -.-> M3
  REG -.->|"signed image"| M1
  GIT -.->|"deploys"| GW
```

**How to read it:** solid arrows = a request, numbered in order. Dotted arrows = setup and deployment.

## Text version (for slides without Mermaid)

```
                    Identity provider
                          ▲ 2. verify token
                          │
 Team apps ──1──▶ Ingress ──▶ Gateway x3 ◀──3──▶ Redis (slot counter)
                               │
                               │ 4. mTLS, streaming
                     ┌─────────┴─────────┐
                     ▼                   ▼
            ┌──────────────┐   ┌──────────────┐   ┌──────────────┐
            │ Model srv 1  │   │ Model srv 2  │   │  Spare GPU   │
            │ GPU, 10 slots│   │ GPU, 10 slots│   │ update/fail  │
            └──────▲───────┘   └──────▲───────┘   └──────▲───────┘
                   └──────── S3 (model) + Registry (image) ┘
 ───────────────── on-prem cluster, no internet ──────────────────
                 GitLab + Argo CD deploy everything
```
