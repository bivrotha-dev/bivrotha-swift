# Bivrotha Swift SDK

Consent-first event collection for iOS and macOS. Zero dependencies (Foundation only), an offline
file queue, screen and deep-link events, push-token capture, feature flags, profile features and
recommendations. Ships a `PrivacyInfo.xcprivacy` App Store privacy manifest (no tracking).

## Install

```swift
.package(url: "https://github.com/bivrotha-dev/bivrotha-swift", from: "0.2.0")
```

## Quick start

```swift
import Bivrotha

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let bvr = Bivrotha(propertyKey: "bvp_...", directory: support.appendingPathComponent("bivrotha"))

await bvr.setConsent(.granted)        // from your consent screen / ATT result; .denied drops and purges
bvr.setPersonalization(true)          // flags, features, recommendations

await bvr.track("listing_viewed", ["listingId": .string("l_1")])
await bvr.screen("Cart")
await bvr.identify("acct_123")
await bvr.openURL(url)                // in onOpenURL / application(_:open:): utm_* attribution only
await bvr.setPushToken(deviceToken.map { String(format: "%02x", $0) }.joined())

let v = await bvr.variant("checkout_v2", fallback: "control")
let interests = try await bvr.features(["affinity:*", "intent"])
let ranked = try await bvr.recommend(candidateIds: ["l_1", "l_2"], limit: 2)
// The one recommend body (docs/recommendations.md). Non-personal until personalization is on.
let recs = try await bvr.recommend(RecommendRequest(slot: "home"))
// Page through one list (up to 1000 items), or blend 2 to 5 strategies:
var grid = RecommendRequest(slot: "grid", limit: 20)
for try await page in bvr.recommendationPages(grid) { render(page.items) }   // paging: true, then each nextCursor
grid.mix = [.init(strategy: "for_you", share: 3), .init(strategy: "newest", share: 1)] // item.strategy names the component
// recs.recId goes on recommendation_shown / clicked; each item has id, score, reason, title, price
```

Call `await bvr.flush()` from `sceneDidEnterBackground` (or `.onChange(of: scenePhase)`).

### Lifecycle, groups and the kill switch

```swift
bvr.attachLifecycle()                        // UIKit: app_opened (cold, then each foreground),
                                             // app_backgrounded + flush
await bvr.group("org_9", ["plan": .string("pro")]) // later events carry $group_id
await bvr.alias(previousAnonId)
try await bvr.refreshConfig()                // enabled: false stops all tracking
```

