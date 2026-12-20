import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/api/memos_change_signal_api.dart';

/// A change stream the test drives by hand, one connection at a time.
class _ScriptedSource implements MemosChangeEventSource {
  @override
  bool isSupported = true;

  final connections = <StreamController<MemosServerChange>>[];
  final _onConnected = <void Function()?>[];
  var cancelled = 0;

  StreamController<MemosServerChange> get last => connections.last;

  @override
  Stream<MemosServerChange> watchChanges({void Function()? onConnected}) {
    final controller = StreamController<MemosServerChange>(
      onCancel: () => cancelled++,
    );
    connections.add(controller);
    _onConnected.add(onConnected);
    return controller.stream;
  }

  /// The server accepted the newest connection.
  void accept() => _onConnected.last?.call();
}

/// A connection the server accepts and ends at once, every time: what a
/// proxy that buffers the response makes of an event stream.
class _FlappingSource implements MemosChangeEventSource {
  @override
  bool get isSupported => true;

  var connections = 0;

  @override
  Stream<MemosServerChange> watchChanges({void Function()? onConnected}) {
    connections++;
    onConnected?.call();
    return const Stream<MemosServerChange>.empty();
  }
}

class _FixedRandom implements Random {
  const _FixedRandom(this.value);

  final double value;

  @override
  double nextDouble() => value;

  @override
  bool nextBool() => value >= 0.5;

  @override
  int nextInt(int max) => (value * max).floor();
}

const _second = Duration(seconds: 1);

