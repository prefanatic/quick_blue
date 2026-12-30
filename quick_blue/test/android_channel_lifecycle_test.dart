import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quick_blue/src/messages.g.dart' as messages;
import 'package:quick_blue/src/quick_blue_android.dart';
import 'package:quick_blue_platform_interface/quick_blue_platform_interface.dart';

class _ObservedAndroid extends QuickBlueAndroid {
  final changes = StreamController<BluetoothConnectionStateChange>.broadcast();

  @override
  Stream<BluetoothConnectionStateChange> get connectionStateStream =>
      changes.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const prefix = 'dev.flutter.pigeon.quick_blue.';
  const sockets = '${prefix}QuickBlueEventApi.l2CapSocketEvents';
  const mtu = '${prefix}QuickBlueEventApi.mtuChanged';
  final codec = messages.pigeonMethodCodec;
  late _ObservedAndroid platform;
  late List<String> calls;
  void host(String name, List<Object?> result) {
    messenger.setMockDecodedMessageHandler<Object?>(
      BasicMessageChannel<Object?>(
        '${prefix}QuickBlueApi.$name',
        messages.QuickBlueApi.pigeonChannelCodec,
      ),
      (args) async {
        calls.add('$name ${(args as List).first}');
        return result;
      },
    );
  }

  setUp(() {
    platform = _ObservedAndroid();
    calls = [];
    for (final name in [
      'openL2cap',
      'writeL2cap',
      'closeL2cap',
      'requestMtu',
    ]) {
      host(name, [null]);
    }
    for (final channel in [sockets, mtu]) {
      messenger.setMockMessageHandler(channel, (data) async {
        calls.add(codec.decodeMethodCall(data).method);
        return codec.encodeSuccessEnvelope(null);
      });
    }
  });

  tearDown(() async {
    await platform.changes.close();
  });

  test('disconnect observation is released on timeout', () async {
    host('readValue', ['GattError', 'failed', 133]);
    final failed = expectLater(
      platform.readValue('A', 's', 'c'),
      throwsA(isA<QuickBlueGattException>()),
    );
    await pumpEventQueue();
    expect(platform.changes.hasListener, isTrue);
    await failed;
    expect(platform.changes.hasListener, isFalse);
  });

  test(
    'status 8 is link loss when a disconnect follows, otherwise authorization',
    () async {
      host('readValue', ['GattError', 'failed', 8]);
      final failed = expectLater(
        platform.readValue('A', 's', 'c'),
        throwsA(
          isA<QuickBlueGattException>().having(
            (e) => e.failureReason,
            'reason',
            QuickBlueFailureReason.remoteDisconnected,
          ),
        ),
      );
      await pumpEventQueue();
      platform.changes.add(
        BluetoothConnectionStateChange(
          deviceId: 'A',
          state: BlueConnectionState.disconnected,
          status: BleStatus.failure,
        ),
      );
      await failed;
      await expectLater(
        platform.readValue('B', 's', 'c'),
        throwsA(
          isA<QuickBlueSecurityException>().having(
            (e) => e.reason,
            'reason',
            QuickBlueSecurityErrorReason.insufficientAuthorization,
          ),
        ),
      );
    },
  );

  test('MTU failure for A cannot complete B', () async {
    final a = expectLater(
      platform.requestMtu('A', 247),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'MtuError'),
      ),
    );
    final b = expectLater(platform.requestMtu('B', 247), completion(100));
    await pumpEventQueue();
    await messenger.handlePlatformMessage(
      mtu,
      codec.encodeErrorEnvelope(
        code: 'MtuError',
        details: {'deviceId': 'A', 'status': 42},
      ),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      mtu,
      codec.encodeSuccessEnvelope(
        messages.PlatformMtuChange(deviceId: 'B', mtu: 100),
      ),
      (_) {},
    );
    await Future.wait([a, b]);
  });

  test('only one pending or open socket may own a device', () async {
    final first = platform.openL2cap('A', 25);
    await expectLater(
      platform.openL2cap('A', 26),
      throwsA(isA<QuickBlueException>()),
    );
    final socket = await first;
    expect(calls.where((c) => c == 'openL2cap A'), hasLength(1));
    socket.sink.close();
    await pumpEventQueue();
  });

  test(
    'one shared event listener buffers early data and retires old sinks',
    () async {
      final a = await platform.openL2cap('A', 25);
      final b = await platform.openL2cap('B', 25);
      await pumpEventQueue();
      expect(calls, ['listen', 'openL2cap A', 'openL2cap B']);
      for (final id in ['B', 'A']) {
        await messenger.handlePlatformMessage(
          sockets,
          codec.encodeSuccessEnvelope(
            messages.PlatformL2CapSocketEvent(deviceId: id, closed: true),
          ),
          (_) {},
        );
      }
      expect(await a.stream.single, BleL2CapSocketEventClosed(deviceId: 'A'));
      expect(await b.stream.single, BleL2CapSocketEventClosed(deviceId: 'B'));
      final replacement = await platform.openL2cap('A', 27);
      a.sink.close();
      expect(() => a.sink.add(Uint8List(1)), throwsStateError);
      await pumpEventQueue();
      expect(calls, isNot(contains('closeL2cap A')));
      replacement.sink.close();
      await pumpEventQueue();
    },
  );

  test('socket close reaches host once and closes the stream', () async {
    final a = await platform.openL2cap('A', 25);
    final events = a.stream.toList();
    a.sink.close();
    a.sink.close();
    await pumpEventQueue();
    expect(calls.where((c) => c == 'closeL2cap A'), hasLength(1));
    await events;
  });

  test('failed drain reaches listener before the socket stream ends', () async {
    host('closeL2cap', ['failed', 'write failed', null]);
    final socket = await platform.openL2cap('A', 25);
    final done = expectLater(
      socket.stream,
      emitsInOrder([emitsError(isA<PlatformException>()), emitsDone]),
    );
    socket.sink.add(Uint8List(1));
    socket.sink.close();
    await done;
  });

  test('socket sink errors and failed writes reach the listener', () async {
    host('writeL2cap', ['failed', 'failed', null]);
    final a = await platform.openL2cap('A', 25);
    final errors = <Object>[];
    final subscription = a.stream.listen((_) {}, onError: errors.add);
    a.sink.addError(StateError('local'));
    a.sink.add(Uint8List(1));
    await pumpEventQueue();
    expect(errors, [isA<StateError>(), isA<PlatformException>()]);
    a.sink.close();
    await subscription.cancel();
  });
}
