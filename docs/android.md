---
type: "Reference"
title: "Android companion association"
description: "Keep companion UI separate from BLE connections and check OS support."
tags: ["android", "companion"]

sources: [{"id": "source1", "resource": "../quick_blue_core/lib/src/quick_blue.dart"}, {"id": "source2", "resource": "../quick_blue_platform_interface/lib/models.dart"}, {"id": "source3", "resource": "../quick_blue/test/quick_blue_android_test.dart"}, {"id": "source4", "resource": "../quick_blue/android/src/main/kotlin/com/example/quick_blue/QuickBluePlugin.kt"}, {"id": "broker", "resource": "../quick_blue/android/src/main/kotlin/com/example/quick_blue/AndroidGattBroker.kt"}, {"id": "lifecycle", "resource": "../quick_blue/android/src/test/kotlin/com/example/quick_blue/AndroidLifecycleTest.kt"}, {"id": "channels", "resource": "../quick_blue/test/android_channel_lifecycle_test.dart"}]
---

# Android companion association

Use `QuickBlue.companion` for Android companion-device association, not as a
replacement for normal BLE scanning or GATT ownership. Check `isSupported()`
before offering Android-only association UI. Support depends on OS capabilities.

Dart fragment in an async function:

```dart
if (await QuickBlue.companion.isSupported()) {
  final associations = await QuickBlue.companion.associations();
  print('associated devices: ${associations.length}');
}
```

The facade also exposes `associate(CompanionAssociationRequest(...))` and
`disassociate(associationId)`. Select request filters appropriate to your product;
an association does not replace `device.connect()` or permissions setup.
Dart method-channel tests verify result mapping, not the user's system picker on
hardware.[^source3] Companion filters accept short service UUIDs such as
`180d`. Android expands them before creating the system scan filter.[^lifecycle]

## Version-sensitive BLE behavior

- API 26 is the plugin minimum.
- LE L2CAP requires API 29+.
- Native service-change callbacks require API 31+.
- Runtime scan/connect permission rules change at Android 12.
- Final-client disconnect reconciliation is Android-specific, not a universal
  platform guarantee.

A service change retires active and queued discoveries for the old database.
The broker waits for the active callback or timeout before starting a retry,
so an old service tree cannot satisfy that retry. When a failed notification
change also fails to restore local delivery, the broker drops the unusable
claim so a later enable can retry.[^broker][^lifecycle]

## GATT link-loss failures

Android can complete a read, write or notification update with a GATT failure
status shortly before it reports the disconnect. A failed operation carries
`QuickBlueFailureReason.remoteDisconnected` when the device's latest connection
event is a disconnect. For native statuses 8, 19 and 133, the wrapper waits at
most one second for that event before it reports the failure; other statuses
report at once. Operation status 8 on a link that stays connected means
insufficient authorization. Status 8 on the connection callback means a
link timeout.[^channels]
Operations rejected with native `Disconnected` are typed the same way, with the
`invalidState` code. The exception keeps its native status, and the reason does
not permit a write replay.[^source3]

`disconnect()` for a device this engine no longer holds completes with a
disconnected state event; it does not throw.

If an accepted operation receives no callback for 30 seconds of Android
uptime, the broker closes the shared GATT and fails pending operations for
all engines using that device. Reconnect before issuing more operations.
A late callback from that GATT cannot settle a new request.[^broker][^lifecycle]

Detaching one engine from a shared connection removes its queued work. An
already submitted write may still reach the device. A refused or failed
service discovery fails the request, even if no services were reported.
MTU errors identify the requesting device.[^lifecycle][^channels]

## L2CAP sockets

One Android plugin instance supports one opening or open socket per device.
Subscribe once to the buffered socket stream and always close the sink.
Local sink close gives queued writes up to 15 seconds to finish before
aborting the socket. A disconnect or engine teardown can abort sooner.
The sink close call itself returns immediately. Keep listening for errors
and stream completion. A successful local write cannot confirm peer receipt.
Write and close bridge failures reach the stream as errors. A remote close
ends the stream and retires the sink. Cancelling a stream subscription alone
does not close the socket.[^channels]

See [platform setup](platform-setup.md), [pairing](pairing.md),
[connections](connections.md), and [capabilities](capabilities.md).

[^source3]: Android Dart host-API mapping tests.
[^broker]: Android GATT queue and shared connection ownership.
[^lifecycle]: Android JVM lifecycle tests with simulated callbacks.
[^channels]: Android Dart channel and socket lifecycle tests.
