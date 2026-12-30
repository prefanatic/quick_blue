import 'dart:async';

/// One stop signal can span many reconnect attempts.
final class CancellationSignal {
  final _listeners = <void Function()>{};
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    // Allow already queued platform completions to win.
    for (final listener in _listeners) {
      scheduleMicrotask(listener);
    }
    _listeners.clear();
  }

  Future<T> race<T>(
    Future<T> operation, {
    required Object Function() cancellationError,
  }) {
    final result = Completer<T>.sync();
    void stop() {
      if (result.isCompleted) return;
      try {
        result.completeError(cancellationError());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    }

    if (_cancelled) {
      scheduleMicrotask(stop);
    } else {
      _listeners.add(stop);
    }
    operation.then<void>(
      (value) {
        _listeners.remove(stop);
        if (!result.isCompleted) result.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        _listeners.remove(stop);
        if (!result.isCompleted) result.completeError(error, stack);
      },
    );
    return result.future;
  }
}