With `autoLifecycle: true` (the default) UIKit apps need no call: the client sends `app_installed` /
`app_updated {previous_version, previous_build}` (from `CFBundleShortVersionString` and `CFBundleVersion`,
kept in the SDK's directory once consent is granted), the cold `app_opened`, a warm one on each foreground
and `app_backgrounded`. Pass `autoLifecycle: false` to send them yourself.

```swift
await bvr.pushReceived(notification.request.content.userInfo)             // push_received
await bvr.pushOpened(response.notification.request.content.userInfo,       // push_opened, then
                     action: response.actionIdentifier)                    // app_opened {from: "push"}
```

Both return false and send nothing for a notification Bivrotha did not send.

On other platforms call `appOpened(cold:)` and `appBackgrounded()` from your own lifecycle hooks.

### Context, sessions, trace and deterministic ids

```swift
let bvr = Bivrotha(
  propertyKey: "bvp_...", directory: dir,
  host: nil,                     // HostInfo.current() by default: surface, app, os, device (never an id)
  sessionTimeoutSeconds: 1800,   // the property's sessionTimeoutSeconds (sdk-config) wins
  sessionId: nil,                // () -> String: hand in your own session id
  traceparent: { tracer.activeSpan?.traceparent })   // W3C trace context, called once per event
await bvr.track("checkout", ["total": .number(12)], traceparent: incomingTraceparent) // per event wins
bvr.setNetworkType("wifi")       // wifi | cellular | ethernet | offline, else "other"
let id = try eventIdFrom("orders", "shop-1", "o-1") // same UUIDv5 in every SDK; a re-run is a duplicate
```

- Every event carries the typed `context` (EV-21): `surface`, `app` (name, version, build, namespace,
  `installSource`), `os`, `device`, `network`, the current `screen` name and the `campaign` (utm_*) of the
  last `openURL`, plus `context.sessionId` (EV-22): one id for a burst of events, a new one (and a cleared
  campaign) after the session timeout without an event.
- A valid `traceparent` (lower case, version not `ff`, ids not all zero) is sent as the event's top-level
  `traceparent`; an invalid or throwing one is dropped and the event is still sent.
- A flush sends `{events, defaults}` (EV-20): fields every event of the batch shares (`purposes`, `subject`,
  `provenance`, shared `context` keys) go once in `defaults`, with one `sentAt` stamped when the batch
  is sent. `toWireBatch(_:sentAt:)` builds the body; a queue file from an older version still sends.

## Behaviour

- Consent starts `.unknown`: events wait in memory only; nothing touches disk or network.
- `.granted` persists the queue (`bvr_q.json`) and POSTs batches of 20 to `/v1/batch?k=<key>`.
- Revoking purges the queue, install id and personalization flag, and sends one `consent.revoke` notice.
- At-least-once delivery; 408/429/5xx/offline keep the batch. Event ids are UUIDv7.
- Personalization calls fail closed (fallback / empty) with no network call unless both consents are given.
- `transport` and `fetcher` are injectable for tests.

## Profile, preferences and shared devices

| Call                                                        | Edge route                               | Notes                                                                                         |
| ----------------------------------------------------------- | ---------------------------------------- | --------------------------------------------------------------------------------------------- |
| `profile(include:keys:explain:)`                            | `GET /v1/profiles/{subject}`             | nil without personalization consent                                                           |
| `preferences()`, `setPreferences(_:)`, `setSizes(_:)`, `clearPreferences()` | `/v1/profiles/{subject}/preferences`     | analytics consent is enough; `.null` clears a key                                             |
| `savedSearches()`, `saveSearch(id:_:)`, `removeSearch(id:)` | `/v1/profiles/{subject}/standing-queries` | saved searches (MK-43); analytics consent is enough |
| `messages(limit:)`, `markRead(_:)`                          | `/v1/profiles/{subject}/messages[/read]` | in-app journey messages; analytics consent is enough                                          |
| `maxAccountsPerDevice:` (default 3)                         |                                          | an account past the cap gets a fresh anonymous id; the remote config value wins               |
| `appId:` (default the main bundle id)                       |                                          | sent as `X-Bivrotha-App` on every request; a public source that lists app ids accepts the app |

## Lookalikes

```swift
let out = try await bv.lookalike(["localHour": 21])            // anonymous, context-only
bv.setVisitorToken(tokenFromYourServer)                         // rides in X-Bivrotha-Visitor
let s = try await bv.lookalikeScore(seed: "best_customers", options: ["subject": ["accountId": "u_9"]])
```

A public key naming a known user without a valid visitor token throws
`BivrothaError.api(status: 403, code: "server_only")`. A 429 `quota_exceeded` is never retried: it is
`BivrothaError.quotaExceeded(q)` with `q.meter`, `q.scope`, `q.limit`, `q.used`, `q.resetsAt` and `q.upgradeUrl`.

## Compatibility and support

- Feature support across every SDK: [SDK support matrix](SUPPORT-MATRIX.md). Every SDK runs the one shared conformance file (`sdk/conformance.json`, `testdata/conformance.json` in this repo): consent gating, batching, retries, UUIDv7 ids, purposes.
- Versioning: semver. Before 1.0 a minor release may change the API and says so in `CHANGELOG.md`; see the [stability promise](STABILITY.md).
- This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues [here](https://github.com/bivrotha-dev/bivrotha-swift/issues/new?template=sdk.yml); changes land upstream and sync automatically.
