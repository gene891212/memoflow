import 'dart:async';

/// Serializes reconciliations and collapses pending requests into a fresh pass.
/// Every caller waits for the latest pass, including updates arriving mid-flight.
class ReminderReconciler {
  ReminderReconciler(this._reconcile);

  final Future<void> Function() _reconcile;
  Future<void>? _running;
  bool _requested = false;

  Future<void> run() {
    _requested = true;
    if (_running != null) return _running!;
    final completion = Completer<void>();
    _running = completion.future;
    unawaited(_drain(completion));
    return completion.future;
  }

  Future<void> _drain(Completer<void> completion) async {
    Object? failure;
    StackTrace? failureStack;
    while (_requested) {
      _requested = false;
      try {
        await _reconcile();
        failure = null;
        failureStack = null;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      }
    }
    _running = null;
    if (failure != null) {
      completion.completeError(failure, failureStack);
    } else {
      completion.complete();
    }
  }
}
