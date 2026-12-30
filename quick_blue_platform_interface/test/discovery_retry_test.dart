import 'dart:async';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:quick_blue_platform_interface/src/service_discovery_lifecycle.dart';
import 'package:test/test.dart';

void main() {
  for (final disconnect in [false, true]) {
    test(
      'discovery retry isolates retired start (disconnect: $disconnect)',
      () async {
        final firstReply = Completer<void>();
        var starts = 0;
        late final ServiceDiscoveryLifecycleCoordinator coordinator;
        coordinator = ServiceDiscoveryLifecycleCoordinator(
          startDiscovery: (id) async {
            if (++starts == 1) return firstReply.future;
            coordinator.handleDiscovered(id, 'new', [], null);
            coordinator.handleComplete(id);
          },
        );
        final initial = coordinator.discover('d');
        coordinator.handleGattServicesChanged('d');
        await expectLater(initial, throwsA(isA<QuickBlueException>()));
        final retry = coordinator.discover('d');
        await pumpEventQueue();
        expect(starts, 1);
        if (disconnect) {
          coordinator.handleDisconnected('d');
          await expectLater(retry, throwsA(isA<QuickBlueException>()));
          expect((await coordinator.discover('d')).single.uuid, 'new');
          firstReply.complete();
        } else {
          coordinator.handleDiscovered('d', 'old', [], null);
          coordinator.handleComplete('d');
          firstReply.complete();
          expect((await retry).single.uuid, 'new');
        }
        expect(starts, 2);
      },
    );
  }
}
