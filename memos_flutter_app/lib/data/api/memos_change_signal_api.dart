import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';

import '../../core/url.dart';
import '../logs/breadcrumb_store.dart';
import '../logs/log_manager.dart';
import '../logs/network_log_buffer.dart';
import '../logs/network_log_interceptor.dart';
import '../logs/network_log_store.dart';
import 'server_route_adapter.dart';

/// What a server event without a subject says changed. 0.31 and later send
/// only these, so the answer to one is an incremental sync, not a per-memo
/// refresh.
enum MemosServerChange {
  memos('memo.changed'),
  spaces('space.changed');

  const MemosServerChange(this.wireName);

  final String wireName;

  static MemosServerChange? fromWireName(String raw) {
    final normalized = raw.trim();
    for (final change in values) {
      if (change.wireName == normalized) return change;
    }
    return null;
  }

  /// One line of the event stream. Comments, heartbeats, typed events of
  /// older servers and anything unreadable are not changes.
  static MemosServerChange? fromSseLine(String line) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('data:')) return null;
    final payload = trimmed.substring('data:'.length).trimLeft();
    if (payload.isEmpty) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final type = decoded['type'];
    return type is String ? fromWireName(type) : null;
  }
}

abstract class MemosChangeEventSource {
  /// Whether this server announces changes without naming the memo.
  bool get isSupported;

  /// One connection to the event stream. Ends without an event when the
  /// server refuses the stream for good; fails when it may work later.
  Stream<MemosServerChange> watchChanges({void Function()? onConnected});
}

/// The event stream of 0.31 and 26.x, at the path the route adapter names.
class MemosChangeSignalApi implements MemosChangeEventSource {
  MemosChangeSignalApi({
    required Uri baseUrl,
    required String personalAccessToken,
    required MemosRouteAdapter routeAdapter,
    NetworkLogStore? logStore,
    NetworkLogBuffer? logBuffer,
    BreadcrumbStore? breadcrumbStore,
    LogManager? logManager,
    Dio? dio,
    bool Function()? isRouteCurrent,
  }) : _routeAdapter = routeAdapter,
       _personalAccessToken = personalAccessToken,
       _isRouteCurrent = isRouteCurrent,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               baseUrl: dioBaseUrlString(baseUrl),
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: null,
             ),
           ) {
    if (logStore != null ||
        logManager != null ||
        logBuffer != null ||
        breadcrumbStore != null) {
      _dio.interceptors.add(
        NetworkLogInterceptor(
          logStore,
          buffer: logBuffer,
          breadcrumbStore: breadcrumbStore,
          logManager: logManager,
        ),
      );
    }
  }

  final MemosRouteAdapter _routeAdapter;
  final String _personalAccessToken;
  final bool Function()? _isRouteCurrent;
  final Dio _dio;

  @override
  bool get isSupported =>
      _routeAdapter.ssePath != null &&
      _routeAdapter.sseEventsCarryMemoName == false;

  @override
  Stream<MemosServerChange> watchChanges({void Function()? onConnected}) {
    final path = _routeAdapter.ssePath;
    if (!isSupported || path == null || _personalAccessToken.trim().isEmpty) {
      return const Stream<MemosServerChange>.empty();
    }
    return _watchChanges(path, onConnected);
  }

  Stream<MemosServerChange> _watchChanges(
    String path,
    void Function()? onConnected,
  ) async* {
    if (_isRouteCurrent?.call() == false) return;
    final response = await _dio.get<ResponseBody>(
      path,
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: null,
        // The token is for this server only.
        followRedirects: false,
        validateStatus: (_) => true,
        headers: <String, Object?>{
          'Accept': 'text/event-stream',
          'Authorization': 'Bearer ${_personalAccessToken.trim()}',
        },
      ),
    );

    final status = response.statusCode;
    if (status != null && status >= 200 && status < 300) {
      final body = response.data;
      if (body == null) return;
      onConnected?.call();
      final lines = body.stream
          .map<List<int>>((chunk) => chunk)
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final line in lines) {
        final change = MemosServerChange.fromSseLine(line);
        if (change != null) yield change;
      }
      return;
    }
    if (_isRefusedForGood(status)) return;

    throw DioException(
      requestOptions: response.requestOptions,
      response: response,
      type: DioExceptionType.badResponse,
      message: 'Memos change stream returned HTTP ${status ?? '?'}',
    );
  }

  // A redirect, a rejected token (401 from the server, 403 from a proxy in
  // front of it), or a route this server does not have (410 is what 26.x
  // answers under /api/v1). None of them is retried until a new connection
  // is asked for, and none signs the user out.
  static bool _isRefusedForGood(int? status) =>
      status != null &&
      ((status >= 300 && status < 400) ||
          status == 401 ||
          status == 403 ||
          status == 404 ||
          status == 405 ||
          status == 410 ||
          status == 501);
}

