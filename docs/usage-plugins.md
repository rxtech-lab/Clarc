# Usage integrations

The API 2.0 Debug preview loads each usage provider from its signed extension. A manifest declares the provider ID, editor fields, credential slots and optional macOS scenes. The host passes integration configuration to the provider over XPC. The provider returns a snapshot with the existing card ID, metric IDs, units and timestamp. Mobile clients and widgets render that snapshot with their existing layouts.

On first use, the preview seeds providers referenced by the dashboard from the nine archives embedded in the app. Later catalog checks can install a verified update. Refreshes share one operation per integration, with up to two providers fetching at once. A failed refresh preserves the previous values and success time. Production builds keep the built-in providers through the clean-machine upgrade and signing gates. [Extension development and rollout](extensions.md)

`UsageIntegration` identifies one account/resource connection. `UsageCardConfiguration`
identifies an independent view: summary, compact, or metrics; optional metric IDs;
briefing, menu bar, and widget visibility. Multiple views share one fetch. New
styles fall back to summary on old clients. The optional `usageDashboard` snapshot
field keeps older desktop/mobile protocol versions compatible.

The editor's Metrics section supports multiple selections and an All metrics
option. `metricIDs: []` means all; an absent `metricIDs` falls back to the legacy
`metricID`. New selections also store their first ID in `metricID` for older
paired clients. Swift cards keep selected metrics in provider order. Compact
shows one, and the other styles fit as many as the configured size allows
(1, 3, 6 or 12). The default summary size fits three. Summary uses a large
headline value with supporting metrics, Compact uses a short inline layout, and
Metrics uses a labeled table with percentage bars. These layouts are shared by
the SwiftUI preview and saved cards, with matching layouts on Android. Compact widget
projections show the first matching metric. The IDE tool accepts `metric_ids`
(an empty array selects all), with precedence over legacy `metric_id`.

## Card presentation and management

On macOS, clicking a briefing or menu-bar card opens its anchored detail popover.
The registered plugin supplies `@MainActor detailView(snapshot:configuration:)`.
The default view lists the complete snapshot; plugins can override it with native
charts and navigation. `LocalUsagePlugin` accepts a `details` factory so AI usage
can reuse model/provider charts and AI limits can show history, task costs, and
model estimates. Presentation code stays local and is never serialized into sync.

Each card has an edit control, and the detail popover includes **Edit view**.
Both open a dedicated full-height sheet with the appearance/visibility form on
the left and a live preview on the right. Edits are saved explicitly; Cancel
discards the draft. The preview uses the same renderer and plugin details as the
actual card, with recursive editing disabled.

**Briefing → Usage → Manage cards** opens an integration sidebar and card gallery.
Select an integration to see its views, add another view, or edit its connection.
Each view independently controls style, metric, and visibility in Briefing, the
menu bar, and widgets. Connection editing remains in its own sheet.

Configuration and last successful snapshots are stored atomically in
`usage-dashboard.json` inside the active workspace storage directory. API keys and OAuth
tokens are separate Keychain items. Each workspace owns its dashboard and optional RxCode project associations.
Only the frontmost workspace publishes mobile and widget data.

Agents use `ide__get_integration_usage` to discover configured connections and read
usage/billing metrics without requiring a visible card. Optional `plugin_id` and
`integration_id` filters combine; no matches returns an empty `integrations` array.
Cached reads are the default. Set `refresh: true` to fetch matching connections via
the existing OAuth/Keychain services. Responses include account/resource scope,
period, numeric metrics with explicit units, ISO 8601 `fetched_at`, `available`,
`stale`, and per-connection `error`. Failed refreshes retain the previous data and
observation time and mark it stale. Unfetched connections have `available: false`,
`stale: true`, and a null timestamp. Credentials and OAuth configuration are omitted.
For example, `{"plugin_id":"vercel","refresh":true}` refreshes Vercel connections.
`ide__get_usage` continues to report the active agent provider's rate limits.

