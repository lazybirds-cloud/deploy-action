# deploy-action

Reusable GitHub Action **and** agent skill to deploy apps to
[LazyHost](https://portal.lazybirds.cloud) (LazyBirds hosting).

Deploy a **PocketBase** or **Next.js** app straight from your repository:
CI packs the project, sends it to the portal, the platform builds it
(validating hooks/migrations with a boot-check) and publishes it with
zero-downtime rollback available.

## Usage

```yaml
name: Deploy
on:
  push:
    branches: [main]
jobs:
  deploy:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
      - uses: lazybirds-cloud/deploy-action@main
        with:
          token: ${{ secrets.LAZYBIRDS_TOKEN }}
          deployment_id: ${{ secrets.LAZYBIRDS_DEPLOYMENT_ID }}
```

First deploy (creates the deployment): pass `app_slug: pocketbase`
(or `nextjs`) and `secret_env` (e.g. `PB_SUPERUSER_*`), then store the
returned `deployment_id` as the repo secret `LAZYBIRDS_DEPLOYMENT_ID`.

### Inputs

| Input | Required | Description |
|---|---|---|
| `token` | ✅ | PAT with the `deployments.write` capability — `mcp.read` recommended (`build: portal` polls the `get_build` tool; `build: github` polls the REST status endpoint, so read is optional there) |
| `deployment_id` | — | Deployment UUID for updates (portal URL) |
| `build` | — | `portal` (default) or `github` — see [Build modes](#build-modes) |
| `app_slug` | 1st deploy | `pocketbase` / `nextjs` |
| `secret_env` / `env` | — | JSON objects (`{"KEY":"value"}`) |
| `source_dir` | — | Project directory (default `.`) |
| `excludes` | — | Extra zip excludes (gitignore-style) |
| `root_dir` | — | Monorepo subfolder |
| `portal_url` | — | Default `https://portal.lazybirds.cloud` |
| `wait_minutes` | — | Build wait (default 15) |

### Outputs

`deployment_id`, `build_id`, `build_status`, `url`.

## Build modes

`build: portal` (the default) — everything as before: the action zips the
source and sends it through the portal MCP (`create_deployment` /
`upload_deployment_version`); LazyHost builds the project (installs deps,
`next build`, PocketBase boot-check) and publishes it.

`build: github` — artifact-first: the app is built **on the runner** and the
resulting artifact is uploaded via REST to
`POST /builds/artifact-upload/<deployment_id>/` (PAT bearer, cap 95 MB — the
portal answers `202 {deployment_id, build_id}` and builds/publishes it; no
source zip flows through the MCP). What goes into the artifact depends on the
kind, detected from the project directory:

- **PocketBase** — the artifact is just your `pb_hooks/`, `pb_migrations/` and
  `pb_public/` directories, tarred (the official pb binary is injected by
  LazyHost with the platform's version/arch — don't ship one).
- **Next.js** — `pack/nextjs.sh` installs dependencies (npm ci / pnpm
  --frozen-lockfile / yarn), runs the build and packs the standalone output
  with `lazyhost.js` at the artifact root (the same contract the portal build
  produces; the runtime runs `node lazyhost.js`). Static exports (`out/`) are
  not supported with `build: github` in v1 — the portal's static server is
  injected on its side; use `build: portal` for those.
- **First deploy**: only PocketBase can start with `build: github` (the
  deployment is created blank via MCP, then the artifact is uploaded). A
  Next.js app needs its first deploy with `build: portal` (so env vars,
  resources and the deployment are set up) — after that, switch to
  `build: github`.

### PocketBase — updates with build: github

```yaml
- uses: lazybirds-cloud/deploy-action@main
  with:
    token: ${{ secrets.LAZYBIRDS_TOKEN }}
    deployment_id: ${{ secrets.LAZYBIRDS_DEPLOYMENT_ID }}
    build: github
```

### Next.js — updates with build: github (after the first deploy via portal)

```yaml
- uses: lazybirds-cloud/deploy-action@main
  with:
    token: ${{ secrets.LAZYBIRDS_TOKEN }}
    deployment_id: ${{ secrets.LAZYBIRDS_DEPLOYMENT_ID }}
    build: github
```

## One-time setup

1. Create your account at the portal and ask an admin for the feature flag
   (`pocketbase-proprio` / `nextjs-proprio`).
2. **Chaves de integração** → Nova chave → mark **Implantações**
   (`deployments.write`) → copy the PAT (shown once) → repo secret
   `LAZYBIRDS_TOKEN`. **Leitura** (`mcp.read`) stays recommended: the poll of
   `build: portal` uses the MCP `get_build` tool, which requires read. The poll
   of `build: github` uses the REST status endpoint instead
   (`GET /builds/artifact-status/<build_id>/`), which accepts a
   `deployments.write`-only PAT — Cloudflare challenges `/mcp/` from GitHub
   runner IPs (403 HTML), so the REST route keeps the poll working there.
3. First deploy creates the app and prints the `deployment_id` → save it as
   `LAZYBIRDS_DEPLOYMENT_ID`.

## Agent skill

Agents (Hermes, Claude Code, …) can load the same flow as a skill:
`skills/lazyhost-deploy/SKILL.md` — install it with your skills manager
(source: this repository) or copy the folder into your profile's skills
directory.

## How it works

The action talks to the portal MCP API (`/mcp/`, JSON-RPC 2.0, PAT bearer):
`create_deployment` / `upload_deployment_version` → the platform builds the
project in a sandboxed Job (install, `next build`, PocketBase boot-check)
→ the release is published. Builds are billed-free; the running app is
billed hourly (see the rate card). Full history and rollback live in the
portal (Builds tab).
