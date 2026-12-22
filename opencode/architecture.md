# Architecture

## System Overview

This is a **single-user NixOS infrastructure** designed for autonomous operation.
The system is declarative, self-healing, and remotely controllable via Telegram.

```
┌─────────────────────────────────────────────────────┐
│                    User (ivali)                      │
│              Telegram Bot / SSH / GNOME             │
└──────────────────────┬──────────────────────────────┘
                       │
┌──────────────────────▼──────────────────────────────┐
│                 NixOS System                         │
│  ┌──────────┐  ┌──────────┐  ┌──────────────────┐  │
│  │ Home     │  │ Desktop  │  │ Developer        │  │
│  │ Manager  │  │ GNOME   │  │ Go/Node/Python   │  │
│  └──────────┘  └──────────┘  └──────────────────┘  │
│  ┌──────────┐  ┌──────────┐  ┌──────────────────┐  │
│  │ Security │  │ Boot     │  │ Networking       │  │
│  │ SOPS/age │  │ systemd  │  │ NetworkManager   │  │
│  │ Tailscale│  │ boot     │  │ DNS              │  │
│  └──────────┘  └──────────┘  └──────────────────┘  │
│  ┌──────────────────────────────────────────────┐  │
│  │           Observability Stack                 │  │
│  │  Prometheus → Grafana ← Loki ← Alloy         │  │
│  │                   ↑                           │  │
│  │               Falco (runtime security)        │  │
│  └──────────────────────────────────────────────┘  │
│  ┌──────────────────────────────────────────────┐  │
│  │           Recovery & Self-Heal                 │  │
│  │  deployment-health → gitops-reconciler         │  │
│  │  self-heal → rollback                         │  │
│  └──────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

## Core Principles

1. **Declarative** — Every configuration is a Nix expression. No imperative state.
2. **Self-Healing** — Health checks detect drift and trigger reconciliation.
3. **GitOps** — Git is the source of truth. Push to deploy.
4. **Zero-Touch** — Automatic updates, health monitoring, rollback on failure.

## Module System

### Auto-Import

`configuration.nix` lists every NixOS domain module explicitly. A new
top-level directory does not become active just because it has a
`default.nix`; it must be added to the list (and to
`architecture/domains.yaml`). Inside a domain, `lib/auto-imports.nix` still
imports that domain's own sub-modules.

```
configuration.nix
  └── imports: ./desktop, ./packages/system, ./automation, ./boot, ...
               (explicit list; the prague-only flake check rejects
                directory-listing discovery here)
```

### Host Composition

Prague is the only host. `flake.nix` defines `nixosConfigurations.prague`
directly from:

- `hosts/prague.nix` — the host spec (identity), passed as `hostSpec`
- `hosts/prague/hardware-configuration.nix` — the physical machine; no fallback
- `hosts/prague/profile.nix` — capabilities driven by the spec: host
  identity, sudo rules, Git system config, SOPS secrets, GitLab Runner,
  Tailscale, SSH

## Data Flow

### Deployment Flow
```
git push (GitLab, source of truth) → GitHub mirror → GitHub Actions validate
  → posts status to GitLab → GitOps reconciler: pull → flake check → build
  → nixos-rebuild switch → health check
```

### Self-Heal Flow
```
deployment-health timer (5min) → detect failure → gitops-reconciler
```

### Rollback Flow
```
health check fail → rollback to previous generation → notify via Telegram
```

### Reconciliation Flow
```
gitops-reconcile timer (15min) → git pull → nix flake check → rebuild → health
```

## Security Model

- **Secrets**: SOPS with age encryption, decrypted at runtime to `/run/secrets/`
- **Network**: Tailscale-only SSH, nftables firewall (default deny)
- **Kernel**: Hardened (slab_nomerge, init_on_alloc, pti=on, etc.)
- **Runtime**: Falco detects suspicious system calls
- **Access**: SSH key-only auth, no password login
