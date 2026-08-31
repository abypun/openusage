# Kimi

Tracks [Kimi Code](https://www.kimi.com) usage quotas using the login you already have from the
`kimi` CLI.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | Rolling short-window usage (e.g. the 5-hour window), as a percentage |
| Weekly | Overall / longer-window usage, as a percentage |
| Plan | Your Kimi Code plan name (optional widget) |

## Where credentials come from

Sign in once with the Kimi CLI (`kimi login`); OpenUsage reads the same credential file — nothing
extra to set up. It checks both CLI layouts, newest first:

1. `~/.kimi-code/credentials/kimi-code.json` (current Kimi Code CLI)
2. `~/.kimi/credentials/kimi-code.json` (older layout)

The first file that exists with a usable token wins. Tokens are refreshed automatically when they
near expiry; a rotated token is written straight back to the same file it came from, so a new-CLI
login is never copied onto the old path (or vice versa). Nothing leaves your Mac except the same API
calls the Kimi CLI itself makes.

## Setup

1. Install the Kimi CLI and run `kimi login`.
2. Kimi appears on the dashboard and (after you star a metric) the menu bar on the next refresh.

## Under the hood

Reverse-engineered, undocumented API — may change without notice.

- `GET https://api.kimi.com/coding/v1/usages` with a Bearer access token — the usage snapshot.
- `POST https://auth.kimi.com/api/oauth/token` (form-encoded, `grant_type=refresh_token`) — refreshes
  the access token. A 401/403 on the usage call triggers one refresh and retry.

The usage response carries a top-level `usage` quota plus a `limits` array of windowed quotas. Each
window's length decides which meter it feeds: the shortest window is **Session**, and the top-level
`usage` (or, absent that, the longest window) is **Weekly**. Both render as `used / limit`
percentages with the payload's reset time.

The response also reports an internal `membership.level` enum rather than the plan name you see on
[kimi.com/code](https://www.kimi.com/code), whose paid tiers are named after musical tempos —
Andante, Moderato, Allegretto, Allegro. OpenUsage maps the one confirmed enum (`LEVEL_INTERMEDIATE` →
**Allegretto**) to its tempo name; any other level falls back to its cleaned-up enum text, since the
remaining tiers' enum values aren't published.

The provider mark is Kimi's current official logo (its site icon set), with the SVG's arcs converted
to Bézier curves so it renders through OpenUsage's shared path parser.

## Troubleshooting

- **"Not logged in"** — run `kimi login`, then refresh.
- **"Session expired" / "Token expired"** — the saved token (or its refresh token) is no longer valid.
  Run `kimi login` again; the next refresh picks it up without restarting OpenUsage.
- **Meters show "No usage data"** — you're logged in, but the usage endpoint returned no usable
  limits yet.