Agents use `ide__usage_cards` to read normalized data or upsert/delete card views.
Authentication is only configured in the native integration sheet. Do not edit
the JSON while RxCode is running: the in-memory state owns writes. No secret is
accepted by the agent tool or sent in mobile/widget snapshots.

## Providers

Each provider has its own manifest, README, Swift entry point and fixture tests under `Extensions/<pluginID>/`. The two local AI providers request host usage reports. The network providers call the host HTTP broker and select a slot for credentials. ACP connections require an explicit high-risk permission before the broker uses the selected client’s account. [First-party provider sources](../Extensions/)

- Vercel: uses a Vercel access token and optional team ID/slug. OAuth is
  hidden while team/billing permissions remain restricted. A blank team resolves
  to the token user's default team. `GET /v1/billing/charges` streams FOCUS JSONL;
  billable usage sums `BilledCost` separately for each currency, with optional
  `Tags.ProjectId` filtering. Service metric IDs remain available for custom views
  and details. The default summary emphasizes billable usage and AI Gateway credits.
  Billing covers the last 30 days, not the dashboard's billing cycle. This view
  does not derive included-credit limits or on-demand charges from plan prices.
  The integration sheet accepts a separate optional AI Gateway key from the same
  team, stored only in Keychain. `GET https://ai-gateway.vercel.sh/v1/credits`
  supplies the remaining USD balance; `total_used` is labeled lifetime spend.
  Gateway balance is team-wide even when billing is filtered to a project.
  Missing, denied, or malformed credit data shows Unavailable with guidance while
  successful billing data remains visible. Empty billing exports remain unavailable.
  Credentials never enter snapshots, sync, widgets, or agent tools.
- Neon: organization ID and management API key. Uses
  `/api/v2/consumption_history/v2/projects`, daily granularity, follows project
  cursors. Optional provider project ID; omitted means all projects in that
  organization (not all organizations owned by the user). Reports compute,
  root storage byte-hours, and public transfer. Plan eligibility applies.
- Turso: organization slug and platform API key (not a database auth token).
  Organization usage uses the current billing period. Optional database name
  uses `/databases/{name}/usage` over 30 days. Reads aggregate totals once.
- Cloudflare: public OAuth PKCE client and explicit scopes configured in the
  application. The bundled RxCode client defaults empty scope settings to
  `account-analytics.read workers-r2.read zone.read memberships.read`. The previous
  bundled default scope list is upgraded to include membership discovery; other
  explicitly configured scopes and custom clients are preserved. Cloudflare only displays permissions requested
  in the authorization URL, so changing the client registration alone does not
  fix an empty consent screen. Custom clients must specify their registered scopes.
  The sign-in UI uses the existing app configuration without exposing OAuth setup.
  After sign-in, `GET /memberships` discovers accepted account memberships using
  `memberships.read`. A sole account is selected when no account ID is saved;
  multiple accounts use a picker. Discovery failure retains manual ID entry.
  Existing tokens may need a fresh sign-in to grant membership read access.
  Register `http://localhost:47616/oauth/callback` as the redirect URL
  (or configure another explicit HTTP loopback port with `/oauth/callback`). Use
  Authorization Code with PKCE S256 and token authentication method `none`.
  RxCode receives the browser redirect on a temporary loopback HTTP listener;
  legacy `rxcode://usage-oauth` configurations default to the HTTP callback. Account billing usage uses `/accounts/{account_id}/billable-usage` for the
  current billing period and sums FOCUS `ConsumedQuantity` by `ServiceName` and
  `ConsumedUnit`, without summing cumulative pricing fields. The first metric,
  `billable|<currency>`, sums per-charge-period `BilledCost` by `BillingCurrency`
  (never `CumulatedContractedCost`) so cards and widgets lead with the current
  period's usage-based charges. Plan subscription fees are not included, and
  Cloudflare updates the data daily. Cloudflare OAuth apps cannot request Billing
  Read (no billing scope exists in the OAuth catalogue), so account consumption
  accepts an optional Cloudflare API token with Account > Billing > Read. The token
  is stored only in Keychain (`com.rxlab.RxCode.usage.billing`), used only for
  `/billable-usage`, and replaces the OAuth token for that request. Without it, a
  billing 403 asks for the token or suggests resource analytics; with it, a 403
  asks the user to check the token's Billing Read permission. The usage scope picker supports account consumption, zone traffic,
  a Worker script, or an R2 bucket. Resource analytics use the GraphQL API:
  Workers report requests/errors; R2 reports operations and the latest sampled
  object data bytes, metadata bytes, and object count. The analytics window is
  the last 24 hours; storage samples are never summed across time. These are
  consumption metrics, not an invoice or a cost estimate. Grant Account Analytics
  read access. Associate each resource integration with an RxCode project to
  filter its cards alongside that project. Multiple resources use separate
  integrations; cross-account aggregation is not provided.
  Stored selectors are `worker:<script name>` and `r2:<bucket name>` (including
  the jurisdiction prefix when applicable). Empty selectors and bare zone IDs
  retain their existing meaning. GraphQL errors, including partial results,
  fail the refresh so the previous snapshot remains visibly stale.
