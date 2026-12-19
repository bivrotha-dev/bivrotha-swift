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

On other platforms call `appOpened(cold:)` and `appBackgrounded()` from your own lifecycle hooks.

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
| `preferences()`, `setPreferences(_:)`, `clearPreferences()` | `/v1/profiles/{subject}/preferences`     | analytics consent is enough; `.null` clears a key                                             |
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
`BivrothaError.api(status: 403, code: "server_only")`.

## Compatibility and support

- Feature support across every SDK: [SDK support matrix](SUPPORT-MATRIX.md). Every SDK runs the one shared conformance file (`sdk/conformance.json`, `testdata/conformance.json` in this repo): consent gating, batching, retries, UUIDv7 ids, purposes.
- Versioning: semver. Before 1.0 a minor release may change the API and says so in `CHANGELOG.md`; see the [stability promise](STABILITY.md).
- This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues here; changes land upstream and sync automatically.
