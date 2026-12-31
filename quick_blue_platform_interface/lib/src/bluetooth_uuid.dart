import 'dart:math';

// Keep common UUID spellings hot without retaining every identifier seen
// over the lifetime of the isolate. Hits need no bookkeeping.
const _maxKeys = 1024;
const _maxKeyLength = 64;
final _slots = <String>[];
// Avoid evicting every next lookup when cycling just over capacity.
final _eviction = Random(0);
final _bluetoothUuidKeys = <String, String>{};

bool matchesBluetoothUuid(String left, String right) {
  if (left == right) {
    return true;
  }

  final normalizedLeft = canonicalBluetoothUuid(left);
  final normalizedRight = canonicalBluetoothUuid(right);
  return normalizedLeft != null &&
      normalizedRight != null &&
      normalizedLeft == normalizedRight;
}

String? canonicalBluetoothUuid(String uuid) {
  var cleaned = uuid.trim().toLowerCase();
  if (cleaned.startsWith('{') && cleaned.endsWith('}')) {
    cleaned = cleaned.substring(1, cleaned.length - 1);
  }
  cleaned = cleaned.replaceAll('-', '');
  if (cleaned.length == 4) {
    return '0000$cleaned'
        '00001000800000805f9b34fb';
  }
  if (cleaned.length == 8) {
    return '$cleaned'
        '00001000800000805f9b34fb';
  }
  if (cleaned.length == 32) {
    return cleaned;
  }
  return null;
}

String bluetoothUuidKey(String uuid) {
  if (uuid.length > _maxKeyLength) {
    return canonicalBluetoothUuid(uuid) ?? uuid;
  }
  final cached = _bluetoothUuidKeys[uuid];
  if (cached != null) return cached;
  final key = canonicalBluetoothUuid(uuid) ?? uuid;
  if (_slots.length < _maxKeys) {
    _slots.add(uuid);
  } else {
    final slot = _eviction.nextInt(_maxKeys);
    _bluetoothUuidKeys.remove(_slots[slot]);
    _slots[slot] = uuid;
  }
  return _bluetoothUuidKeys[uuid] = key;
}
