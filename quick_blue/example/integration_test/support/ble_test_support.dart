import 'package:flutter/foundation.dart';
import 'package:quick_blue/quick_blue.dart';

bool supportsNativeBle(TargetPlatform platform) {
  return platform == TargetPlatform.android ||
      platform == TargetPlatform.iOS ||
      platform == TargetPlatform.macOS ||
      platform == TargetPlatform.windows ||
      platform == TargetPlatform.linux;
}

int positive(int value, int fallback) => value > 0 ? value : fallback;

Duration seconds(int value, int fallback) =>
    Duration(seconds: positive(value, fallback));

Future<bool> waitForBluetooth([int timeoutSeconds = 8]) async {
  final deadline = DateTime.now().add(seconds(timeoutSeconds, 8));
  do {
    if (await QuickBlue.isBluetoothAvailable()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  } while (DateTime.now().isBefore(deadline));
  return false;
}

Future<void> bestEffortDisconnect(
  BluetoothDevice device, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  try {
    await device.disconnect().timeout(timeout);
  } catch (_) {
    // The device may have already disconnected or never connected.
  }
}

bool matchesBluetoothUuid(String left, String right) {
  final normalizedLeft = _normalizeBluetoothUuid(left);
  final normalizedRight = _normalizeBluetoothUuid(right);
  return normalizedLeft != null &&
      normalizedRight != null &&
      normalizedLeft == normalizedRight;
}

String? _normalizeBluetoothUuid(String uuid) {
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
  return null;
}

String describeScanResult(BlueScanResult result) {
  final name = result.name.trim().isEmpty ? '<unnamed>' : result.name.trim();
  return '$name (${result.deviceId}, RSSI ${result.rssi})';
}

// Linux can use an existing BlueZ connection directly. Other native backends
// need to attach this engine before GATT access.
bool get requiresEngineAttachment =>
    defaultTargetPlatform != TargetPlatform.linux;

typedef SwitchTargets = ({BlueScanResult first, BlueScanResult second});

class SwitchTargetMatcher {
  SwitchTargetMatcher(this.firstPattern, this.secondPattern);

  final RegExp firstPattern;
  final RegExp secondPattern;
  BlueScanResult? _first;
  BlueScanResult? _second;

  // Remember both matches if one advertisement fits both patterns. A later
  // peripheral might fit only one of them, in either order.
  SwitchTargets? add(BlueScanResult result) {
    if (firstPattern.hasMatch(result.name)) {
      final other = _second;
      if (other != null && other.deviceId != result.deviceId) {
        return (first: result, second: other);
      }
      _first ??= result;
    }
    if (secondPattern.hasMatch(result.name)) {
      final other = _first;
      if (other != null && other.deviceId != result.deviceId) {
        return (first: other, second: result);
      }
      _second ??= result;
    }
    return null;
  }
}
