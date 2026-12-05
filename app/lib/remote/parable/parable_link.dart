/// The link to a Parable server.
///
/// Parable speaks plain HTTP + SSE, so this link is much simpler than the
/// SSH one: there is no tunnel, no host key and no remote process to
/// supervise. It connects over TCP, authenticates with the token, and keeps
/// the client alive across network changes.
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:parable_client/parable_client.dart';

import '../link_status.dart';
import 'parable_host_config.dart';

/// Loads the token for a host; the token is the only secret.
typedef ParableTokenLoader = Future<String?> Function();

/// A connection to one Parable server.
class ParableHostLink implements HostLink {
  ParableHostLink({
    required ParableHostConfig config,
    required ParableTokenLoader loadToken,
    Stream<void>? kicks,
    Backoff? backoff,
    this.retryFirstOpen = true,
  }) : _config = config,
       _loadToken = loadToken,
       _backoff = backoff ?? Backoff() {
    _kickSub = kicks?.listen((_) => kick());
  }

  ParableHostConfig _config;
  final ParableTokenLoader _loadToken;
  final Backoff _backoff;

  /// False for "测试连接": report the first failure instead of retrying.
  final bool retryFirstOpen;

  final _statuses = StreamController<HostLinkStatus>.broadcast(sync: true);
  final _clients = StreamController<DshClient>.broadcast();
  StreamSubscription<void>? _kickSub;
  StreamSubscription<DshConnectionState>? _muxSub;
  HostLinkStatus _status = HostLinkStatus.idle;

  DshClient? _client;
  Future<DshClient>? _opening;
  Timer? _retryTimer;
  bool _closed = false;

  ParableHostConfig get config => _config;

  @override
  HostLinkStatus get status => _status;

  @override
  Stream<HostLinkStatus> get statuses => _statuses.stream;

  @override
  DshClient? get currentClient => _client;

  @override
  Stream<DshClient> get clients => _clients.stream;

  /// Replaces the config in place (a rename keeps the connection).
  void updateConfig(ParableHostConfig config) {
    if (config.connectionKey == _config.connectionKey) {
      _config = config;
      return;
    }
    _config = config;
    // The address changed: the old client points at the old server.
    unawaited(_restart());
  }

  @override
  Future<DshClient> open() {
    final opening = _opening;
    if (opening != null) return opening;
    final future = _open();
    _opening = future;
    return future;
  }

  Future<DshClient> _open() async {
    _setStatus(HostLinkStatus(HostLinkPhase.connecting, step: HostLinkStep.connect));
    final token = await _loadToken();
    if (_closed) throw StateError('link closed');
    if (token == null || token.isEmpty) {
      _fail(
        HostLinkError(
          HostLinkErrorKind.authFailed,
          '这个 Parable 还没有保存令牌',
          retryable: false,
        ),
      );
      throw StateError('no token');
    }
    try {
      final http = ParableHttp(baseUri: Uri.parse(_config.baseUrl), token: token);
      final carrier = ParableCarrier(http);
      final client = await DshClient.connectCarrier(carrier).timeout(
            const Duration(seconds: 20),
          );
      if (_closed) {
        await client.close();
        throw StateError('link closed');
      }
      _client = client;
      _backoff.attempt = 0;
      _setStatus(HostLinkStatus(HostLinkPhase.connected));
      _muxSub = client.mux.states.listen(_onMuxState);
      return client;
    } on Object catch (error, stack) {
      _onOpenFailure(error, stack);
      rethrow;
    }
  }

  void _onMuxState(DshConnectionState state) {
    if (_closed) return;
    switch (state) {
      case DshConnectionState.connected:
        _setStatus(HostLinkStatus(HostLinkPhase.connected));
      case DshConnectionState.reconnecting:
        _setStatus(HostLinkStatus(HostLinkPhase.reconnecting, attempt: _backoff.attempt + 1));
      case DshConnectionState.unauthorized:
        _fail(
          HostLinkError(
            HostLinkErrorKind.authFailed,
            '令牌被服务器拒绝了',
            retryable: false,
          ),
        );
      case DshConnectionState.closed:
        _fail(
          HostLinkError(
            HostLinkErrorKind.unavailable,
            '与 Parable 的连接已关闭',
            retryable: true,
          ),
        );
      default:
        break;
    }
  }

  void _onOpenFailure(Object error, StackTrace stack) {
    final kind = error is DshHttpException && error.statusCode == 401
        ? HostLinkErrorKind.authFailed
        : HostLinkErrorKind.unreachable;
    final retryable = kind == HostLinkErrorKind.unreachable;
    if (!retryable || !retryFirstOpen) {
      _fail(
        HostLinkError(
          kind,
          kind == HostLinkErrorKind.authFailed ? '令牌被服务器拒绝了' : '连不上这个 Parable',
          detail: error.toString(),
          retryable: retryable,
        ),
      );
      return;
    }
    _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_closed) return;
    final delay = _backoff.next();
    _setStatus(
      HostLinkStatus(
        HostLinkPhase.reconnecting,
        attempt: _backoff.attempt,
        nextRetryAt: DateTime.now().add(delay),
      ),
    );
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (_closed) return;
      unawaited(_openQuietly());
    });
  }

  /// Opens without letting a failure escape as an unhandled error: the link
  /// already published the status.
  Future<void> _openQuietly() async {
    try {
      await open();
    } catch (_) {
      // The link published the failure.
    }
  }

  void _fail(HostLinkError error) {
    _setStatus(HostLinkStatus(HostLinkPhase.failed, error: error));
  }

  void _setStatus(HostLinkStatus status) {
    if (_status == status) return;
    _status = status;
    if (!_statuses.isClosed) _statuses.add(status);
  }

  @override
  void kick() {
    if (_closed) return;
    if (_client == null) {
      unawaited(_openQuietly());
      return;
    }
    _client!.mux.reconnect();
  }

  @override
  void retry() {
    if (_closed) return;
    _backoff.attempt = 0;
    _retryTimer?.cancel();
    _opening = null;
    unawaited(_openQuietly());
  }

  Future<void> _restart() async {
    final old = _client;
    _client = null;
    _muxSub?.cancel();
    _muxSub = null;
    if (old != null) await old.close();
    if (_closed) return;
    _opening = null;
    unawaited(_openQuietly());
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _retryTimer?.cancel();
    await _kickSub?.cancel();
    await _muxSub?.cancel();
    final client = _client;
    _client = null;
    if (client != null) await client.close();
    await _statuses.close();
    await _clients.close();
  }
}
