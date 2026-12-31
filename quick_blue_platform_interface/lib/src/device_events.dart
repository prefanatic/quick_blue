import 'dart:async';

import 'package:meta/meta.dart';

/// Broadcast globally and only to active listeners for the event's device.
@internal
final class DeviceEventController<T> {
  final _all = StreamController<T>.broadcast();
  final _routes = <String, Set<StreamController<T>>>{};
  late final Stream<T> stream = _DeviceEventStream<T>(this);

  bool hasListener(String deviceId) =>
      _all.hasListener || _routes.containsKey(deviceId);

  Stream<T> _forDevice(String deviceId) {
    // A retained stream may be listened to again alongside a fresh getter.
    late final StreamController<T> controller;
    controller = StreamController<T>.broadcast(
      onListen: () => (_routes[deviceId] ??= {}).add(controller),
      onCancel: () {
        final routes = _routes[deviceId]!;
        routes.remove(controller);
        if (routes.isEmpty) _routes.remove(deviceId);
      },
    );
    return controller.stream;
  }

  void add(String deviceId, T event) {
    if (_all.hasListener) _all.add(event);
    final routes = _routes[deviceId];
    if (routes != null) {
      for (final route in routes) {
        route.add(event);
      }
    }
  }
}

final class _DeviceEventStream<T> extends StreamView<T> {
  _DeviceEventStream(this._controller) : super(_controller._all.stream);

  final DeviceEventController<T> _controller;
}

/// Custom platform streams keep their own data, error and completion semantics.
@internal
Stream<T> eventsForDevice<T>(
  Stream<T> source,
  String deviceId,
  String Function(T event) idOf,
) {
  if (source is _DeviceEventStream<T>) {
    return source._controller._forDevice(deviceId);
  }
  return source.where((event) => idOf(event) == deviceId);
}