/// Keeps one change stream open and turns what it reports into calls of
/// [onChanged]: one per burst of events, one per connection for what was
/// sent while nobody listened, and never two at the same time.
///
/// A connection only counts as working once it has lasted [healthyAfter].
/// Until one does, reconnects keep slowing down and ask for nothing: a
/// stream that is cut right after it opens (a proxy that buffers it, say)
/// costs a request every [maxReconnectDelay] and no refresh at all.
class MemosChangeSignalListener {
  MemosChangeSignalListener({
    required MemosChangeEventSource source,
    required Future<void> Function(Set<MemosServerChange> changes) onChanged,
    this.debounce = const Duration(seconds: 1),
    this.maxDebounce = const Duration(seconds: 5),
    this.initialReconnectDelay = const Duration(seconds: 1),
    this.maxReconnectDelay = const Duration(seconds: 30),
    this.healthyAfter = const Duration(seconds: 30),
    this.jitter = 0.2,
    Random? random,
  }) : assert(jitter >= 0 && jitter <= 1),
       _source = source,
       _onChanged = onChanged,
       _random = random ?? Random();

  final MemosChangeEventSource _source;
  final Future<void> Function(Set<MemosServerChange> changes) _onChanged;

  /// How long the stream must stay quiet before a burst counts as over.
  final Duration debounce;

  /// The longest a change waits when events keep coming.
  final Duration maxDebounce;
  final Duration initialReconnectDelay;
  final Duration maxReconnectDelay;

  /// How long a connection must last to count as working. Only then does the
  /// reconnect delay start over.
  final Duration healthyAfter;

  /// The share of a reconnect delay that is cut off at random (0 to 1), so
  /// that clients which lost the server together do not all return together.
  final double jitter;
  final Random _random;

  StreamSubscription<MemosServerChange>? _subscription;
  Timer? _reconnectTimer;
  Timer? _healthyTimer;
  Timer? _quietTimer;
  Timer? _maxWaitTimer;
  final Set<MemosServerChange> _pending = <MemosServerChange>{};
  bool _started = false;
  bool _disposed = false;
  bool _running = false;
  bool _dueWhileRunning = false;
  int _reconnectAttempt = 0;

  /// The last connection was cut before it counted as working, and none has
  /// counted since.
  bool _cutShort = false;

  /// What was missed while not connected is still to be asked for.
  bool _catchUpDue = false;

  void start() {
    if (_started || _disposed) return;
    _started = true;
    _connect();
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _healthyTimer?.cancel();
    _quietTimer?.cancel();
    _maxWaitTimer?.cancel();
    _pending.clear();
    unawaited(_subscription?.cancel());
    _subscription = null;
  }

  void _connect() {
    if (_disposed || !_source.isSupported) return;
    var connected = false;
    void reconnect() {
      if (_healthyTimer?.isActive ?? false) _cutShort = true;
      _healthyTimer?.cancel();
      unawaited(_subscription?.cancel());
      _subscription = null;
      _scheduleReconnect();
    }

    _subscription = _source
        .watchChanges(
          onConnected: () {
            if (_disposed) return;
            connected = true;
            // Events sent while not connected are gone: ask for them now,
            // unless the last connection did not last. Then this one has
            // to last first.
            _catchUpDue = true;
            if (!_cutShort) _catchUp();
            _healthyTimer?.cancel();
            _healthyTimer = Timer(healthyAfter, () {
              _cutShort = false;
              _reconnectAttempt = 0;
              _catchUp();
            });
          },
        )
        .listen(
          (change) => _note([change]),
          onError: (Object _, StackTrace _) => reconnect(),
          onDone: () {
            if (connected) {
              reconnect();
            } else {
              _subscription = null;
            }
          },
        );
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    _reconnectAttempt += 1;
    var delay = initialReconnectDelay;
    for (var i = 1; i < _reconnectAttempt && delay < maxReconnectDelay; i++) {
      delay *= 2;
    }
    if (delay > maxReconnectDelay) delay = maxReconnectDelay;
    // Only ever shorter, so the cap stays the cap.
    delay *= 1 - jitter * _random.nextDouble();
    _reconnectTimer = Timer(delay, _connect);
  }

  void _catchUp() {
    if (!_catchUpDue) return;
    _catchUpDue = false;
    _note(MemosServerChange.values);
  }

  void _note(Iterable<MemosServerChange> changes) {
    if (_disposed) return;
    _pending.addAll(changes);
    _quietTimer?.cancel();
    _quietTimer = Timer(debounce, _flush);
    _maxWaitTimer ??= Timer(maxDebounce, _flush);
  }

  void _flush() {
    _quietTimer?.cancel();
    _quietTimer = null;
    _maxWaitTimer?.cancel();
    _maxWaitTimer = null;
    if (_disposed || _pending.isEmpty) return;
    if (_running) {
      _dueWhileRunning = true;
      return;
    }
    final changes = Set<MemosServerChange>.of(_pending);
    _pending.clear();
    _running = true;
    unawaited(_run(changes));
  }

  Future<void> _run(Set<MemosServerChange> changes) async {
    try {
      await _onChanged(changes);
    } catch (_) {
      // The next change or reconnection asks again.
    } finally {
      _running = false;
      if (_dueWhileRunning) {
        _dueWhileRunning = false;
        _flush();
      }
    }
  }
}
