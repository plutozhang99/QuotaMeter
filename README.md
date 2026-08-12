English | [简体中文](README.zh-CN.md)

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/assets/quotameter-logo-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Docs/assets/quotameter-logo-light.png">
    <img src="Docs/assets/quotameter-logo.svg" width="160" alt="QuotaMeter quota gauge logo">
  </picture>

  <h1>QuotaMeter</h1>
  <p>A native macOS menu-bar app for tracking provider quotas.</p>

  <p>
    <img alt="macOS 14 or later" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple">
    <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
    <img alt="SwiftUI" src="https://img.shields.io/badge/UI-SwiftUI-0D96F6">
  </p>
</div>

QuotaMeter provides persisted provider-instance management, secure credential-entry UX, serialized manual refresh, best-effort automatic refresh, exact threshold alerts, and a read-only WidgetKit extension. It has no third-party runtime dependencies.

## Highlights

- Manage multiple provider instances from a `MenuBarExtra` and Settings.
- Use built-in DeepSeek and Kimi presets, or generic HTTPS JSON ingestion with JSONPath-lite selection.
- Refresh manually or on a persisted automatic schedule with deterministic retry and cooldown behavior.
- Configure one exact threshold rule per instance and receive optional macOS notifications.
- Show up to four selected instances in a read-only widget.

## Data, credentials, and compatibility

The App Group's only persistent product-data file is `settings.json`. M2 API keys are stored there as tagged plaintext `apiKey` credentials by product decision. Adapters redact credentials and never include keys or response bodies in errors. The older Keychain-reference credential tag remains decode-compatible, but current adapters do not accept it.

QuotaMeter reads schema v5 and runs built-in sequential v1→v2→v3→v4→v5 migrations. These preserve legacy credentials and leave legacy provider configuration absent. Schema v2 introduced tagged credentials; v3 introduced tagged preset/generic provider configuration; v4 added per-instance latest-only schedule, retry, and cooldown state; and v5 added one optional typed threshold rule plus latest-only alert episode/delivery state per instance. The unbound singular v4 alert episode is removed rather than synthesized. Migrated instances have no schedule deadline, making them due for one best-effort launch catch-up without fabricating history.

Unknown JSON fields are ignored for forward-compatible additions. Unknown enum or configuration tags are rejected, so unsupported behavior is never guessed. Provider IDs are canonical—`deepseek.balance`, `kimi.cn.balance`, `kimi.global.balance`, and `generic.https-json`—and must match their tagged configuration during both schema validation and registry routing. DeepSeek stores one snapshot with deterministic currency-qualified metric IDs such as `total:CNY` and `total:USD`.

Provider JSON numbers are retained as arbitrary valid raw UTF-8 lexemes without passing through `Double` or `NSNumber`. The 38-significant-digit money policy applies only when a provider-selected balance is converted to `ExactDecimal`; unrelated large numbers remain parseable. Values outside Decimal capacity are rejected rather than rounded. Exponents retain their source text during parsing and are normalized to a non-exponent decimal string for storage.

## Persistence and refresh safety

`QuotaMeterAppCore` is the sole writer. Writes use compare-and-swap (CAS): the caller's revision must match the current file revision, URL-scoped locking serializes legal store instances in the sole-writer process, and commits fail rather than wrap at `UInt64.max`. Temporary `.settings.<UUID>.tmp` files exist only during commit. On the first store access after launch, every owned regular temporary file is swept while holding the URL lock; later pre-commit sweeps are age-based. Unrelated files, directories, and symlinks are never swept.

A failure before `rename` leaves the old document visible. A `postRenameDurability` error means the new document is already visible, but opening, syncing, or closing the parent directory failed; crash durability is therefore uncertain, and callers must read and reconcile instead of blindly retrying.

Manual refresh keeps attempt progress task-local, performs networking outside storage, and commits success or failure only when the document revision and provider/configuration/credential identity are unchanged. Refreshes for the same instance are deduplicated. One arbiter globally serializes all manual and automatic provider requests while whole-document CAS remains in use. Failures retain last-known usage; cancellation leaves persisted refresh and schedule state unchanged.

HTTP responses are collected through `URLSessionDataDelegate`. Declared oversized responses are cancelled before body acceptance, and chunked responses before an excess chunk is appended. Swift task cancellation cancels the task and session exactly once. QuotaMeter copies the caller's URLSession configuration, removes cookie and credential stores plus prohibited additional headers, and disables redirects. Adapter routing fails closed.

