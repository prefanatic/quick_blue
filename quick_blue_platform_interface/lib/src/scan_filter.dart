import 'dart:typed_data';

import '../models.dart';
import 'bluetooth_uuid.dart';

/// Builds a reusable service-data predicate for a scan.
///
/// Takes one defensive snapshot of the filter prefixes. Equivalent UUID
/// spellings can specify different prefixes, any of which may match.
bool Function(BlueScanResult) compileServiceDataFilter(ScanFilter filter) {
  final data = filter.serviceData;
  if (data == null || data.isEmpty) return (_) => true;

  // Keep exact-only keys distinct from canonical UUIDs, and never cache
  // arbitrary UUIDs from incoming advertisements across scans.
  (bool, String) key(String uuid) {
    final canonical = canonicalBluetoothUuid(uuid);
    return (canonical != null, canonical ?? uuid);
  }

  final prefixes = <(bool, String), List<Uint8List>>{};
  for (final entry in data.entries) {
    (prefixes[key(entry.key)] ??= []).add(entry.value);
  }
  return (result) {
    for (final entry in result.serviceData.entries) {
      final candidates = prefixes[key(entry.key)];
      if (candidates == null) continue;
      for (final prefix in candidates) {
        if (_startsWithBytes(entry.value, prefix)) return true;
      }
    }
    return false;
  };
}

/// Returns whether advertised service data matches a scan filter.
///
/// Filter entries use OR semantics. Each value is a payload prefix, and an
/// empty value matches any payload advertised for the corresponding UUID.
bool matchesServiceDataFilter(
  Map<String, Uint8List>? filter,
  Map<String, Uint8List> advertisedServiceData,
) {
  if (filter == null || filter.isEmpty) {
    return true;
  }

  return filter.entries.any(
    (filterEntry) => advertisedServiceData.entries.any(
      (advertisedEntry) =>
          matchesBluetoothUuid(filterEntry.key, advertisedEntry.key) &&
          _startsWithBytes(advertisedEntry.value, filterEntry.value),
    ),
  );
}

bool _startsWithBytes(Uint8List data, Uint8List prefix) {
  if (data.length < prefix.length) {
    return false;
  }
  for (var index = 0; index < prefix.length; index++) {
    if (data[index] != prefix[index]) {
      return false;
    }
  }
  return true;
}
