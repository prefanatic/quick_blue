---
type: "Playbook"
title: "Use the BLE explorer and test profiles"
description: "Exercise device workflows and choose an integration test that proves the intended behavior."
tags: ["example", "testing"]

sources: [{"id": "source1", "resource": "../quick_blue/example/lib/src/ble_explorer_controller.dart"}, {"id": "source2", "resource": "../quick_blue/example/README.md"}, {"id": "source3", "resource": "../quick_blue/example/integration_test/ble_smoke_test.dart"}, {"id": "source4", "resource": "../quick_blue/example/integration_test/ble_characteristic_benchmark_test.dart"}, {"id": "lifecycle_tests", "resource": "../quick_blue/example/test/src/explorer_lifecycle_test.dart"}, {"id": "races", "resource": "../quick_blue/example/test/src/explorer_races_test.dart"}, {"id": "controls", "resource": "../quick_blue/example/test/widget_test.dart"}, {"id": "epoch_tests", "resource": "../quick_blue/example/test/src/explorer_gatt_epoch_test.dart"}, {"id": "cleanup_tests", "resource": "../quick_blue/example/test/src/ble_gatt_session_test.dart"}]
---

# Use the BLE explorer and test profiles

Run the explorer from `quick_blue/example` with `flutter run -d TARGET` after
root `flutter pub get`. It provides scan controls, device selection, service
inspection and characteristic interaction; its controller is a concrete lifecycle
reference, not a requirement to copy its UI into your app.

## Scan row updates

The explorer keeps devices in first-seen order. Repeated advertisements update
the stored result and the corresponding row. A device first scrolled into view
uses its latest merged result. New devices, selected-device name changes and
the scan countdown still refresh the page. Row listeners are created on demand
and cleared on the next scan or controller shutdown.

From `quick_blue/example`, run
`flutter test benchmark/scan_rows_test.dart --reporter expanded` to compare
visible and offscreen updates with 100 and 10,000 synthetic devices. Each case
reports tile builds across 30 updates and median wall time per update including
two widget pumps, after five warm-ups. This measures debug Flutter widget work
with a fake platform. Release frame times and BLE throughput require separate
device measurements.

## Explorer connection ownership

Repeated starts share one explorer scan. Stopping or shutting down during startup
prevents a pending start from acquiring a listener. A read that finishes after a
selection change cannot update the new selection, even when both peripherals
expose the same characteristic.

Choose **Default** in a scan menu to clear its override. A characteristic with
one supported write mode shows a disabled **No response** checkbox. On narrow
screens, the detail view lets you expand or resize the event log immediately.

The controller uses public `BluetoothDevice.connect(cancellationToken: ...)` and
`disconnect(timeout: ...)`, not raw platform calls or an extra terminal-event
waiter. One connect deadline covers preparation, the raw operation and its state
event (15 seconds by default). On timeout, the UI stops connecting and explicitly
requests client-local disconnect, allowing up to 3 seconds more for abandonment.
Selection switching and explicit disconnect use the same bounded release and
request detach once per controller-owned connection attempt. A selected but
never-connected device is not detached.

`dispose()` starts cleanup synchronously; owners that need completion can await
`controller.shutdown()`. Repeated shutdown calls share completion and do not
reconnect. Cleanup errors, including timeouts, remain available in
`controller.cleanupErrors` after shutdown; active UI cleanup errors are also
logged. `lastConnectionError` preserves the original typed connect failure.
Selection and attempt revisions guard UI work, while the public coordinator owns
operation supersession. The explorer does not adopt `maintainConnection`.

Late events from an abandoned selection do not restore its UI. Caller timeouts
and bounded cleanup are not proof that native work stopped or that a physical
link closed: another engine may remain attached. Fake-clock controller tests in
`test/src/explorer_lifecycle_test.dart` prove Dart ownership and UI behavior only.
Native callbacks lack portable request IDs, so arbitrary late events racing a
new same-device native attempt cannot be distinguished solely by Dart UI guards.

## GATT refresh and device changes

When a device reports a database change, the explorer clears its services,
values, write drafts, write modes and notification subscriptions. While
connected, it waits for bounded notification cleanup and any pending discovery
before fetching the new services. Multiple changes queue one refresh. If
discovery fails, use the manual refresh control. The explorer never repeats a
write automatically.

Switching devices or disconnecting retires the current results, even if you
return to the same device. A stopped notification listener cannot overwrite
a replacement. The controller records late errors in `gattErrors` without
changing the current view. Tests in `explorer_gatt_epoch_test.dart` and
`ble_gatt_session_test.dart` use simulated callbacks and cancellations. Native
operations may still finish after the UI has moved on.
See [database changes](gatt.md#database-changes-invalidate-snapshots).

## Characteristic value previews

The explorer and smoke reports format bytes as lowercase hex pairs separated
by single spaces. An empty value displays as `<empty>` in the explorer and as
an empty string in smoke reports. To measure formatting CPU on Linux, run
`dart compile exe benchmark/hex.dart -o /tmp/hex` from `quick_blue/example`
and run `/tmp/hex`. The benchmark excludes widget builds and Bluetooth I/O.

## Choose the right hardware test

For web, use `lib/web_bluetooth_hardware.dart` rather than the native scanning
explorer. The [browser runbook](web.md) covers gesture selection, safe profile
configuration, bounded loops, manual cancel/loss checks and JSON export.

| Test | Purpose | Important boundary |
| --- | --- | --- |
| `ble_smoke_test.dart` | Scan, connect, discover, read; opt-in write | Missing Bluetooth fails; no universally safe write |
| `android_multi_engine_test.dart` / `ios_multi_engine_test.dart` | Shared native ownership and handoff | Real known device required for BLE cases |
| `ble_ui_switch_test.dart` / `macos_ble_switch_test.dart` | Switch while connect is pending | Can skip on unavailable/unsupported setup |
| `ble_lifecycle_stress_test.dart` | Repeated scan/GATT/teardown races | Connectable readable targets needed |
| `ble_characteristic_benchmark_test.dart` | Throughput, timing, optional command-response | Missing Bluetooth fails; unconfigured/missing target can skip |

A skipped test is not verification. Capture the test's scenario and result, not
just its process exit code. Multi-engine runtime coverage is Android/iOS only.

## Advertisement-only smoke

From `quick_blue/example` on headless Linux:

```sh
QUICK_BLUE_HIDE_TEST_WINDOW=1 \
  xvfb-run -a flutter test integration_test/ble_smoke_test.dart -d linux \
    --dart-define=QUICK_BLUE_SMOKE_PROFILE=valve_lighthouse
```

This profile matches `LHB-*` names and a Lighthouse manufacturer prefix, and skips
connect/read by default. It proves advertisement matching, not GATT behavior.

## Targeted read smoke

Replace `DEVICE_ID` with a real connectable peripheral (shell example):

```sh
flutter test integration_test/ble_smoke_test.dart -d linux \
  --dart-define=QUICK_BLUE_SMOKE_DEVICE_ID='DEVICE_ID' \
  --dart-define=QUICK_BLUE_SMOKE_CONNECT_TIMEOUT_SECONDS=30
```

Smoke prefers common readable characteristics, then falls back to a discovered
readable one. Only enable write defines with a known safe command and writable
UUID pair. A benchmark requires the notify service/characteristic UUIDs; its
reported throughput is specific to your peripheral and host, not a plugin guarantee.

See [Dart defines](example-options.md) for integration-test inputs and defaults,
and [testing](testing.md)
for baseline, stress, multi-engine and Windows recipes.
