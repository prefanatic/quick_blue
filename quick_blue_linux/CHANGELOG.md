## Unreleased

- Decode Linux manufacturer data at most once per scan update and skip it for weak signals below the RSSI threshold.
- Match connected Linux devices without formatting every service UUID.
- Skip the Linux GATT service list traversal on resolution before discovery.
- Format Linux scan and GATT UUIDs directly from BlueZ bytes.

- Map BlueZ authorization failures into cross-platform security recovery.
- Compare BlueZ service UUIDs directly against per-scan filters.
- Apply service-data UUID and payload-prefix filters to scan results.
- Clear resolved Linux GATT targets by device without scanning other peers.
- Stage one outgoing L2CAP chunk at a time, including after a stalled write.
- Skip result construction on service-data filter misses.
- Share BlueZ connections across Flutter engines using serialized per-engine
  D-Bus memberships, and disconnect physically only after the final client.
- Drain Linux L2CAP receive bursts across bounded event-loop turns without
  waiting a full poll interval after every 64 reads. Keep regular polling
  when any listener pauses to limit additional buffering.
- Skip repeated UUID formatting on uncached GATT lookups.

## 0.5.0 - 2026-07-10

- Retain `isInitialized` as a deprecated read-only compatibility getter so
  callers cannot mutate internal lifecycle state.
- Add a self-contained strict analyzer configuration.
- Report MTU requests as unsupported instead of returning an unverified value.
- Make initialization single-flight and route asynchronous cleanup failures to
  logging handlers.
- Accept advertisements whose RSSI equals the configured minimum threshold.
- Bring the BlueZ implementation up to the current QuickBlue API.
- Add Bluetooth state, scan filters, service data, connected devices, pairing,
  service discovery, and characteristic operations.
- Improve repeated scanning, characteristic lookup, and notification
  throughput.
