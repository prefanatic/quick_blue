import 'package:bluez/bluez.dart';
import 'package:test/test.dart';
import 'package:quick_blue_linux/src/uuid_rules.dart';

class _CustomUuid extends BlueZUUID {
  _CustomUuid() : super.short(0);

  @override
  String toString() => 'AABBCCDD-1122-3344-5566-778899AABBCC';
}

void main() {
  const canonical = '0000180d00001000800000805f9b34fb';
  const dashed = '0000180d-0000-1000-8000-00805f9b34fb';

  test('16-bit, 32-bit, full and dashed UUIDs share canonical form', () {
    for (final uuid in ['180D', '0000180D', canonical, dashed.toUpperCase()]) {
      expect(canonicalizeUuid(uuid), canonical);
    }
    expect(canonicalToDashed(canonical), dashed);
    expect(bluezUuidToCanonical(BlueZUUID.short(0x180d)), canonical);
    expect(formatUuid(BlueZUUID.short(0x180d)), dashed);
  });

  test(
    'formats each possible byte at each position, including leading zeroes',
    () {
      final uuid = BlueZUUID.short(0);
      for (var n = 0; n < 256; n++) {
        for (var i = 0; i < 16; i++) {
          uuid.value[i] = (n + i * 17) & 255;
        }
        expect(formatUuid(uuid), uuid.toString());
      }
      expect(
        formatUuid(BlueZUUID.short(0x1234abcd)),
        '1234abcd-0000-1000-8000-00805f9b34fb',
      );
    },
  );

  test('keeps custom text and malformed list behavior', () {
    expect(formatUuid(_CustomUuid()), 'aabbccdd-1122-3344-5566-778899aabbcc');
    final uuid = BlueZUUID.short(0x180d);
    for (final value in [-1, 256]) {
      uuid.value[8] = value;
      expect(formatUuid(uuid), canonicalToDashed(bluezUuidToCanonical(uuid)));
    }
    uuid.value.removeLast();
    expect(() => formatUuid(uuid), throwsRangeError);
  });

  test('unsupported UUID lengths retain ArgumentError behavior', () {
    for (final uuid in ['', '180', '123456789']) {
      expect(() => canonicalizeUuid(uuid), throwsArgumentError);
    }
    expect(canonicalToDashed('180d'), '180d');
  });
}
