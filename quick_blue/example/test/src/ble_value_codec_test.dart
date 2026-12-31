import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue_example/src/ble_smoke_profile.dart' show hexString;
import 'package:quick_blue_example/src/ble_value_codec.dart';

void main() {
  group('parseBleValue', () {
    test('parses compact hex', () {
      expect(parseBleValue('0102ff'), Uint8List.fromList(<int>[1, 2, 255]));
    });

    test('parses separated hex', () {
      expect(parseBleValue('0x01 02:ff'), Uint8List.fromList(<int>[1, 2, 255]));
    });

    test('falls back to UTF-8 text', () {
      expect(parseBleValue('hello'), Uint8List.fromList(utf8.encode('hello')));
    });
  });

  group('formatBleValue', () {
    for (final size in [1, 20, 244, 256, 512, 65536]) {
      test('formats and round-trips $size bytes from a view', () {
        final data = Uint8List.fromList(
          List.generate(size + 2, (i) => i % 256),
        );
        final view = Uint8List.sublistView(data, 1, size + 1);
        final expected = view
            .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
            .join(' ');
        expect(formatBleValue(view), expected);
        expect(hexString(view), expected);
        expect(parseBleValue(expected), view);
      });
    }

    test('formats bytes as lowercase hex', () {
      expect(formatBleValue(Uint8List.fromList(<int>[1, 2, 255])), '01 02 ff');
    });

    test('formats empty values clearly', () {
      expect(formatBleValue(Uint8List(0)), '<empty>');
      expect(hexString(Uint8List(0)), '');
    });
  });

  group('formatUtf8Preview', () {
    test('formats printable UTF-8', () {
      expect(
        formatUtf8Preview(Uint8List.fromList(utf8.encode('hello'))),
        'hello',
      );
    });

    test('ignores binary data', () {
      expect(formatUtf8Preview(Uint8List.fromList(<int>[0xff, 0x00])), isNull);
    });
  });
}
