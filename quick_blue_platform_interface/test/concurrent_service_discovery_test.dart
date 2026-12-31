import 'dart:async';

import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';
import 'package:quick_blue_platform_interface/src/service_discovery_lifecycle.dart';
import 'package:test/test.dart';

void main() {
  test(
    'overlapping starts retain only their own ordered services and broadcast every event',
    () async {
      final delayed = Completer<void>();
      final starts = <String>[];
      final discovery = ServiceDiscoveryLifecycleCoordinator(
        startDiscovery: (id) {
          starts.add(id);
          return id == 'a' ? delayed.future : Future<void>.value();
        },
      );
      final services = <String>[];
      final completed = <String>[];
      final serviceEvents = discovery.serviceStream.listen(
        (s) => services.add(s.uuid),
      );
      final completions = discovery.completeStream.listen(completed.add);
      addTearDown(serviceEvents.cancel);
      addTearDown(completions.cancel);

      final a = discovery.discover('a');
      expect(discovery.discover('a'), same(a));
      final b = discovery.discover('b');
      discovery.handleDiscovered('a', 'a1', [], null);
      discovery.handleDiscovered('b', 'b1', [], null);
      discovery.handleDiscovered('c', 'c1', [], null);
      discovery.handleComplete('c');
      discovery.handleComplete('b');
      discovery.handleDiscovered('a', 'a2', [], null);
      discovery.handleComplete('a');
      discovery.handleDiscovered('a', 'late', [], null);
      expect((await b).map((s) => s.uuid), ['b1']);
      delayed.complete();
      expect((await a).map((s) => s.uuid), ['a1', 'a2']);
      await pumpEventQueue();
      expect(starts, ['a', 'b']);
      expect(services, ['a1', 'b1', 'c1', 'a2', 'late']);
      expect(completed, ['c', 'b', 'a']);
    },
  );

  test(
    'a retired queue cannot cancel or drain a replacement or another device',
    () async {
      final discovery = ServiceDiscoveryLifecycleCoordinator(
        startDiscovery: (_) async {},
      );
      final old = discovery.discover('a');
      final b = discovery.discover('b');
      await pumpEventQueue();
      final cancelled = expectLater(
        old,
        throwsA(
          isA<QuickBlueException>().having(
            (e) => e.code,
            'code',
            QuickBlueErrorCode.cancelled,
          ),
        ),
      );
      discovery.handleDiscovered('a', 'old', [], null);
      discovery.handleGattServicesChanged('a');
      final replacement = discovery.discover('a');
      discovery.handleDiscovered('a', 'new', [], null);
      discovery.handleDiscovered('b', 'unrelated', [], null);
      discovery.handleComplete('a');
      discovery.handleComplete('b');
      await cancelled;
      expect((await replacement).single.uuid, 'new');
      expect((await b).single.uuid, 'unrelated');
    },
  );

  test(
    'disconnect during start releases the waiter despite a late host error',
    () async {
      final delayed = Completer<void>();
      final discovery = ServiceDiscoveryLifecycleCoordinator(
        startDiscovery: (_) => delayed.future,
      );
      final cancelled = expectLater(
        discovery.discover('a'),
        throwsA(
          isA<QuickBlueException>().having(
            (e) => e.code,
            'code',
            QuickBlueErrorCode.cancelled,
          ),
        ),
      );
      discovery.handleDisconnected('a');
      await cancelled;
      delayed.completeError(StateError('retired start'));
      await pumpEventQueue();
    },
  );
}