## Scheduling and alerts

Automatic refresh uses a fixed 30-minute success interval. Launch, activation, and wake trigger stale catch-up scans; startup is idempotent, and quit or termination cancels scheduler work.

Retryable transport errors, HTTP 429, and HTTP 500/502/503/504 use persisted exponential backoff starting at 60 seconds and capped at 15 minutes, with deterministic-in-policy jitter from 0.75 to 1.25. A valid `Retry-After` deadline overrides a shorter backoff and is persisted. Authorization, configuration/safety, quota, oversized-response, and invalid-adapter failures permanently block automatic retries until a manual attempt or configuration change. Manual refresh bypasses ordinary due dates, backoff, and permanent blocking, but not a live server cooldown or request/configuration safety checks.

Fresh successful snapshots evaluate typed exact-decimal threshold rules in the same CAS commit. Alert delivery is claimed before advisory notification submission for at-most-once behavior across relaunches. A suppressed active episode can be claimed only after a later fresh breached observation; changing notification permission alone does not send the existing episode, and the UI explains when that fresh observation is required.

QuotaMeter uses macOS UserNotifications for immediate, alert-only requests. It rechecks authorization on launch, activation, Settings display, and after an explicit request, but never prompts at startup: **Enable Notifications…** is the only permission-request action. The in-app **Send threshold notifications** intent remains visible and independently switchable after settings load regardless of macOS permission. A successful explicit grant enables it; denial leaves its persisted value truthful. If delivery is denied, alerts are disabled, or permission cannot be read, rules remain saved and the UI explains that delivery is blocked. **Open System Settings…** opens the generic System Settings app and shows the manual path `System Settings → Notifications → QuotaMeter`.

Each instance supports at most one optional exact threshold rule, edited from **Alerts…**. Save and confirmed removal use the editor's opening document revision for CAS safety, so intervening changes must be reloaded rather than overwritten. Rules bind to a stable metric and its latest kind, currency, and unit. Percentages accept 0–100 with at most two decimal places; money and count thresholds accept nonnegative exact decimal input without binary floating-point parsing.

Active alerts appear with both warning text and a symbol in menu and Settings rows. Failed refreshes, or episodes older than two normal 30-minute intervals, are labeled **Last known alert**. Rules whose metrics are unavailable are explicitly paused instead of being evaluated or rearmed.

## Components

- `QuotaMeterDomain`: schema v5, tagged credentials/configurations/metrics, exact decimal strings, RFC 3339 codec, validation, sequential migration gate, and latest-only refresh state.
- `QuotaMeterAppCore`: sole-writer persistence, CAS-safe provider and alert CRUD, exact threshold policy, refresh coordination, scheduling/backoff, launch-at-login reconciliation, bounded HTTP transport, fail-closed adapters, and provider presets.
- `QuotaMeterWidgetCore`: read-only `settings.json` access with no write or networking API.
- `App`: menu-bar and Settings UI, App Group access, and notification/service-management boundaries.
- `Widget`: a read-only timeline for up to four selected stable instance IDs.

Provider access deliberately excludes copied OAuth credentials, impersonated first-party clients, and private usage endpoints. See [ADR 0001: Provider access boundary](Docs/0001-provider-access-boundary.md).

## Build and test

```sh
swift test
xcodebuild -project QuotaMeter.xcodeproj -scheme QuotaMeter -configuration Debug -derivedDataPath .build/Xcode CODE_SIGNING_ALLOWED=NO build
```

These unsigned checks do not validate signing, App Group provisioning, launch-at-login registration, notifications, or widget installation. Exercise those later with a developer team.

### Signing and App Groups for forks

The checked-in identifiers are the official defaults: Team ID `W3XNB8ZJWM`, app bundle ID `win.plutostudio.quotameter`, widget bundle ID `win.plutostudio.quotameter.widget`, and Team-ID-first macOS App Group `W3XNB8ZJWM.group.com.quotameter.shared`.

Fork builders must replace both bundle IDs and the Team ID with values from their Apple Developer account. Define a Team-ID-first App Group for that team, then use the exact same group identifier in `Config/App.entitlements`, `Config/Widget.entitlements`, and `Sources/QuotaMeterDomain/Schema.swift`. After changing identifiers, clean the build folder, remove old installed builds if necessary, rebuild both targets, and verify the signed app and widget entitlements (for example with `codesign -d --entitlements :- <path>`).

Changing the App Group identifier selects a new container. Existing `settings.json` data in the old container is not migrated automatically.