- GitHub CI: read-only Actions API token; account field is a comma-separated
  list of `owner/repo` names. Last 30 days, pull_request workflow first attempts
  only. Wait = run_started_at minus created_at. Each PR's workflow mean is
  weighted equally in repository and overall means. Excludes reruns and runs
  without a PR association/start timestamp. This is queue wait, not execution
  duration or end-to-end time until all checks pass. Pagination limits fail
  explicitly rather than showing a truncated total.
- AI usage and AI limits: existing local usage buckets and rate-limit collectors.
  Includes Claude, Codex, and recorded ACP model turns. ACP does not expose
  account limits. The AI card detail popovers include historical charts.
  The default usage window is seven days.

## Sync and widgets

macOS sends credential-free configuration and snapshots through existing E2E
mobile snapshots. iOS and Android render the same configured views. Changes are
managed on the Mac or through the IDE tool and flow to paired clients. Android, iOS, and macOS have separate Usage integrations widgets. iOS plugin
widgets refresh after foreground snapshots and encrypted background APNs pushes.
Background pushes include at most three compact card projections to bound their
size. Android refreshes its persisted widget data on mobile snapshots and clears
it when switching desktops. WidgetKit controls Apple widget scheduling. Timestamps remain visible and data older than one hour
is marked stale.

## Pre-migration briefing inventory

The native catalog at `e238c48` registers nine collector IDs. A saved
`pluginID` selects the implementation. A separate integration UUID identifies
one connection, its credential references and its latest snapshot. Each card
has its own UUID and points to the connection through `integrationID`. Two
Cloudflare connections to the same account can have different selectors,
credentials and refresh outcomes. [Registration and refresh](../RxCode/App/AppState+UsagePlugins.swift)

On first launch, the host seeds three `ai-usage` cards (`top-model`, `time`,
`tokens`) and one `ai-limits` metrics card. It adds one metrics card per
enabled, supported ACP client when its `pluginID` and client ID pair is new.

