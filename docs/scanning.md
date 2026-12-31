---
type: "Reference"
title: "Scan results and filters"
description: "Own scanning through subscriptions and select portable or native scan controls."
tags: ["scan", "filters"]

sources: [{"id": "source1", "resource": "../quick_blue_platform_interface/lib/src/scan_lifecycle.dart"}, {"id": "source2", "resource": "../quick_blue_platform_interface/lib/models.dart"}, {"id": "source3", "resource": "../quick_blue_platform_interface/test/quick_blue_platform_scan_test.dart"}, {"id": "source4", "resource": "../quick_blue_linux/lib/quick_blue_linux.dart"}, {"id": "matcher", "resource": "../quick_blue_platform_interface/lib/src/scan_filter.dart"}, {"id": "benchmark", "resource": "../quick_blue_platform_interface/benchmark/scan_service_data.dart"}, {"id": "manufacturer", "resource": "../quick_blue_linux/benchmark/manufacturer_scan.dart"}, {"id": "session", "resource": "../quick_blue_linux/lib/src/scan_session.dart"}]
---

# Scan results and filters

These scan APIs are native-only. On [web](web.md), invoke
`QuickBlue.requestDevice` directly from a gesture. Chooser results are authorized
device handles, never fabricated advertisement telemetry.

Choose `QuickBlue.scan()` for device handles, or `scanResults()` for advertisement
name, RSSI, service UUIDs, service data and manufacturer bytes.

## Example

Dart fragment in an async scope; imports: `dart:typed_data` and `quick_blue.dart`.

```dart
final subscription = QuickBlue.scanResults(
  scanFilter: ScanFilter(
    rssi: -80,
    serviceData: <String, Uint8List>{'180a': Uint8List(0)},
  ),
  scanOptions: const ScanOptions(
    allowDuplicates: false,
    scanMode: ScanMode.balanced,
  ),
).listen(
  (result) => print('${result.name}: ${result.rssi}'),
  onError: (Object error) => print('scan failed: $error'),
);
// Keep the subscription while the feature is active; cancel on teardown.
await subscription.cancel();
```

Service-data values match payload prefixes; an empty value matches any data for
that UUID. Multiple service-data entries use OR semantics. Service-data filtering
is distinct from filtering the advertised service UUID list.

Managed scans retain a defensive copy of the service-data filter for each
subscription. The shared matcher indexes multi-entry copies by UUID on
first use. Equivalent UUID spellings can supply different prefixes. Any one
of them can match. Implementers can pass the same `ScanFilter.serviceData`
copy to `matchesServiceDataFilter` throughout a scan. Caller-owned mutable
maps still reflect key changes on each call.[^matcher]

For an existing result and a non-null filter snapshot, use
`BlueScanResult.matchesServiceData(result, snapshot)`. Managed scans use
this helper to check prefixes directly against the built-in result's stored
bytes. The public `result.serviceData` getter still copies the payloads.
Custom results continue to supply their own getters.[^source2]

