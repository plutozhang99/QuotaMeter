# ADR 0001: Provider access boundary (M0)

**Status:** Accepted for M1

## Decision

QuotaMeter will not ship direct Codex OAuth, copied client identifiers, WHAM calls, Claude OAuth flows, or Claude private usage endpoints. M1 contains provider-neutral schema, HTTP, migration, and persistence boundaries only; it makes no provider requests.

The M0 review found no supported production contract granting a third-party menu-bar app permission to impersonate either first-party client or call those private usage surfaces. A technically discoverable flow is not a documented integration contract. Shipping it would create credential, stability, and terms risk.

Future research is limited to explicit, opt-in adapters around user-installed tools and documented outputs:

1. Codex: locally connect to the documented `codex app-server` protocol if its supported API exposes rate-limit/usage data. Do not extract its OAuth credentials or replay first-party HTTP traffic.
2. Claude Code: ingest the documented status-line JSON supplied by the user's local Claude Code installation. Do not copy proprietary code, read OAuth secrets, or call private endpoints.

Each adapter must remain optional, local-first, independently removable, and must receive a new evidence/security review before production enablement. Fixtures may use invented provider IDs and data only.

## Sources reviewed

- OpenAI Codex app-server documentation: https://developers.openai.com/codex/app-server/
- OpenAI OAuth guidance (authorization-code/PKCE boundaries): https://platform.openai.com/docs/guides/authentication
- Anthropic Claude Code status-line documentation: https://docs.anthropic.com/en/docs/claude-code/statusline
- Anthropic API authentication (documented API-key contract): https://docs.anthropic.com/en/api/getting-started

No external network probes were performed during M1.