| Persisted `pluginID` | Connection and credential source | Metric IDs in the snapshot |
| --- | --- | --- |
| `ai-usage` | Local seven-day usage buckets, optionally filtered by RxCode project UUID. The adapter receives an empty credential. | `top-model`, `tokens`, `time`, `turns`, and `model:<providerRaw>\|<model>`. The per-model value counts turns. |
| `ai-limits` | Local cached account limits and seven-day task-cost samples. Claude's upstream service queries the Claude Code CLI via stream-json `get_usage`. Codex reads `account/rateLimits/read` through the app server. The adapter receives an empty credential. | For each of `claudeCode` and `codex`, the suffixes are `:5h`, `:7d`, `:cost` and, when estimable, `:remaining`. Limits and cost use percent, remaining uses tasks. |
| `acp-opencode` | `resource` is the installed ACP client ID. The enabled client supplies `OPENCODE_API_KEY`, its active OpenCode SQLite credential, or its legacy `opencode-go` login when the credential table is absent. | `rolling`, `weekly`, `monthly` when available, in percent used with optional reset times. |
| `acp-antigravity` | `resource` is the installed ACP client ID. Usage is fetched directly through `agy usage --json` without reading OAuth tokens or Keychain items. | `<zero-based group index>:<bucket ID>` in percent used or units remaining, with optional reset times. The chat footer looks up the Gemini 5-hour and weekly pair. |
| `vercel` | `account` is a team ID, slug or blank for the default team. `resource` optionally filters billing by provider project. Primary access token and optional, separate team AI Gateway key. Vercel OAuth is disabled in this baseline. | `billable\|<currency>`, `<currency>\|<service>`, `ai-gateway-balance` (USD). An empty export yields `billable\|unavailable`. |
| `neon` | Organization ID, optional provider project ID, primary management API key. | `compute_unit_seconds` (CU seconds), `public_network_transfer_bytes` (bytes), `root_branch_bytes_month` (byte-hours). |
| `turso` | Organization slug, optional database name, primary platform API key. An empty resource selects the organization's current billing period. A database selects 30 days. | `rows_read`, `rows_written` (rows), `storage_bytes`, `bytes_synced` (bytes). |
| `cloudflare` | Account ID plus a selector. Resource analytics use the signed-in account. For an empty selector an optional Billing Read token takes precedence, including when the OAuth session has expired. | An empty selector yields `billable\|<currency>` and `<service>\|<unit>`, or `account-consumption` for empty results. A bare zone ID yields `requests` and `bandwidth`. `worker:<name>` yields `requests` and `errors`. `r2:<name>` yields `requests`, `payloadSize`, `metadataSize` and `objectCount`. |
| `github-ci` | `account` holds comma-separated `owner/repo` names. Primary Actions read token. | `overall`, `repo:<owner/repo>`, `<owner/repo>#<PR>`, all in seconds of queue wait. |

**Credential references.** The Keychain account for each RxCode-managed item
is the integration's `id.uuidString`. The primary API key uses service
`com.rxlab.RxCode.usage`, the Vercel gateway uses `com.rxlab.RxCode.usage.gateway`,
the Cloudflare billing token uses `com.rxlab.RxCode.usage.billing`, and OAuth
token state uses `com.rxlab.RxCode.usage.oauth`. A saved OAuth configuration
contains only public registration and redirect settings. Local AI and ACP
collectors obtain their inputs through desktop services. [Dashboard store](../RxCode/Services/BriefingUsage/UsageDashboardStore.swift) · [OAuth token storage](../RxCode/Services/BriefingUsage/UsageOAuthSignIn.swift) · [ACP usage service](../RxCode/Services/BriefingUsage/ACPUsageService.swift)

**Desktop details.** Seven collectors use `UsagePluginDetailView`, which lists
every snapshot metric in provider order, emphasizes selected metrics, draws
percentage bars, and shows the period, error and observation time. The host
also uses this view when a registered implementation is unavailable.
The two custom views need additional host data. `AIUsagePluginDetail` loads
the project's seven-day model and provider breakdowns. Its first selected
metric chooses seconds, tokens or turns. `AILimitsPluginDetail` reads history,
task costs, model estimates and forecast. Selecting a `:cost` or `:remaining`
metric first opens Task costs or Model estimates respectively. Snapshot JSON
captures the selection and summary values. Reproducing the charts also
requires the corresponding usage buckets and rate-limit history. [Popover and custom views](../RxCode/Views/Sidebar/UsageCardDetails.swift) · [Default detail view](../Packages/Sources/RxCodeCore/BriefingUsage/UsagePluginDetailView.swift)

### Workspace and mobile fields

