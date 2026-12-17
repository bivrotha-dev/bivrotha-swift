# Changelog

All notable changes to this SDK. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [semver](https://semver.org/) (see STABILITY.md).

## [Unreleased]

### Added
- `recommend(RecommendRequest)` sends the one recommend body (`subject`, `slot`, `catalog`, `strategy`, `itemId`, `filters`, `rules`, ...) and returns `Recommendations` (`recId`, `strategy`, `fallback`, items with `reason` and catalog fields).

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
