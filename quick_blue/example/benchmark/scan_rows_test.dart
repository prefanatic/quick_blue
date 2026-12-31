import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue_example/main.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

import '../test/fake_quick_blue_platform.dart';
import '../test/widget_test.dart' show testExplorerWidgets;

void main() {
  testExplorerWidgets('measure repeated scan updates', (tester) async {
    final previous = QuickBluePlatform.instance;
    final platform = FakeQuickBluePlatform();
    QuickBluePlatform.instance = platform;
    addTearDown(() async {
      QuickBluePlatform.instance = previous;
      await platform.dispose();
    });

    await tester.pumpWidget(const MyApp());
    await tester.pump();
    await tester.tap(find.text('Scan 10s'));
    await tester.pump();
    await tester.pump();

    var added = 0;
    for (final count in [100, 10000]) {
      for (; added < count; added++) {
        platform.addScanResult('device$added');
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('$count found'), findsOneWidget);
      expect(find.text('device${count - 1}'), findsNothing);

      for (final row in [count - 1, 0]) {
        final times = <int>[];
        var builds = 0;
        final previousHook = debugOnRebuildDirtyWidget;
        debugOnRebuildDirtyWidget = (element, _) {
          if (element.widget.runtimeType.toString() == '_DeviceResultTile') {
            builds++;
          }
        };
        try {
          for (var i = 0; i < 35; i++) {
            final watch = Stopwatch()..start();
            platform.addScanResult(
              BlueScanResult(
                deviceId: 'device$row',
                name: 'Device $row',
                rssi: -40 - i,
              ),
            );
            await tester.pump(const Duration(milliseconds: 10));
            await tester.pump();
            watch.stop();
            if (i == 4) builds = 0;
            if (i >= 5) times.add(watch.elapsedMicroseconds);
          }
        } finally {
          debugOnRebuildDirtyWidget = previousHook;
        }
        times.sort();
        debugPrint(
          'devices=$count row=$row median=${times[times.length ~/ 2]}us '
          'tile builds=$builds across ${times.length} updates',
        );
        if (row == 0) expect(find.text('-74 dBm'), findsOneWidget);
      }
    }
  });
}
