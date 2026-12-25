import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/features/review/random_walk_pool.dart';

class _Item {
  const _Item(this.key, [this.revision = 0]);

  final String key;
  final int revision;
}

RandomWalkPool<_Item> _pool({int batchSize = 15, int seed = 1}) {
  return RandomWalkPool<_Item>(
    keyOf: (item) => item.key,
    random: math.Random(seed),
    batchSize: batchSize,
  );
}

List<_Item> _items(int count, {String prefix = 'm', int revision = 0}) => [
  for (var index = 0; index < count; index++) _Item('$prefix$index', revision),
];

List<String> _keys(List<_Item> items) =>
    items.map((item) => item.key).toList(growable: false);

void main() {
  test('the first update draws a batch of at most batchSize', () {
    final pool = _pool();
    expect(pool.isInitialized, isFalse);

    pool.update(_items(40));

    expect(pool.isInitialized, isTrue);
    expect(pool.currentBatch, hasLength(15));
  });

  test('draws every item once before repeating, with a short last batch', () {
    final pool = _pool()..update(_items(37));

    final first = _keys(pool.currentBatch);
    expect(pool.hasUnseen, isTrue);
    final second = _keys(pool.drawNextBatch());
    final third = _keys(pool.drawNextBatch());

    expect(first, hasLength(15));
    expect(second, hasLength(15));
    expect(third, hasLength(7));
    expect({...first, ...second, ...third}, hasLength(37));
    expect(pool.hasUnseen, isFalse);
    expect(pool.size, 37);

    final nextRound = _keys(pool.drawNextBatch());
    expect(nextRound, hasLength(15));
  });

  test('a pool smaller than a batch draws all of it every time', () {
    final pool = _pool()..update(_items(4));

    expect(pool.currentBatch, hasLength(4));
    expect(pool.hasUnseen, isFalse);
    expect(pool.drawNextBatch(), hasLength(4));
  });

  test('later updates refresh and drop items but never add new ones', () {
    final pool = _pool(batchSize: 5)..update(_items(5));
    final drawn = _keys(pool.currentBatch);
    final removed = drawn.first;

    pool.update([
      for (final item in _items(5, revision: 1))
        if (item.key != removed) item,
      ..._items(3, prefix: 'new'),
    ]);

    final batch = pool.currentBatch;
    expect(_keys(batch), drawn.skip(1).toList());
    expect(batch.every((item) => item.revision == 1), isTrue);

    final nextRound = _keys(pool.drawNextBatch());
    expect(nextRound.toSet(), drawn.skip(1).toSet());
  });

  test('an empty pool draws nothing', () {
    final pool = _pool()..update(const []);

    expect(pool.currentBatch, isEmpty);
    expect(pool.drawNextBatch(), isEmpty);
  });
}
