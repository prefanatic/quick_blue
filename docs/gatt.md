---
type: "Reference"
title: "Discover, write and subscribe"
description: "Use opt-in snapshot-bound submissions, explicit write framing and subscription-owned notifications."
tags: ["gatt", "notifications", "writes"]

sources: [{"id": "source1", "resource": "../quick_blue_platform_interface/lib/src/bluetooth_gatt.dart"}, {"id": "source2", "resource": "../quick_blue_platform_interface/lib/src/bluetooth_characteristic.dart"}, {"id": "source3", "resource": "../quick_blue_platform_interface/test/bluetooth_gatt_test.dart"}, {"id": "routing", "resource": "../quick_blue_platform_interface/lib/src/characteristic_lifecycle.dart"}, {"id": "retained", "resource": "../quick_blue_platform_interface/test/retained_characteristic_value_stream_test.dart"}, {"id": "settlement", "resource": "../quick_blue_platform_interface/test/bluetooth_notifications_test.dart"}, {"id": "darwin-writes", "resource": "../quick_blue_darwin/darwin/quick_blue_darwin/Sources/quick_blue_darwin/QuickBlueDarwinPlugin.swift"}]
---

# Discover, write and subscribe

## Resolve a characteristic

On [web](web.md), select a device with all required services declared first.
Discovery is restricted to browser-authorized primary services. Cancel
notifications before rediscovery; rediscover after reconnect. Browser deadlines
bound settlement, not physical promise cancellation. Browser writes without
response complete on the browser promise, not a peripheral application ACK;
maximum write length is unknown (`null`).

On Linux, BlueZ may report `ServicesResolved` before the first discovery.
The plugin records this state without walking the service list. Discovery
records a fingerprint of the services and characteristics. Subsequent
resolved events compare against it until invalidation or disconnect.
Losing resolution still invalidates cached characteristics. The Linux plugin
formats service and characteristic UUIDs directly from BlueZ bytes in lowercase
dashed form. It reads the current bytes each time it builds the fingerprint.

Dart fragments below assume a connected `device`, real UUIDs, and `quick_blue.dart`
imported. Inspect `BluetoothService.characteristicDetails` for read/write/subscribe
support before performing an operation.

```dart
final gatt = await device.discoverGatt();
final characteristic = gatt.characteristic(characteristicId, service: serviceId);
final value = await characteristic.read();
```

Omit `service` only when the UUID identifies one characteristic across the snapshot.
Missing or duplicate UUIDs produce `notFound` or `ambiguous`. If multiple
instances have the same service and characteristic UUIDs, specifying the
service still leaves the result ambiguous.
`hasCharacteristic(uuid, service: ...)` stops at the first match, even when
multiple instances are present. It returns `false` for a missing UUID and
still throws `invalidState` for an invalidated snapshot.[^source1][^source3]

The first lookup scans the snapshot directly. Repeated lookups cache integer
hashes of canonical UUIDs for the services and characteristics they inspect.
Every hash hit still requires a UUID comparison. Resolution remains linear in
the number of entries, with fewer string conversions. The cache lives only as
long as the immutable snapshot. Invalidation still rejects new lookups.

To measure local lookup costs, run `dart compile exe
quick_blue_platform_interface/benchmark/gatt_lookup.dart -o /tmp/gatt-lookup`
from the workspace root, then run `/tmp/gatt-lookup`. The benchmark includes
snapshot construction and excludes radio traffic and service discovery.
Run `/tmp/gatt-lookup --rss` to measure process memory growth while holding
256 snapshots. This includes runtime heap slack.

A native discovery failure rejects callers waiting for the snapshot, even if
some services have already arrived. A retry starts a fresh discovery.

When implementing a backend that can receive notifications during reads,
override `readCharacteristicValue` to return the native reply directly. The
legacy event-based fallback cannot distinguish the read reply from another
value for the same characteristic.

## Snapshot-bound submissions

