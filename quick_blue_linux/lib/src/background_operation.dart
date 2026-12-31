import 'package:logging/logging.dart';

extension BackgroundOperationLogging on Logger {
  void observe(Future<void> operation, String failureMessage) {
    operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        warning(failureMessage, error, stackTrace);
      },
    );
  }
}
