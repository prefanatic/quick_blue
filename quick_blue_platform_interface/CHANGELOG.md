## Unreleased

- Skip unrelated device listeners when dispatching connection and discovery events.
- Index multi-UUID service-data filter snapshots on first use.
- Route connection events to waiting operations by device.

- Skip notification cleanup when a disconnected device has no listeners
  or pending notification operations.
- Emit one error followed by done after terminal notification setup failure,
  without requiring consumer cancellation. Preserve pending-setup claim cleanup
  and shared notification ownership; no native abort or setup deadline is added.

- Stop GATT presence checks at the first match and avoid constructing
  errors for missing characteristics.
- Cache UUID hashes for repeated GATT lookups within each discovery snapshot.

- Bound the UUID cache used by characteristic streams.
- Keep the internal `BluetoothGatt` fixture constructor compatible with callers
  that do not provide snapshot invalidation.
- Add `BluetoothReconnectionPolicy` and subscription-owned managed connection
  lifecycle coordination with bounded exponential backoff.
- Add `BlueScanResult.matchesServiceData` and avoid copying advertised payloads
  when managed scans match service-data snapshots.
- Skip service-data checks for weak or already emitted advertisements when
  managed scan filters exclude them.
- Add explicit chunked characteristic-write helpers with caller-selected
  framing and serial failure behavior.
- Route private discovery events only to the matching device operation.
- Cancel pending service discovery when its device disconnects and allow a
  later discovery attempt to start a new platform request.
- Add `QuickBlueSecurityException` and portable security-error reasons with
  original native error identity.
- Add per-device security recovery coordination, bounded managed-operation
  retries, explicit recovery results, and terminal user-action signaling.
- Route device-level characteristic updates directly to interested listeners.

- Add SDK-neutral typed Bluetooth operation observation with lifecycle outcomes
  and aggregate measurements for telemetry adapters.
- Add composite and characteristic-value observers, safe failure metadata,
  connected-device service UUID context, and a distinct stopped-stream outcome.
- Add typed, aggregate-only Darwin CoreBluetooth restoration observations.
- Preserve Future error propagation and source stream broadcast, synchronous,
  and non-terminal-error behavior while observing operations.
- Add service-data UUID and payload-prefix filters to `ScanFilter`, with shared
  matching semantics for managed and raw platform scan streams.
- Retry temporarily busy shared connections internally and remove the
  app-facing connection-conflict policy and timeout parameters.

## 0.5.0 - 2026-07-10

- Reject overlapping connection operations for the same device while allowing
  different devices to operate concurrently.
- Cover notification and discovery failure/retry lifecycle behavior.
- Add a self-contained strict analyzer configuration.
- Share notification ownership across concurrent characteristic listeners.
- Coalesce concurrent service discovery for the same device.
- Add lifecycle-managed scanning, Bluetooth state, device, GATT,
  characteristic, pairing, and companion-association APIs.
- Add scan filters and options, service data, characteristic metadata, and
  service-scoped characteristic values.
- Add typed operation failures and value-like models.
- Remove the legacy method-channel fallback in favor of federated platform
  implementations.