The [headless CLI](quickstart.md#headless-linux-operator-workflow) resolves the operator's
characteristic under the selected service with `boundCharacteristic`. Discovery
alone performs no attribute read/write. `--read`, `--write-hex` and
`--notify-seconds` are separate opt-ins. The CLI awaits acknowledged writes
without inventing framing or safe payloads. Notification errors propagate and
the subscription is canceled before disconnect; merely waiting an interval
does not assert that any value arrived. Protected IO failures do not silently
pair in this example (see [pairing](pairing.md#headless-linux-agent-lifecycle)).

`gatt.boundCharacteristic(characteristicId, service: serviceId)` is opt-in.
After a reported service-database change, new reads, writes and explicit
notification changes fail with `invalidState` before platform submission.
`notifications()` checks at listen time, including a retained stream. Rediscover
and resolve a fresh bound handle. Every native submission rechecks validity,
including retries after coordinated security recovery and notification setup
waiting behind earlier lifecycle work. Invalidation during recovery prevents the
retry with `invalidState`; it does not undo the first rejected request or disable
security recovery for valid or direct-ID handles. Chunked writes check each chunk; already
submitted IO is not rolled back. Raw `valueStream` routing and active notification
subscriptions are not automatically ended by this guard.

Existing `gatt.characteristic()` and device direct-ID APIs remain unbound:
resolving an invalid snapshot is rejected, but a previously resolved ID-only
handle does not gain the new guard. Disconnect/reconnect alone retains the
existing snapshot generation policy; it is not an invalidation event. Pure-Dart
tests and Linux fake-client call counters check these guards; they do not test
remote device behavior.[^source1][^source2]

The [held-recovery regressions](https://github.com/prefanatic/quick_blue/blob/master/quick_blue_platform_interface/test/snapshot_security_retry_test.dart)
cover invalidation during read, write, explicit notification change and stream
setup recovery, plus direct-ID and still-valid bound controls. These check platform
submission counts and terminal stream errors, not native security negotiation.

## Notifications own their teardown

```dart
final notifications = characteristic.notifications().listen(
  (value) => print('received ${value.length} bytes'),
  onError: (Object error) => print('notifications failed: $error'),
);
// Keep listening while needed; cancellation releases the notification claim.
await notifications.cancel();
```

Concurrent listeners share native setup. The final listener requests its release.
Devices without notification listeners or pending setup or release skip the
shared notification table scan on disconnect.[^routing]
A reported disconnect ends the device's notification streams. After reconnecting,
subscribe again. A late setup completion or cancellation from the old connection
cannot acquire or disable the new subscription's claim in Dart.[^settlement]
A late security failure from a retired notification setup cannot initiate
pairing on a new connection. This does not cancel pairing already submitted
to the operating system.

On Windows, a pending notification change stays reserved across engine
detach. If an enable succeeds after the caller leaves, the remaining host
attempts to disable the descriptor unless another engine has claimed it.
A failed cleanup remains eligible for retry.

Linux tracks native claims independently of replaceable property watches and
discovery caches. Same-UUID rediscovery can resolve a different native endpoint:
successful setup records that acquisition and attempts to retire obsolete targets.
Different BlueZ wrappers can also address the same native endpoint. After any
retirement attempt, setup confirms the current acquisition with `StartNotify`
(accepting `AlreadyExists`) before reporting success, so retirement cannot undo
its own successful setup. Confirmation failure propagates after attempting to
release acquired claims; failed releases remain recorded for retry. This may
briefly interrupt this client's notifications during rediscovery; it is not an
atomic native handoff.
An obsolete target's stop failure is logged without preventing current-target
release; failed releases remain recorded for a later attempt.
Queued client release follows pending reconfiguration in the
same lifetime, but cannot stop a newer generation's claim. The
[fake-BlueZ regressions](limitations.md#linux-gatt-teardown-characterization)
are not proof of hardware cleanup or notification delivery. Use
`valueStream` plus `setNotifiable(...)` only when setup/teardown must be managed
separately (listen before enabling).

A terminal setup failure emits one error followed by `done`, even when the
listener does not cancel on error. Values buffered while enabling are discarded
on failure. A new subscription can retry setup; the failed subscription has no
acquired claim to release. A conflicting notification/indication mode also
terminates only the rejected stream and leaves the active owner's claim intact.
[^routing][^settlement]

While connected, cancelling a subscription during setup waits for setup to settle.
A late success releases that subscription's acquired claim exactly once; a late
failure releases no claim. Concurrent same-mode listeners still share setup,
and only the final owner disables updates. This does not abort native setup or
add a setup deadline: if setup never settles, cancellation can remain pending.
Controlled-future regressions prove this Dart stream/claim state machine, not
Bluetooth readiness or native/hardware notification delivery.[^routing][^settlement]

## Raw value streams are reusable

Use `device.characteristicValueStream` to observe all characteristics for one
device. The default platform routes updates only to listeners for that device
and to global listeners. Each stream receives events in order. The final
cancellation removes the device stream's route, and listening again restores
it without replaying missed events. A platform that overrides the global
stream still supplies the source for device filtering.[^routing]

`characteristic.valueStream` is a broadcast stream for raw value updates. Retain
the returned stream if convenient. Dart registers a route only while there
are listeners. After cancelling its final subscription, you
can listen to that same stream again and receive newly arriving matching values.
Cancellation removes that listener's Dart routing interest, not the stream's
ability to be reused.[^routing]

This fragment assumes the connected `characteristic` above; native update
setup/teardown is managed separately:

```dart
final values = characteristic.valueStream;
final first = values.listen((value) => print('first: ${value.length} bytes'));
await first.cancel();
final resumed = values.listen((value) => print('resumed: ${value.length} bytes'));
// Receive future updates while listening, then release this subscription.
await resumed.cancel();
```

Dart caches up to 1,024 UUID spellings per isolate for characteristic
routing. Spellings longer than 64 UTF-16 code units bypass the cache.
Eviction can require a fresh normalization. Existing subscriptions still
match the same UUIDs. To measure local retention, compile
`quick_blue_platform_interface/benchmark/uuid_retention.dart` with
`dart compile exe` on Linux and pass a distinct key count such as
`50000` and an optional repeated working set size such as `64`.

There is no cached-value replay guarantee, and getter results are not guaranteed
to have stable object identity. A fresh getter obtained after cancellation works
alongside the retained old stream: when both are listened to, both receive matching
updates. Cancelling either stream's listeners must not remove the other's routing.
Multiple listeners on one retained stream are also supported; cancelling one
leaves the others active, and the stream remains reusable after all cancel.
Regression tests cover old/fresh overlap with cancellation in either order and
a further getter during overlap.[^retained]

Routing normally matches device, service and characteristic. Legacy events with
an empty service ID match that device and characteristic across service-scoped
streams for compatibility; they do not establish which service produced the
value. The router groups streams by device and characteristic so a legacy event
only visits services registered for that pair. It notifies an exact empty-service
stream first, followed by the other matching services in registration order.
Cancelling the last scoped listener leaves global callbacks and broadcast events
active. The old/fresh overlap tests cover both event shapes.[^routing][^retained]

To measure Dart routing locally, compile
`quick_blue_platform_interface/benchmark/legacy_value_routing.dart` with
`dart compile exe`. Run the executable without arguments for elapsed time or
with `--cpu` on Linux for process CPU time. Add `--idle` to exercise events
without listeners. These synthetic calls exclude native transport latency.

Raw stream listening, cancellation and re-listening do not enable or disable
native notifications. Use `setNotifiable(...)` explicitly, or prefer
`notifications()` for subscription-owned setup/teardown. Reusable Dart routing
does not change native notification behavior or ensure that a peripheral sends
anything. These regression tests inject platform value events and verify Dart
delivery only; they neither prove hardware notification delivery nor exercise
native notification setup/teardown. See [verification boundaries](testing.md#report-evidence-not-assumptions).

## Writes are application protocol operations

`write(bytes, BleOutputProperty.withResponse)` submits one write. For a protocol
that expects multiple writes, explicitly choose its frame size:

```dart
await characteristic.writeInChunks(
  firmwareBlock,
  BleOutputProperty.withResponse,
  chunkSize: 20,
);
```

Here `firmwareBlock` is a Uint8List and `20` is an illustrative protocol choice.
Chunks are serial; the first failure stops the future. This is not ATT long-write,
does not add reassembly metadata, and cannot infer peripheral framing.
Without-response completion is not a peripheral acknowledgement or universal
backpressure. When supported, negotiated MTU minus 3 is a common ATT payload
upper bound, not a recommended application frame size.

Query `await characteristic.maximumWriteValueLength(mode)` after connecting
and again after reconnecting. Darwin returns CoreBluetooth's per-mode maximum;
Android, Linux and Windows return `null` (unknown), not an MTU-derived guess.
Darwin queries CoreBluetooth's `maximumWriteValueLength(for:)` independently for
each mode, so acknowledged and unacknowledged writes may have different limits.
A transport limit does not guarantee a characteristic's application-level length.

### Write payload limits and backpressure

Writes without response never confirm receipt or processing by the peripheral:

| Platform | Future completion and backpressure |
| --- | --- |
| iOS/macOS | Waits while CoreBluetooth's buffer is full. `peripheralIsReady(toSendWriteWithoutResponse:)` resumes the per-peripheral FIFO queue. Completes after native handoff. Rejects oversized writes against the native limit for the selected mode. |
| Android | The shared per-device GATT queue serializes operations and completes on `onCharacteristicWrite`. Failure to initiate or a failing native status is an error, not a successful handoff. |
| Linux | Completes on the BlueZ `WriteValue` D-Bus reply with type `command`. BlueZ busy/in-progress and other errors propagate; no automatic busy retry. |
| Windows | Completes when WinRT `WriteValueAsync` returns success for `WriteWithoutResponse`. Failing communication statuses and native errors propagate; no automatic busy retry. |

Await writes sequentially. Darwin shares the queue across engines and
characteristics for each peripheral. Disconnect or engine detach rejects that
client's unsent writes. Service invalidation rejects unsent writes for affected
services. A native disconnect rejects all unsent writes. Quick Blue does not
replay these writes after reconnect.[^darwin-writes]

No readiness timeout exists; a write can remain pending until readiness or one
of these failures. Writes with response await the platform's acknowledged result.
Chunked writes add no automatic reassembly or application acknowledgements.
The [native write tests](https://github.com/prefanatic/quick_blue/blob/master/quick_blue_darwin/darwin/quick_blue_darwin/type_check/Tests/NativeWriteTests/NativeWriteTests.swift)
use framework stubs to verify queue order, repeated buffer limits, completion,
and cleanup. These tests do not prove hardware delivery or OTA completion.

## Linux characteristic lookup cost

For an uncached GATT operation, the Linux backend decodes each requested
UUID once and compares it directly with BlueZ UUIDs. Cached operations
continue to reuse the resolved target. To measure local processing on Linux
with a simulated peripheral, run these commands from the workspace root
after dependency setup.

```sh
dart compile exe quick_blue_linux/benchmark/cold_gatt.dart -o /tmp/cold-gatt
/tmp/cold-gatt
```

The benchmark checks each returned byte and reports median process CPU
time for sequential reads with and without cached targets. It excludes
D-Bus and radio delays.

## Database changes invalidate snapshots

On `device.gattServiceChangedStream`, replace your snapshot by rediscovering the
complete database. Old snapshots have `isValid == false`; resolving from them
throws `invalidState`. A change during discovery cancels that discovery with
`cancelled` so the caller can retry.[^source3] On the same connection,
a retry waits for the previous host call to settle before listening for
new results. A disconnect releases that wait and cancels the queued retry.
A caller deadline by itself cannot abort the host call.

Darwin identifies invalidated services; other supported implementations can emit
an empty list meaning the database changed, not that nothing changed. Serialize
refresh work, await it, and surface failures instead of discarding an async
listener future. See [capabilities](capabilities.md) for OS gates.

On Linux, resolved BlueZ characteristic targets are cached per device and
canonical service and characteristic UUID pair. Device cleanup or database
invalidation drops only that device's targets. Notification ownership remains
independent of the lookup cache. To measure local cleanup, compile
`quick_blue_linux/benchmark/gatt_cache.dart` with `dart compile exe`. The
benchmark uses fake BlueZ devices and excludes D-Bus and radio delays.

[^source3]: GATT discovery, invalidation and chunked-write tests.
[^source1]: GATT resolvers, including the opt-in snapshot-bound handle.
[^source2]: Submission guards for reads, writes and notifications.
[^routing]: Raw value controller registration, identity-safe cancellation and event dispatch.
[^retained]: Injected-event regressions for retained streams and overlapping listeners; no native notification calls.
[^settlement]: Controlled-future notification setup, cancellation, retry, shared ownership and conflicting-mode regressions; Dart lifecycle evidence only.

[^darwin-writes]: Darwin native write queue, readiness callback, and lifecycle cleanup.
