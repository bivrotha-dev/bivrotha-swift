# Changelog

All notable changes to this SDK. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [semver](https://semver.org/) (see STABILITY.md).

## [Unreleased]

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
