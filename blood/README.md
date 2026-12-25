# Ramen — Blood 0.0.22 workspace

Native desktop rewrite of Ramen (`Ramen.app` via `pkg/ui`) with the same
SQLite store, four provider adapters, MCP delegation, and mobile HTTP/SSE API.

## Package DAG

```text
blood/
  workspace.blood      # members + toolchain + external package grants
  types/               # Wave 0 — frozen domain/wire types, Provider trait, EngineCommand/Event
  store/               # Wave 1 — SQLite, 13 migrations, threads/messages/handoff/queues/prefs/usage
  provider_acp/        # Wave 1 — Antigravity (agy) + Claude Code through ACP stdio JSON-RPC
  provider_codex/      # Wave 1 — Codex CLI app-server adapter + rollout recovery
  provider_opencode/   # Wave 1 — OpenCode v2 HTTP/SSE client + auto-spawn
  workspace_ops/       # Wave 1 — git/worktrees/diff/actions, checkpoints, image/path security
  mobile/              # Wave 1 — Tailscale/LAN manager, QR generator, pairing/token auth
  engine/              # Wave 2 — orchestrator, turn lifecycle, delegation/wake, queue, /mcp
  httpapi/             # Wave 2 — REST/SSE/mobile server + embedded web/ assets
  app/                 # Wave 2 — native pkg/ui macOS app (swappable view layer)
  cmd/                 # Wave 3 — CLI flags/env, lock, shutdown, desktop/headless entrypoints
```

Dependency rules (strict acyclic DAG):

- `types` depends only on `std`.
- Wave 1 packages depend only on `types` plus Blood `std`/`pkg/*`; no cross-package dependencies.
- `engine` depends on `types` + all Wave 1 packages.
- `httpapi` depends on `types` + `engine` + `mobile` + `workspace_ops` + `pkg/http`.
- `app` depends only on `types` + `engine` + `pkg/ui`, `ui.desktop`, `md`, `syntax`, `diff`, `fuzzy`, `image`.
- `cmd` wires everything together.

## Frozen contracts

All shared types, JSON wire shapes, the `Provider` trait, and the
`EngineCommand` / `EngineEvent` boundary live in `blood/types/`. Do not edit
existing Go files under `cmd/`, `internal/`, `web/`, or `e2e/`.

## Commands

```sh
BLOOD_TOOLCHAIN=0.0.22 ~/.blood/bin/blood check
BLOOD_TOOLCHAIN=0.0.22 ~/.blood/bin/blood lint
BLOOD_TOOLCHAIN=0.0.22 ~/.blood/bin/blood test
```

Never run two `blood` commands in the same package concurrently. `package.lock`
pins the external `pkg/*` dependencies for the workspace.
