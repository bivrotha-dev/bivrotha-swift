# Bivrotha Swift SDK

iOS and macOS client for Bivrotha: consent-gated events with a persisted offline queue. iOS 13+, macOS 10.15+, Swift 5.9, no dependencies.

## Install

Swift Package Manager:

```swift
.package(url: "https://github.com/bivrotha-dev/bivrotha-swift", branch: "main")
```

## Known issue in 0.1.0

Events are built without a `purposes` field and the edge rejects them with `400 invalid_envelope` ([K7](https://bivrotha.com/docs/known-issues#k7)). The consent handling below is correct; until a release lists the fix in the changelog, send events through your backend (see the [React Native quickstart](https://bivrotha.com/docs/quickstarts/react-native) for the pattern).

## Usage

```swift
import Bivrotha

let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let bv = Bivrotha(propertyKey: "bvp_...", directory: dir)

await bv.track("app_open", ["source": .string("push")])
await bv.setConsent(.granted)      // from your consent screen and the ATT result
await bv.identify("u_123")
await bv.flush()                   // e.g. on scene background
bv.reset()                         // on sign-out
```

`init(propertyKey:directory:endpoint:batchSize:maxQueue:transport:)`: `endpoint` defaults to `https://edge.bivrotha.com`, `batchSize` 20, `maxQueue` 500; pass a `transport` closure in tests. Attribute values are `JSONValue`.

## Consent lifecycle

- Starts `unknown`: events wait in memory only; nothing touches disk or network.
- `denied`: queued events are dropped.
- `granted`: the queue is persisted (it survives restarts) and sent in batches to `https://edge.bivrotha.com/v1/batch?k=<key>`.
- Leaving `granted`: storage and the anonymous id are purged, and only a `consent.revoke` notice is sent.

Feed your consent screen's result (and the platform's tracking-permission result) into `setConsent`. The public `bvp_` key needs no verified domain from a native app.

## Documentation

- [React Native quickstart](https://bivrotha.com/docs/quickstarts/react-native)
- [Purposes and consent](https://bivrotha.com/docs/concepts/purposes)
- [SDK matrix](https://bivrotha.com/docs/sdks)
- [Known issues](https://bivrotha.com/docs/known-issues)
- Changelog: https://bivrotha.com/docs/changelog

## License

Apache-2.0.

This repository is a read-only mirror of the package in the Bivrotha monorepo. Open issues here; changes land upstream and sync automatically.
