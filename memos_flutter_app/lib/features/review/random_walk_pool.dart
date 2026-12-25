import 'dart:math' as math;

/// How many cards one Random Review draw holds.
const randomWalkBatchSize = 15;

/// The candidates one Random Review visit draws from.
///
/// The first [update] fixes which items belong to the pool and shuffles them.
/// Each draw then takes the next [batchSize] items nobody has seen yet, so a
/// visit shows every item once before any repeats. When the pool runs out it
/// is shuffled again and drawing starts over. The last batch of a round can
/// be shorter than [batchSize].
///
/// Later [update] calls never change which items are in the pool: items that
/// are gone drop out and the rest pick up their latest value, but new items
/// wait for the next pool.
class RandomWalkPool<T> {
  RandomWalkPool({
    required this.keyOf,
    required math.Random random,
    this.batchSize = randomWalkBatchSize,
  }) : _random = random;

  final String Function(T item) keyOf;
  final int batchSize;
  final math.Random _random;

  bool _initialized = false;
  List<String> _order = const [];
  int _next = 0;
  Map<String, T> _byKey = const {};
  List<String> _batchKeys = const [];

  bool get isInitialized => _initialized;

  /// How many items are in the pool right now.
  int get size => _byKey.length;

  /// Whether some item has not come up yet in this round. Once this is
  /// false, the next draw reshuffles the pool.
  bool get hasUnseen {
    for (var index = _next; index < _order.length; index++) {
      if (_byKey.containsKey(_order[index])) return true;
    }
    return false;
  }

  /// The current draw, with each item at its latest value.
  List<T> get currentBatch => [
    for (final key in _batchKeys)
      if (_byKey[key] case final item?) item,
  ];

  /// Feeds the latest candidates. The first call builds the pool and draws
  /// the first batch.
  void update(Iterable<T> candidates) {
    final latest = <String, T>{};
    for (final item in candidates) {
      latest.putIfAbsent(keyOf(item), () => item);
    }
    if (!_initialized) {
      _initialized = true;
      _byKey = latest;
      _order = latest.keys.toList()..shuffle(_random);
      _next = 0;
      drawNextBatch();
      return;
    }
    _byKey = {
      for (final key in _order)
        if (latest[key] case final item?) key: item,
    };
  }

  /// Moves on to the next batch and returns it.
  List<T> drawNextBatch() {
    var keys = _takeFromOrder();
    if (keys.isEmpty && _byKey.isNotEmpty) {
      _order = _byKey.keys.toList()..shuffle(_random);
      _next = 0;
      keys = _takeFromOrder();
    }
    _batchKeys = keys;
    return currentBatch;
  }

  List<String> _takeFromOrder() {
    final keys = <String>[];
    while (_next < _order.length && keys.length < batchSize) {
      final key = _order[_next];
      _next += 1;
      if (_byKey.containsKey(key)) keys.add(key);
    }
    return keys;
  }
}