The workspace store loads version 1 from `usage-dashboard.json` and writes
atomically. A full mobile `snapshot` carries that dashboard under
`data.usageDashboard`. Swift uses seconds since 2001-01-01 UTC for its
`Date` fields in both representations. A missing dashboard in an older
snapshot decodes as nil. [Swift models](../Packages/Sources/RxCodeCore/BriefingUsage/UsagePlugin.swift) · [Desktop snapshot producer](../RxCode/App/AppState+MobileSnapshots.swift) · [Android decoder](../RxCodeAndroid/app/src/main/java/app/rxlab/rxcode/proto/UsageDashboard.kt)

| Record | Workspace and full Swift mobile payload | Android mobile reader |
| --- | --- | --- |
| Dashboard | `version`, ordered `integrations`, `cards`, `snapshots` | Reads `version`, `cards`, `snapshots`. |
| Integration | `id`, `pluginID`, `title`, `account`, `resource`, optional `projectID` and `oauth` (`clientID`, `callbackURL`, `scopes`) | Skips the integration records. |
| Card | `id`, `integrationID`, `style`, optional `metricID`, `metricIDs`, `size`, plus `isVisible`, `showInMenuBar`, `showInWidget` | Reads all except `size`. |
| Snapshot | `id` (integration UUID), `pluginID`, `title`, optional `projectID`, `scope`, `period`, `fetchedAt`, ordered `metrics`, optional `error` | Reads all snapshot fields. |
| Metric | `id`, `title`, optional numeric `value`, `unit`, optional `detail` and `resetsAt` | Reads all except `resetsAt`. |

A failed refresh retains the previous metrics and observation time and attaches
an error. A first failed fetch uses empty metrics and `Date.distantPast`. A
connection awaiting its first fetch can have a saved card and no snapshot.
The APNs widget projection selects up to three widget cards in saved order
and the first matching metric in snapshot order. Each row contains the card
`id`, `title`, formatted `value`, `detail` (error or period), and `fetchedAt`
in **Unix seconds**. The 1,500-byte JSON budget can shorten the list. [Widget projection](../RxCode/App/AppState+MobileSync.swift) · [Widget payload](../Packages/Sources/RxCodeSync/APNs/EncryptedAlert.swift)

### Synthetic upgrade fixtures

The populated workspace and its plaintext mobile snapshot use fixed synthetic
UUIDs, accounts and measurements. They contain 13 connections, 14 card views
and 12 observations. The two views of AI activity share one connection. The
four Cloudflare connections exercise each selector, including a Worker with
a failed refresh and a readable observation. The second Neon connection is
awaiting its first fetch. The files also cover a legacy single selection, an
explicit all-metrics selection, ordered multi-selection, placement flags,
project scope, public OAuth settings, resets, unavailable values and measured
zeroes. [Workspace fixture](../Packages/Tests/Fixtures/BriefingUsageV1/usage-dashboard.json) · [Mobile fixture](../RxCodeAndroid/app/src/test/resources/briefing-v1/snapshot.json)

Run the focused regressions from the repository root. Swift checks saved
field preservation, card selection and visibility, cached Worker metrics, and
both directions of the mobile payload. Android reads the same snapshot
through its production serializer. Live refresh, native detail rendering and
paired-device delivery remain separate upgrade checks.

```sh
swift test --package-path Packages --filter 'BriefingUsageBaselineTests|UsageDashboardSyncTests'
(cd RxCodeAndroid && ./gradlew :app:testDebugUnitTest --tests app.rxlab.rxcode.proto.BriefingUsageBaselineTest)
```

## Verification boundary

Parser, aggregation, and sync compatibility tests use local fixtures. These do
not establish provider access, OAuth app approval, live billing accuracy,
paired-device behavior, or on-device widget behavior. Registered public OAuth
clients and account credentials are required for live verification.

### Completion recheck (2026-10-28)

- Implemented the previously missing Worker-script and R2-bucket collection.
- Local HTTP simulation exercised both resource fetches, HTTP 403, and a
  GraphQL partial-data error through `CloudUsagePlugin.fetch`; all passed.
  Source-derived synthetic fixtures are not provider billing evidence.
