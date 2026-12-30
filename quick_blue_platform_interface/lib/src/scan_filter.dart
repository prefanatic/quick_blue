import 'dart:collection';
import 'dart:typed_data';

import 'bluetooth_uuid.dart';

/// A defensive filter copy with fixed keys and mutable prefix bytes.
///
/// Only this map can safely reuse a UUID index. The index holds the same
/// prefix buffers as the map so edits to a returned copy remain visible.
final class ServiceDataSnapshot extends UnmodifiableMapView<String, Uint8List> {
  ServiceDataSnapshot(Map<String, Uint8List> data)
    : super(
        data.map((uuid, bytes) => MapEntry(uuid, Uint8List.fromList(bytes))),
      );

  late final _single = (_key(keys.single), values.single);
  late final _prefixes = _index();

  Map<(bool, String), List<Uint8List>> _index() {
    final prefixes = <(bool, String), List<Uint8List>>{};
    for (final entry in entries) {
      (prefixes[_key(entry.key)] ??= []).add(entry.value);
    }
    return prefixes;
  }

  // Keep exact-only keys distinct from canonical UUIDs. Never cache UUIDs
  // from incoming advertisements.
  (bool, String) _key(String uuid) {
    final canonical = canonicalBluetoothUuid(uuid);
    return (canonical != null, canonical ?? uuid);
  }

  bool _matches(Map<String, Uint8List> advertised) {
    // The common one-UUID case needs no index allocation or hash lookup.
    if (length == 1) {
      final (key, prefix) = _single;
      for (final entry in advertised.entries) {
        if (_key(entry.key) == key && _startsWithBytes(entry.value, prefix)) {
          return true;
        }
      }
      return false;
    }
    for (final entry in advertised.entries) {
      final candidates = _prefixes[_key(entry.key)];
      if (candidates == null) continue;
      for (final prefix in candidates) {
        if (_startsWithBytes(entry.value, prefix)) return true;
      }
    }
    return false;
  }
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

  if (filter is ServiceDataSnapshot) {
    return filter._matches(advertisedServiceData);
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
