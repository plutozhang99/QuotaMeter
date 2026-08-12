# QuotaMeter M3

Native macOS 14 SwiftUI quota menu-bar app with persisted provider-instance CRUD, secure credential-entry UX, serialized manual refresh, best-effort automatic refresh scheduling, and a read-only WidgetKit extension. There are no third-party runtime dependencies.

## Architecture

- `QuotaMeterDomain`: schema v5, tagged credentials/provider configurations/metrics, latest-only refresh scheduling state, exact decimal strings, RFC3339 codec, validation, and sequential migration gate.
- `QuotaMeterAppCore`: sole-writer storage, CAS-safe provider CRUD, globally serialized manual/automatic refresh coordination, deterministic scheduling/backoff policy, launch-at-login reconciliation, cancellable bounded HTTP transport, fail-closed adapter registry, DeepSeek/Kimi presets, and generic HTTPS JSON/JSONPath-lite ingestion.
- `QuotaMeterWidgetCore`: read-only `settings.json` reader; no write or networking API.
- `App`: `MenuBarExtra`, Settings UI, App Group access, notification/service-management framework boundaries.
- `Widget`: read-only timeline showing up to four selected stable instance IDs.

The App Group's only persistent product-data file is `settings.json`. Temporary `.settings.<UUID>.tmp` files exist only during commit; every owned regular temp is swept under the URL lock on the first store access after launch, while later pre-commit sweeps remain age-based. Unrelated files, directories, and symlinks are never swept. M2 API keys use the tagged plaintext `apiKey` credential in `settings.json` by product decision; adapters redact credentials and never include keys or response bodies in errors. Schema v2 added this tag and schema v3 adds tagged preset/generic provider configuration. Built-in sequential v1→v2→v3→v4→v5 migrations preserve legacy credentials and leave legacy configuration absent. v5 adds one optional typed threshold rule and latest-only alert episode/delivery state per instance; v4's unbound singular episode is removed rather than synthesized. The older Keychain-reference tag remains decode-compatible but is not accepted by these adapters. Unknown JSON fields are ignored for forward-compatible additions; unknown enum/configuration tags are rejected so unsupported behavior is never guessed. Schema v4 adds an explicit v3→v4 migration and per-instance latest-only schedule/retry/cooldown state. Migrated instances have no schedule deadline, which safely makes them due for one best-effort launch catch-up without fabricating history.

Provider JSON numbers are retained as arbitrary valid raw UTF-8 lexemes without `Double`/`NSNumber`. The 38-significant-digit money policy is applied only when a provider-selected balance is converted to `ExactDecimal`; unrelated large numbers remain parseable. Selected values outside Decimal capacity are rejected rather than rounded. Exponents are retained as source text and normalized to a non-exponent stored decimal string.

HTTP responses are collected through `URLSessionDataDelegate`; declared oversize responses are cancelled before body acceptance and chunked responses are cancelled before an excess chunk is appended. Swift task cancellation cancels the task/session exactly once. The caller's URLSession configuration is copied, cookie/credential stores and prohibited additional headers are removed, and redirects are disabled.

Provider IDs are canonical (`deepseek.balance`, `kimi.cn.balance`, `kimi.global.balance`, `generic.https-json`) and must agree with tagged configuration in both schema validation and registry routing. DeepSeek persists one snapshot with deterministic currency-qualified metric IDs (`total:CNY`, `total:USD`). Manual refresh keeps attempt progress task-local, performs networking outside storage, then commits success/failure only if document revision and provider/configuration/credential identity are unchanged. Concurrent refreshes for one instance are deduplicated, and a single arbiter limits all manual and automatic provider requests to one globally while whole-document CAS remains in use. Failure retains last-known usage; cancellation leaves the previous persisted refresh and schedule state unchanged.

Automatic refresh uses a fixed 30-minute success interval. Launch, activation, and wake run stale catch-up scans; startup is idempotent, and quit/termination cancels scheduler work. Retryable transport, HTTP 429, and HTTP 500/502/503/504 failures use persisted exponential backoff starting at 60 seconds, capped at 15 minutes, with 0.75–1.25 deterministic-in-policy jitter. Valid `Retry-After` deadlines override shorter backoff and are persisted. Authorization, configuration/safety, quota, oversize, and invalid adapter results permanently block automatic retries until a manual attempt or configuration change; manual refresh bypasses ordinary due/backoff/permanent blocking but not a live server cooldown or request/configuration safety checks. Fresh successful snapshots evaluate typed exact-decimal threshold rules in the same CAS commit. Alert delivery is claimed before advisory notification submission for at-most-once relaunch behavior; suppressed active episodes can be claimed on a later fresh breach. Notification authorization and delivery are injected AppCore boundaries; macOS UserNotifications and alert UI remain future work.

Writes use compare-and-swap semantics: the caller's revision must equal the current file revision, URL-scoped locking serializes legal store instances in the sole writer process, and commits fail rather than wrap at `UInt64.max`. A failure before `rename` leaves the old document visible. A `postRenameDurability` error means the new document is already visible but opening, syncing, or closing the parent directory failed, so crash durability is uncertain and callers must read/reconcile rather than blindly retry.

## Build and test

```sh
swift test
xcodebuild -project QuotaMeter.xcodeproj -scheme QuotaMeter -configuration Debug -derivedDataPath .build/Xcode CODE_SIGNING_ALLOWED=NO build
```

Signing, App Group provisioning, launch-at-login registration, notifications, and widget installation must be exercised later with a developer team. See `Docs/0001-provider-access-boundary.md`.
