import 'dart:typed_data';

import 'package:bluez/bluez.dart';

String canonicalizeUuid(String uuid) {
  final cleaned = uuid.replaceAll('-', '').toLowerCase();
  if (cleaned.length == 4) {
    return '0000${cleaned}00001000800000805f9b34fb';
  }
  if (cleaned.length == 8) {
    return '${cleaned}00001000800000805f9b34fb';
  }
  if (cleaned.length == 32) {
    return cleaned;
  }
  throw ArgumentError.value(uuid, 'uuid', 'Unsupported UUID format');
}

String bluezUuidToCanonical(BlueZUUID uuid) {
  return uuid.toString().replaceAll('-', '').toLowerCase();
}

String formatUuid(BlueZUUID uuid) {
  // Custom UUIDs can override toString. Keep their original text semantics.
  if (uuid.runtimeType != BlueZUUID || uuid.value.length != 16) {
    return canonicalToDashed(bluezUuidToCanonical(uuid));
  }

  const hex = '0123456789abcdef';
  final codes = Uint8List(36);
  var offset = 0;
  for (var i = 0; i < 16; i++) {
    final byte = uuid.value[i];
    // BlueZ exposes a mutable list and does not validate individual bytes.
    if (byte < 0 || byte > 255) {
      return canonicalToDashed(bluezUuidToCanonical(uuid));
    }
    if (i == 4 || i == 6 || i == 8 || i == 10) {
      codes[offset++] = 0x2d;
    }
    codes[offset++] = hex.codeUnitAt(byte >> 4);
    codes[offset++] = hex.codeUnitAt(byte & 15);
  }
  return String.fromCharCodes(codes);
}

String canonicalToDashed(String canonical) {
  if (canonical.length != 32) {
    return canonical;
  }
  return '${canonical.substring(0, 8)}-${canonical.substring(8, 12)}-${canonical.substring(12, 16)}-${canonical.substring(16, 20)}-${canonical.substring(20)}';
}