The [scan benchmark](https://github.com/prefanatic/quick_blue/blob/master/quick_blue_platform_interface/benchmark/scan_service_data.dart)
times managed filtering of 10,000 synthetic results, including subscription
setup and teardown. It excludes radio latency and native decoding.[^benchmark]

[^source2]: Scan result model and service-data matching helper.
[^matcher]: Service-data matcher implementation.
[^benchmark]: Dart scan lifecycle benchmark and reproduction commands.

## Ownership and native options

- A returned scan stream is single-subscription. Call `scanResults()` again for
  another listener; compatible listeners share native scanning.
- Managed scans check the RSSI threshold and duplicate policy before reading
  service data. With `allowDuplicates: false`, each subscription remembers
  only device IDs it has emitted. A weak advertisement or a payload mismatch
  leaves that device eligible for a later match.[^source1]
- A differing active filter/options request is rejected; cancel the old scan
  subscriptions before replacing their settings.[^source3]
- The final cancellation stops scanning. Do not use deprecated `startScan` /
  `stopScan` to manage new code.
- `ScanOptions` exposes `android`, `darwin`, `linux`, and `windows` option objects.
  Native knobs include Android PHY, Darwin solicited services, Linux pathloss,
  and Windows signal-strength timing. Omitted common values preserve defaults.
- Linux option forwarding has dedicated filter/default unit tests in
  `quick_blue_linux/test/scan_session_test.dart`; mocked forwarding is not
  hardware verification.[^source4]

If scanning is empty, check permissions, power, advertisements, and overly narrow
filters. [Testing](testing.md) includes an advertisement-only profile.

[^source1]: Shared managed scan filter and duplicate tracking.
[^source3]: Shared scan lifecycle tests.
[^source4]: Linux facade delegating to `lib/src/scan_session.dart`.

## Linux adapter selection

The [operator CLI](quickstart.md#headless-linux-operator-workflow) requires an explicit
adapter and service filter for scanning. It retains full `BlueScanResult`
objects keyed by device ID and emits JSON including service data in hex;
names never decide identity. `--device` must match a result from the current
scan. Service-filter absence in an advertisement can legitimately exclude a
device that has that GATT service after connecting. Scan-only mode never pairs
or connects. Canceling its subscription stops this client's scan ownership.

Linux compiles service UUID filters once per scan and compares each updated
BlueZ UUID list directly. Returned service IDs remain lowercase dashed strings.
To measure local filtering, run `dart compile exe
quick_blue_linux/benchmark/scan_uuid.dart -o /tmp/scan-uuid` at the workspace
root, then run `/tmp/scan-uuid`. Its synthetic updates exclude D-Bus decoding
and radio work.

Construct `QuickBlueLinux(adapterAddress: '02:00:00:00:00:01')` and register
that instance with `QuickBluePlatform.instance = platform` (import the platform
interface as well as core and Linux); the address is a
synthetic placeholder, not a discovered device. `await platform.adapters()`
returns immutable address/power snapshots. Neither call powers on an adapter.
Omitting the selector retains the first-powered default and `registerWith()`
continues to use that default for Flutter registration. A requested missing,
unpowered or removed adapter never falls back to another. Scan results and
device resolution are scoped to an explicit selection, including when multiple
adapters know the same remote address; foreign add/remove events cannot replace
or clear the selected device. Stop retains the adapter
that started discovery even if availability changes. A failed native stop keeps
that exact target for retry, while local result watches are canceled. Direct Linux
start/stop requests are serialized in call order: a start waits for preceding
stop completion and releases any retained scan before selecting a new adapter.
A queued stop after an in-flight start releases that scan after start completes;
old cleanup cannot clear a newer scan's filters or target. A failed release is
observable and must succeed before a replacement scan starts. Shutdown uses the
same queue; it does not abort stalled native calls. Local BlueZ fakes test
these contracts; adapter removal/radio behavior remains unverified.[^source4]

The [scan lifecycle regressions](https://github.com/prefanatic/quick_blue/blob/master/quick_blue_linux/test/scan_session_test.dart)
hold native start/stop replies, inject a failed stop, remove/replace adapters and
assert retries, queued starts, independent filter/watch state and final stop calls.

Linux checks service-data prefixes before building a result. Other active
filters can still require manufacturer data or advertised service UUIDs.
To measure filtering and result delivery on synthetic updates, compile
`dart compile exe quick_blue_linux/benchmark/rejected_scan.dart -o /tmp/rejected-scan`
from the workspace root and run `/tmp/rejected-scan`. The benchmark counts UUID
list reads and excludes D-Bus decoding and radio traffic.

Linux checks RSSI, pathloss and pattern before manufacturer prefixes. Each
update that needs manufacturer bytes decodes them once and uses that same
snapshot for matching and result construction.[^session] To compare CPU time
and decoder calls across RSSI pass rates, run
`dart compile exe quick_blue_linux/benchmark/manufacturer_scan.dart -o /tmp/manufacturer-scan`
from the workspace root, then run `/tmp/manufacturer-scan`. This uses BlueZ's
Dart decoder with a synthetic D-Bus property cache. It excludes live bus traffic
and native discovery filtering, which can reduce the number of weak updates
that reach Dart.[^manufacturer]

[^session]: Linux scan filtering and result assembly.
[^manufacturer]: Linux manufacturer scan benchmark.
