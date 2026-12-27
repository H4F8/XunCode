# XunCode Plugin Marketplace Backend (Rust on Vercel)

Rust rewrite of the marketplace backend (formerly the Node serverless gateway
in `market/api/*.js`). One `axum` router runs as a single **Vercel Function**
through the official Rust runtime (`vercel_runtime` 2.x) and serves both the
JSON API and the marketplace website.

Deployment URL: <https://xuncode-market.vercel.app>

## Endpoints

All endpoints keep the exact same paths and payloads used by the XunCode app
and the web UI:

| Method | Path | Purpose |
|--------|------|---------|
| GET | `/api/plugins/list?q=…` | Approved plugins, sorted by rating |
| GET | `/api/plugins/info?id=…` | Single plugin detail |
| GET | `/api/plugins/review?id=…` | Reviews for a plugin |
| GET | `/api/plugins/reviews?id=…` | Alias of `review` (legacy clients) |
| POST | `/api/plugins/review` | Add or update a review |
| POST | `/api/plugins/download` | Increment download counter (deduped per token) |
| POST | `/api/admin/submit` | Submit a GitHub repo for moderation |
| GET | `/api/admin/pending` | Pending submissions (admin) |
| POST | `/api/admin/approve` | Approve a pending submission (admin) |
| POST | `/api/admin/reject` | Reject a pending submission (admin) |
| GET | `/api/admin/ping` | Health/auth/config + collection sizes |
| GET | `/api/ideas/list` | Feature ideas (newest first) |
| POST | `/api/ideas/submit` | Add an idea (GitHub session, 90-day account age, cooldown) |
| POST | `/api/ideas/delete` | Delete an idea (admin) |
| POST | `/api/reports/submit` | Bug report from the app (GitHub session, cooldown) |
| GET/POST | `/api/reports/list` | List bug reports (admin) |
| POST | `/api/reports/delete` | Delete a bug report (admin) |
| GET | `/api/auth/start` | Start GitHub OAuth login (website) |
| GET | `/api/auth/callback` | OAuth callback → signed session in `#auth=…` |
| POST | `/api/auth/me` | Validate a signed session token |
| GET | `/health` | Service health (`{"ok":true}`) |
| GET | `/` , `/admin` | Marketplace website (`public/index.html`, embedded in the binary) |

Admin auth accepts either `x-admin-key` / `adminKey` (matching
`ADMIN_API_KEY`) or a GitHub session (`x-gh-token` / `ghToken` — signed session
token or raw GitHub access token) whose login is in `ADMIN_GITHUB_LOGINS`
(default `H4F8`).

## Vercel deployment

The Vercel project uses **`market/` as its Root Directory**. Deployments are
published automatically by the **Build XunCode Market Backend** GitHub Actions
workflow (`.github/workflows/market.yml`): on every push to `main` it runs
tests, builds the Rust function with `vercel build`, and uploads the prebuilt
output with `vercel deploy --prebuilt --prod`.

Add these repository secrets (Settings → Secrets and variables → Actions):

| Secret | Where to get it |
|--------|-----------------|
| `VERCEL_TOKEN` | Vercel → Account Settings → Tokens |
| `VERCEL_ORG_ID` | Vercel project → Settings → General → Team ID |
| `VERCEL_PROJECT_ID` | Vercel project → Settings → General → Project ID |

If `VERCEL_TOKEN` is not set, the deploy step is skipped and only tests/build
run.

- `vercel.json` rewrites every request to `/api/axum`.
- `api/axum.rs` is the Vercel Function entrypoint (`[[bin]] name = "axum"` in
  `Cargo.toml`). It wraps the shared axum router with `VercelLayer`.
- `src/lib.rs` holds the router, handlers (`src/handlers.rs`), auth
  (`src/auth.rs`) and storage (`src/store.rs`); `src/main.rs` is a standalone
  binary for local development or Docker.
- `public/index.html` and the seed arrays in `data/` are compiled into the
  binary with `include_str!`, so the function needs no writable filesystem.
- Production persistence uses **Upstash Redis REST**. Set these environment
  variables in the Vercel project (Production + Preview):

| Variable | Description |
|----------|-------------|
| `UPSTASH_REDIS_REST_URL`, `UPSTASH_REDIS_REST_TOKEN` | Upstash Redis REST — enables Redis storage |
| `UPSTASH_KEY_PREFIX` | Redis key prefix (default `xuncode-market`) |
| `ADMIN_API_KEY` | Classic admin key |
| `AUTH_SECRET` | HMAC secret for signed sessions (falls back to `ADMIN_API_KEY`) |
| `ADMIN_GITHUB_LOGINS` | Comma-separated admin logins (default `H4F8`) |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | GitHub OAuth App for website login |
| `IDEA_COOLDOWN_MIN` | Per-login idea cooldown in minutes (default `10`) |
| `REPORT_COOLDOWN_MIN` | Per-login report cooldown in minutes (default `3`) |

GitHub OAuth App callback URL:
`https://xuncode-market.vercel.app/api/auth/callback`.

### Storage

- **Redis mode** (`UPSTASH_REDIS_REST_URL` + `UPSTASH_REDIS_REST_TOKEN`, used
  on Vercel): whole collections are stored as single JSON values under
  `<prefix>:<file>`, gzip-compressed as `gz:<base64>` when smaller.
  Values written by the old Node backend as `br:<base64>` are decoded
  transparently. On a Redis miss arrays are seeded from the embedded `data/*.json`.
- **Local mode** (default when Redis is not configured): collections are
  JSON files under `MARKET_DATA_DIR` (`plugins.json`, `pending.json`,
  `ideas.json`, `reports.json`, `reviews/<pluginId>.json`,
  `downloads/<pluginId>.json`).

## Local development

```sh
cd market
cargo test
cargo run --release          # http://localhost:8080, local JSON files in data/
```

Optional variables: `HOST` (default `0.0.0.0`), `PORT` (default `8080`),
`MARKET_DATA_DIR` (default `data`). Tests and builds also run in GitHub
Actions (`.github/workflows/market.yml`).

## Docker (optional self-hosting)

```sh
cd market
docker build -t xuncode-market .
docker run -p 8080:8080 \
  -e ADMIN_API_KEY=secret \
  -e GITHUB_CLIENT_ID=... -e GITHUB_CLIENT_SECRET=... \
  -e UPSTASH_REDIS_REST_URL=... -e UPSTASH_REDIS_REST_TOKEN=... \
  xuncode-market
```

## Data layout

```
data/
├── plugins.json            # Approved plugins (array)
├── pending.json            # Submissions awaiting review (array)
├── ideas.json              # Feature ideas (array)
├── reports.json            # Bug reports (array)
├── downloads/<pluginId>.json
└── reviews/<pluginId>.json
```

Example plugin entry:

```json
{
  "id": "com.author.plugin",
  "name": "Pretty Name",
  "version": "1.0.0",
  "author": "author",
  "description": "What it does",
  "githubUrl": "https://github.com/author/repo",
  "rating": 4.5,
  "reviewsCount": 12,
  "downloads": 342,
  "icon": "https://…",
  "tags": ["git", "linter"]
}
```

## Web UI

`public/index.html` ships with **Browse**, **Submit**, **Ideas** and
**Admin** tabs and is served directly by the Rust function.

## Links

- GitHub: <https://github.com/H4F8>
- Telegram Dev: <https://t.me/XunKal1Dev>
- Telegram: <https://t.me/GodPassTGK>