- The running workspace's `ide__usage_cards` response contained only AI usage
  and AI limits integrations. No cloud provider connection was configured there,
  so OAuth consent/refresh and dashboard-to-provider billing reconciliation
  remain pending provider setup in the integration sheet.
- Device discovery found a connected physical iPhone and no attached Android
  device. Discovery alone does not prove pairing, mobile delivery, background
  APNs updates, or home-screen widget rendering. Those acceptance checks remain
  pending, and the overall task must not be marked fully verified yet.

For live acceptance, connect Vercel and Cloudflare with registered public OAuth
clients and Neon/Turso with management API keys in the integration sheet. Check
initial fetch and expired-token refresh, then compare each resource and time
window with its provider dashboard/export. Pair the intended mobile clients;
confirm the same metric, project, timestamp, and style after a Mac card edit,
then verify the Usage integrations widget in foreground and background. Confirm
the old workspace's cards disappear when changing desktops. Record actual
device/provider observations separately from fixture results; never record keys.

Run the repeatable local HTTP checks using
`postman/simulations/cloudflare-usage.context.md`.

Provider references:
- https://vercel.com/docs/rest-api/billing/list-focus-billing-charges
- https://vercel.com/docs/sign-in-with-vercel/scopes-and-permissions
- https://neon.com/docs/guides/consumption-metrics
- https://docs.turso.tech/api-reference/organizations/usage
- https://docs.turso.tech/api-reference/databases/usage
- https://developers.cloudflare.com/fundamentals/oauth/integrate-with-cloudflare/
- https://developers.cloudflare.com/cloudflare-for-platforms/workers-for-platforms/configuration/observability/
- https://developers.cloudflare.com/r2/platform/metrics-analytics/

## Installed ACP client reports

OpenCode and Antigravity receive usage integrations automatically when installed
and enabled in RxCode. Each integration targets one installed client. The usage
manager's existing full-height connection sheet allows editing its title,
client, and card views. Removing a client removes its usage integration and cards.
Disabled or missing clients do not make provider requests.

- **OpenCode Go**: GET `https://opencode.ai/inference/go/v1/usage`, using the
  client's `OPENCODE_API_KEY`, active OpenCode SQLite credential, or legacy
  `opencode-go` entry in `auth.json` under `XDG_DATA_HOME/opencode`. Reports
  rolling, weekly, and monthly percentages when supplied by the API. It does
  not report arbitrary OpenCode upstream accounts or prepaid Zen balances.
- **Antigravity**: Reads the existing `gemini` / `antigravity-acp` (or
  `antigravity` CLI) macOS Keychain login and `~/.gemini/antigravity-acp`
  token/settings fallback, exchanging `refresh_token` in memory when needed
  without modifying Antigravity's stored credentials. Resolves CCPA onboarding
  (`v1internal:loadCodeAssist`) and POSTs to
  `v1internal:retrieveUserQuotaSummary` on `daily-cloudcode-pa.googleapis.com`
  or `cloudcode-pa.googleapis.com` (or `v1beta/...:fetchQuotaStatus` for
  `oauth-business` accounts) with the `aidev_client` User-Agent so both
  **Gemini Models** and **Claude and GPT models** 5-hour and weekly quota
  windows are returned as percent used with reset times. In the chat footer,
  Antigravity displays the Gemini group's `5h` and `7d` bars and reset
  countdowns. The full quota breakdown opens in a sheet.

RxCode caches refreshed access tokens only in memory on the Mac; the clients
retain ownership of stored logins. Expired or denied credentials produce a
visible error; previous snapshots keep their original timestamp and become
stale. Credentials are never added to dashboard persistence, sync, widgets, or
agent tool output. Snapshots use the existing normalized dashboard sync contract.

Local HTTP verification is documented in
`postman/simulations/acp-usage.context.md`. Live credentials, provider accuracy,
native UI, and paired-device delivery remain unverified.