void main() {
  late _ScriptedSource source;
  late List<Set<MemosServerChange>> signals;

  setUp(() {
    source = _ScriptedSource();
    signals = [];
  });

  MemosChangeSignalListener listen({
    Future<void> Function(Set<MemosServerChange>)? onChanged,
  }) => MemosChangeSignalListener(
    source: source,
    onChanged: onChanged ?? (changes) async => signals.add(changes),
    // Exact delays; the spread has its own test.
    jitter: 0,
  );

  test('a burst of events causes one refresh', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      async.elapse(const Duration(seconds: 2));
      signals.clear();

      for (var i = 0; i < 20; i++) {
        source.last.add(MemosServerChange.memos);
        async.elapse(const Duration(milliseconds: 20));
      }
      source.last.add(MemosServerChange.spaces);
      async.elapse(const Duration(milliseconds: 999));
      expect(signals, isEmpty);
      async.elapse(const Duration(milliseconds: 1));

      expect(signals, [
        {MemosServerChange.memos, MemosServerChange.spaces},
      ]);
      async.elapse(const Duration(minutes: 1));
      expect(signals, hasLength(1));
      listener.dispose();
    });
  });

  test('events that never pause still refresh within the longest wait', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      async.elapse(const Duration(seconds: 2));
      signals.clear();

      // One event every 500 ms for 12 s: the quiet second never comes.
      for (var i = 0; i < 24; i++) {
        source.last.add(MemosServerChange.memos);
        async.elapse(const Duration(milliseconds: 500));
      }

      expect(signals, hasLength(2));
      listener.dispose();
    });
  });

  test('refreshes once when it first connects, for what was missed', () {
    fakeAsync((async) {
      final listener = listen()..start();
      expect(source.connections, hasLength(1));
      async.elapse(const Duration(seconds: 5));
      expect(signals, isEmpty);

      source.accept();
      async.elapse(_second);

      expect(signals, [MemosServerChange.values.toSet()]);
      listener.dispose();
    });
  });

  test('never runs two refreshes at once and runs one more for events '
      'that arrived meanwhile', () {
    fakeAsync((async) {
      final running = <Completer<void>>[];
      final listener = listen(
        onChanged: (changes) {
          signals.add(changes);
          final completer = Completer<void>();
          running.add(completer);
          return completer.future;
        },
      )..start();
      source.accept();
      async.elapse(_second);
      expect(running, hasLength(1));

      // Three bursts while the first refresh is still running.
      for (var i = 0; i < 3; i++) {
        source.last.add(MemosServerChange.memos);
        async.elapse(const Duration(seconds: 3));
      }
      expect(running, hasLength(1));

      running.first.complete();
      async.flushMicrotasks();
      expect(running, hasLength(2));
      expect(signals.last, {MemosServerChange.memos});

      running.last.complete();
      async.elapse(const Duration(minutes: 1));
      expect(running, hasLength(2));
      listener.dispose();
    });
  });

  test('a failed refresh does not stop later ones', () {
    fakeAsync((async) {
      var calls = 0;
      final listener = listen(
        onChanged: (_) async {
          calls++;
          throw StateError('sync failed');
        },
      )..start();
      source.accept();
      async.elapse(_second);
      source.last.add(MemosServerChange.memos);
      async.elapse(_second);

      expect(calls, 2);
      listener.dispose();
    });
  });

  test('reconnects after an error with a doubling delay capped at 30 s', () {
    fakeAsync((async) {
      final listener = listen()..start();
      final delays = <int>[];
      for (var attempt = 0; attempt < 8; attempt++) {
        final before = source.connections.length;
        source.last.addError(StateError('connection lost'));
        async.flushMicrotasks();
        var waited = 0;
        while (source.connections.length == before) {
          async.elapse(_second);
          waited++;
          expect(waited, lessThan(60));
        }
        delays.add(waited);
      }

      expect(delays, [1, 2, 4, 8, 16, 30, 30, 30]);
      expect(signals, isEmpty);
      listener.dispose();
    });
  });

  test('a connection that stayed up resets the delay, and its end is '
      'followed by a reconnect', () {
    fakeAsync((async) {
      final listener = listen()..start();
      for (var i = 0; i < 3; i++) {
        source.last.addError(StateError('connection lost'));
        async.elapse(const Duration(seconds: 30));
      }
      expect(source.connections, hasLength(4));

      source.accept();
      async.elapse(const Duration(seconds: 30));
      source.last.close();
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 999));
      expect(source.connections, hasLength(4));
      async.elapse(const Duration(milliseconds: 1));

      expect(source.connections, hasLength(5));
      listener.dispose();
    });
  });

  test('a connection that ended right after it began does not reset the '
      'delay', () {
    fakeAsync((async) {
      final listener = listen()..start();
      // Three failures: the next delay is 8 s.
      for (var i = 0; i < 3; i++) {
        source.last.addError(StateError('connection lost'));
        async.elapse(const Duration(seconds: 30));
      }
      expect(source.connections, hasLength(4));

      source.accept();
      async.elapse(const Duration(seconds: 29));
      source.last.close();
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 7999));
      expect(source.connections, hasLength(4));
      async.elapse(const Duration(milliseconds: 1));

      expect(source.connections, hasLength(5));
      listener.dispose();
    });
  });

  test('a stream that closes right after connecting is retried ever more '
      'slowly and refreshes once', () {
    fakeAsync((async) {
      final flapping = _FlappingSource();
      final listener = MemosChangeSignalListener(
        source: flapping,
        onChanged: (changes) async => signals.add(changes),
        jitter: 0,
      )..start();

      async.elapse(const Duration(minutes: 10));

      // At 0, 1, 3, 7, 15 and 31 s, then one every 30 s: 18 more.
      expect(flapping.connections, 24);
      expect(signals, [MemosServerChange.values.toSet()]);
      listener.dispose();
    });
  });

  test('after a connection that was cut short, the next one refreshes '
      'only once it has stayed up', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      async.elapse(_second);
      expect(signals, hasLength(1));

      source.last.close();
      async.elapse(const Duration(seconds: 5));
      expect(source.connections, hasLength(2));
      source.accept();
      async.elapse(const Duration(seconds: 29));
      expect(signals, hasLength(1));

      async.elapse(const Duration(seconds: 2));
      expect(signals, hasLength(2));
      listener.dispose();
    });
  });

  test('an event on a connection that was cut short before still '
      'refreshes', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      async.elapse(_second);
      source.last.close();
      async.elapse(const Duration(seconds: 5));
      source.accept();
      signals.clear();

      source.last.add(MemosServerChange.memos);
      async.elapse(_second);

      expect(signals, [
        {MemosServerChange.memos},
      ]);
      listener.dispose();
    });
  });

  test('after a connection that stayed up, the next one refreshes at '
      'once', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      async.elapse(const Duration(minutes: 5));
      expect(signals, hasLength(1));

      source.last.addError(StateError('network changed'));
      async.elapse(const Duration(seconds: 2));
      expect(source.connections, hasLength(2));
      source.accept();
      async.elapse(_second);

      expect(signals, hasLength(2));
      listener.dispose();
    });
  });

  test('spreads its reconnects so that clients do not return together', () {
    fakeAsync((async) {
      final listener = MemosChangeSignalListener(
        source: source,
        onChanged: (changes) async => signals.add(changes),
        jitter: 0.5,
        random: const _FixedRandom(0.5),
      )..start();

      // 1 s shortened by half of 0.5: 750 ms.
      source.last.addError(StateError('connection lost'));
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 749));
      expect(source.connections, hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(source.connections, hasLength(2));

      // Never longer than the delay without a spread: 2 s gives 1.5 s.
      source.last.addError(StateError('connection lost'));
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 1500));
      expect(source.connections, hasLength(3));
      listener.dispose();
    });
  });

  test('a real server that ends the stream at once is not hammered', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType('text', 'event-stream');
      await request.response.close();
    });
    final refreshes = <Set<MemosServerChange>>[];
    final listener = MemosChangeSignalListener(
      source: MemosChangeSignalApi(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}/'),
        personalAccessToken: 'fixture-pat',
        routeAdapter: MemoApiFacade.authenticated(
          baseUrl: Uri.parse('http://127.0.0.1:${server.port}/'),
          personalAccessToken: 'fixture-pat',
          version: MemoApiVersion.v26113,
          serverVersion: '26.11.3',
        ).routeAdapter,
      ),
      onChanged: (changes) async => refreshes.add(changes),
      debounce: const Duration(milliseconds: 5),
      initialReconnectDelay: const Duration(milliseconds: 20),
      maxReconnectDelay: const Duration(milliseconds: 160),
      jitter: 0,
    )..start();
    addTearDown(listener.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 900));

    // 20 ms apart without a growing delay would be some 40 requests; with
    // it: 0, 20, 60, 140, 300 ms, then every 160 ms.
    expect(requests, inInclusiveRange(2, 12));
    expect(refreshes, hasLength(1));
  });

  test('a stream the server refused is not asked for again', () {
    fakeAsync((async) {
      final listener = listen()..start();
      // 401 / 404 / 410: the source ends without ever connecting.
      source.last.close();
      async.elapse(const Duration(hours: 1));

      expect(source.connections, hasLength(1));
      expect(signals, isEmpty);
      listener.dispose();
    });
  });

  test('does not connect when the server has no change stream', () {
    fakeAsync((async) {
      source.isSupported = false;
      final listener = listen()..start();
      async.elapse(const Duration(hours: 1));

      expect(source.connections, isEmpty);
      listener.dispose();
    });
  });

  test('start is idempotent', () {
    fakeAsync((async) {
      final listener = listen()
        ..start()
        ..start();
      async.elapse(_second);

      expect(source.connections, hasLength(1));
      listener.dispose();
    });
  });

  test('after dispose nothing is refreshed and nothing reconnects', () {
    fakeAsync((async) {
      final listener = listen()..start();
      source.accept();
      source.last.add(MemosServerChange.memos);
      listener.dispose();
      async.elapse(const Duration(hours: 1));

      expect(signals, isEmpty);
      expect(source.cancelled, 1);
      expect(source.connections, hasLength(1));

      listener.start();
      async.elapse(const Duration(hours: 1));
      expect(source.connections, hasLength(1));
    });
  });

  test('a refresh still running at dispose is not followed by '
      'another', () {
    fakeAsync((async) {
      final first = Completer<void>();
      var calls = 0;
      final listener = listen(
        onChanged: (_) {
          calls++;
          return first.future;
        },
      )..start();
      source.accept();
      async.elapse(_second);
      source.last.add(MemosServerChange.memos);
      async.elapse(const Duration(seconds: 10));

      listener.dispose();
      first.complete();
      async.elapse(const Duration(hours: 1));

      expect(calls, 1);
    });
  });
}
