# Changelog

All notable changes to this SDK. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [semver](https://semver.org/) (see STABILITY.md).

## [Unreleased]

### Removed

- **Breaking:** feature flags and experiments: `Flag`, `FlagContext`, `FlagDecision`, `Flags`, `decision`, `variant`, `value` and `refreshFlags`. The SDK no longer calls `GET /v1/flags` or sends `$exposure` by itself.

### Migration

- Read flags with your flag service's SDK or OpenFeature, using the account id (else the anonymous id) as the distinct id. `track` still accepts `$exposure`.

## [0.5.0] - 2026-12-22

The deprecation-notice period and the release-candidate week were waived for this pre-1.0 release; see Migration.

### Added

- Identifier helpers (shared vectors, `identifierHelpers`): `Identifiers`: `normalizeEmail`, `normalizePhone`, `hashIdentifier`, `scrubPII`.
- `Units(amount, unit:)` (EV-54, F-P21): the `{amount, unit}` value of a schema field of type units (points, credits, tokens), beside `Money`; the unit is upper-cased and the amount is a decimal string the edge rounds to the unit's registered decimals.
- Flag rules: the `known` and `unknown` condition operators (MK-20) match like `exists` and `not_exists`; the shared vectors pin them.
- Exposure epoch (AJ-83): `Flag.epoch` (raised each time an experiment on the flag starts or resumes) is part of the exposure memory's key, so a new epoch sends each `$exposure` again.
- `savedSearches()`, `saveSearch(id:_:)` and `removeSearch(id:)` list, save and remove the visitor's saved searches (standing queries, MK-43, `/v1/profiles/{subject}/standing-queries`); alerts need consent.
- `SizeEntry` and `setSizes(_:)` write the `sizes` preference (PF-72, PF-P40): an entry per garment domain and sizing system; `system`, `scale`, `width` and `length` are left out when unset.
- Paging and blending (RC-50, RC-58): `RecommendRequest.paging`, `cursor` and `mix` (`RecommendRequest.MixEntry`: strategy, share, itemId, itemIds, segmentId); `Recommendations.nextCursor`, `mix` (`Recommendations.Served`) and each `Item.strategy`. `recommendationPages(_:)` yields every page of one list up to 1000 items (an `AsyncThrowingStream`). A request with a `cursor` leaves the subject out, as the cursor already belongs to one person.
- App life-cycle events (EV-48): `autoLifecycle:` init option (default true). On UIKit the client sends `app_installed` on the first start of an install, `app_updated {previous_version, previous_build}` when the bundle's version or build changed (`trackInstallOrUpdate()`; the version is kept in `bvr_ver.json` once consent is granted), the cold `app_opened`, a warm one on each return to the foreground and `app_backgrounded`. `attachLifecycle()` called by the app replaces the automatic wiring.
- `pushReceived(_:)` reports `push_received` and `pushOpened(_:action:)` reports `push_opened` then `app_opened {from: "push"}`, with the message, campaign and journey ids read from the notification (userInfo, response or request content).
- `BivrothaError.quotaExceeded(QuotaExceeded)` (OP-45): a 429 `quota_exceeded` is never retried, even when the body
  lacks `retryable: false`; the queue is kept and nothing is sent until `resetsAt`. `QuotaExceeded` exposes `meter`,
  `scope`, `limit`, `used`, `resetsAt` and `upgradeUrl`; `BivrothaError.code` is new.
- `Recommendations.Reason.owner`: the followed owner behind a `followed_owner` reason (the `from_followed` strategy). `RecommendRequest.filters` and `rules` are sent as given, so the typed filters (ranges, `excludeOwners`, `createdSince`, `hasImage`) and a rule with `preference` need no new type.
- `eventIdFrom(_:_:)` / `eventIdFrom(_:parts:)`: deterministic UUIDv5 event ids (EV-18), the same value in every SDK (shared `eventIdFrom` vectors).
- Batch-level defaults (EV-20): a flush sends `{events, defaults}` with the fields every event shares hoisted once and one `sentAt` stamped when the batch is sent; `toWireBatch(_:sentAt:)` is public. The offline queue format is unchanged and older queue files still send.
- W3C trace context (DX-107): `traceparent:` init option (a function, called once per event) and `track(_:_:traceparent:)`; a valid value is sent as the event's `traceparent`, an invalid or throwing one is not; `validTraceparent(_:)`.
- Typed app context (EV-21): events carry `context.surface`, `app` (with `installSource`), `os`, `device`, `network`, `screen` and `campaign`. `HostInfo` / `host:` init option (default `HostInfo.current()`), `setNetworkType(_:)`; `openURL` sets the campaign from utm_*.
- Session id (EV-22): `context.sessionId` on every event (not the revoke notice), rolled after `sessionTimeoutSeconds` (init option, default 1800) or the property's `sessionTimeoutSeconds` from `refreshConfig()`; `sessionId:` init option hands in the host's own id.
- `appId` init option (default: the main bundle id). Every request to the edge carries it as `X-Bivrotha-App`, so a public source that lists app ids accepts the app (EV-70).

### Changed

- A secret key (`bvk_`) or management token (`bvpat_`) passed as the property key is refused with `credentialError` = `.api(status: 0, code: "secret_key_in_client")` (the initializer does not throw, so the client sends nothing and makes no request); a key that does not start with `bvp_` logs one warning, `propertyKey should start with bvp_`. The key is never printed. Docs and examples spell the keys `bvp_...` (public), `bvk_...` (secret) and `bvpat_...` (management).
- Feature-key examples use `features(["affinity:*", "intent"])` and a result like `{ "affinity:commerce.fashion": 0.7, intent: 2 }` instead of `interest.*`, which the edge never served. Glob rule: `*` matches any run of characters, including `/`, `.` and `:`.

### Migration

- Nothing to change for correct keys: a public key (`bvp_...`) is accepted as before. If you pass a secret key (`bvk_`) or management token (`bvpat_`) as the property key, replace it with the public key.
- If you read feature keys by `interest.*`, use `affinity:*` (the edge never served `interest.*`).

## [0.4.1] - 2026-12-19

### Added

- `recommendations(_:)` is the documented name of the full-response call (`recommend(_:)` stays); `recommend(candidateIds:)` returns `recommendations(...).items`.
- `Recommendations` carries `variant` and `personalized`.

## [0.4.0] - 2026-12-18

### Added

- Lookalikes: `lookalike(context, options)` (`POST /v1/lookalike`) and `lookalikeScore(seed)`
  (`POST /v1/lookalike/score`). Answers are aggregates over at least 50 neighbours; see
  docs/lookalikes.md. Scoring a known user (`accountId`/`userId`) needs a server secret key.
- `lookalike` / `lookalikeScore` send the visitor token (`setVisitorToken`) as `X-Bivrotha-Visitor`.
- `BivrothaError.api(status:code:)` carries the edge's error code, e.g. 403 `server_only` when a
  public key names a known user without a visitor token. Exhaustive `switch`es over `BivrothaError`
  need the new case.
- `RecommendRequest.candidates` and `Recommendations.removed` are covered by the shared conformance file.

## [0.3.0] - 2026-12-18

### Added

- `profile`, `preferences` / `setPreferences` / `clearPreferences`, and `maxAccountsPerDevice` (shared-device cap, default 3; the remote config value wins).
- `alias(previousId)` and `group(id, traits)`; after `group`, events carry `$group_id` (never the
  consent revoke notice). Same event shapes as the browser SDK.
- `refreshConfig()` reads `GET /v1/sdk-config`; `enabled: false` is the remote kill switch: held
  and queued events are purged and nothing is tracked until a later config re-enables it.
- App lifecycle: `appOpened(cold:)`, `appBackgrounded()` (tracks, then flushes) and, on UIKit,
  `attachLifecycle()` which wires both to the foreground/background notifications.
- `recommend(RecommendRequest)` sends the one recommend body (`subject`, `slot`, `catalog`, `strategy`, `itemId`, `filters`, `rules`, ...) and returns `Recommendations` (`recId`, `strategy`, `fallback`, items with `reason` and catalog fields).
- Flags ruleset v2: `decision`, `value(_:fallback:)` and `traits:` on `variant` (typed values, ordered rules, environments, schedules); `Flags.evaluate(_:_:)`, `FlagContext`, `FlagDecision`; `JSONValue` gains `.array` and `.object`. Rule-served variants are now returned (they were replaced by the default). Exposure is deduped per flag, variant and subject. Pinned to the engine by `sdk/flags-v2-vectors.json`.

### Changed

- `recommend(candidateIds)` sends `subject` (not `subjectId`) and the edge's default purpose. The new body call works with consent but without personalization: it sends no subject and gets a non-personal answer (trending, then popular).

## [0.2.0] - 2026-12-17

### Added

- `PrivacyInfo.xcprivacy` privacy manifest bundled as a package resource.
- `screen`, `openURL` (utm attribution), `setPushToken`, `setPersonalization`, `variant`, `features`, `recommend`, `refreshFlags`, `subjectId`, `Flags.bucket/evaluate/globMatch`, `uuidv7`.
- Optional `fetcher:` init parameter for read routes; `context.timezone`.

### Fixed

- Events now carry `purposes: ["PURPOSE_ANALYTICS"]`. Without it the edge rejected every event with `400 invalid_envelope`, and because 4xx is permanent the queue dropped them: 0.1.0 delivered nothing.
- Event ids are UUIDv7 (0.1.0 sent UUIDv4, which the edge rejects).

## [0.1.0]

First release.
