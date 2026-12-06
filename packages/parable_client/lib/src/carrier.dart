/// Parable → DSH carrier.
///
/// `dsh_client` talks to its Host through a [DshCarrier]: a pluggable
/// transport that moves two kinds of traffic — unary RPC calls and
/// multiplexed logical streams. Parable speaks neither: it has plain REST
/// endpoints and one SSE stream.
///
/// This carrier bridges the two so the whole DSH stack above it (the
/// `DshClient`, the session watchers, `ChatTranscript`, and dsh-Go's chat
/// UI) keeps working against a Parable server.
///
/// ## How the follow stream is emulated
///
/// DSH expects `session/follow` to open a logical stream that first yields a
/// `snapshot` frame and then a sequence of `event` frames. Parable's SSE
/// stream delivers the same information in a different order and shape:
///
/// - Parable keeps no durable per-session event log, so the snapshot is
///   built from `GET /api/sessions/{id}/messages` (the stored messages) and
///   the live stream supplies the deltas.
/// - Parable's `text.delta` / `reasoning.delta` are streaming fragments, not
///   durable log records. DSH models a streaming attempt with the
///   `AssistantStream*` family, so those become assistant-stream frames
///   rather than log events.
/// - Everything else (`tool.call`, `tool.result`, `turn.end`, …) maps onto
///   the DSH log-event wire shape.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';

import 'http.dart';
import 'translate.dart';

/// The session id out of a request's session address.
///
/// DSH addresses a session as `{'kind': 'session', 'sessionId': ...}`; a
/// routed subagent child carries its parent instead. Most calls pass the id
/// directly (`request.sessionId`); `session/follow` and `session/page` pass
/// the address.
String sessionIdOfRequest(Object? request) {
  if (request is! Map) return '';
  final address = request['address'];
  if (address is Map && address['sessionId'] is String) {
    return address['sessionId'] as String;
  }
  if (request['sessionId'] is String) return request['sessionId'] as String;
  return '';
}

/// A Parable-backed transport for the DSH client.
class ParableCarrier extends DshCarrier {
  ParableCarrier(this.http);

  final ParableHttp http;

  @override
  String get kind => 'parable';

  @override
  DshTracer? get tracer => null;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = args['request'];
    final body = request is Map ? Map<String, Object?>.from(request) : <String, Object?>{};
    try {
      final value = await _dispatch(endpoint, body);
      return RpcOk(value);
    } on ParableHttpException catch (e) {
      if (e.statusCode == 401 || e.statusCode == 403) {
        // The mux treats a 401/403 as "needs user action" and stops retrying.
        throw DshHttpException(e.statusCode, e.message, body: e.body ?? '');
      }
      throw DshTransportException('parable: ${e.message}', e);
    } on Object catch (e) {
      throw DshTransportException('parable: $e', e);
    }
  }

  /// Maps one DSH endpoint onto Parable's REST surface.
  Future<Object?> _dispatch(String endpoint, Map<String, Object?> body) async {
    switch (endpoint) {
      case 'session/list':
        final list = await http.getJson('/api/sessions');
        final sessions = list['sessions'];
        return {
          'items': [
            if (sessions is List)
              for (final raw in sessions)
                if (raw is Map) _summaryJson(raw),
          ],
        };
      case 'session/create':
        final created = await http.postJson('/api/session/new', {
          if (body['cwd'] != null) 'workspace': body['cwd'],
        });
        return {'sessionId': created['id'] ?? ''};
      case 'session/rename':
        final id = _str(body['sessionId']);
        final title = _str(body['title']);
        await http.patchJson('/api/sessions/$id', {'title': title});
        return {'title': title};
      case 'session/projections':
        final id = _str(body['sessionId']);
        final sessions = await http.getJson('/api/sessions');
        final list = sessions['sessions'];
        if (list is List) {
          for (final raw in list) {
            if (raw is Map && raw['id'] == id) {
              return {'asOfSeq': -1, 'values': {'title': raw['title']}};
            }
          }
        }
        return null;
      case 'session/prompt':
        final id = _str(body['sessionId']);
        final content = body['content'];
        final text = _contentText(content);
        await http.postJson('/api/chat', {
          'session_id': id,
          'text': text,
          'mode': _mode(body['mode']),
        });
        return {};
      case 'session/cancel':
        await http.postJson('/api/interrupt', {'session_id': _str(body['sessionId'])});
        return {};
      case 'session/fork':
        final forked = await http.postJson('/api/session/fork', {
          'session_id': _str(body['sessionId']),
        });
        return {'sessionId': forked['id'] ?? forked['sessionId'] ?? ''};
      case 'session/page':
        // History: Parable stores messages, not a durable event log, so the
        // page is rebuilt from the stored messages.
        final id = sessionIdOfRequest(body);
        final messages = await http.getJson(
          '/api/sessions/$id/messages',
          query: {'limit': '20'},
        );
        return {
          'records': [
            for (final raw in _messageList(messages)) {'event': _messageLogEvent(raw)},
          ],
          'hasMore': false,
        };
      case 'session/modelCatalog':
        final models = await http.getJson('/api/models');
        return models;
      case 'session/selectModel':
        return {};
      case 'session/search':
        final query = _str(body['query']);
        final found = await http.getJson('/api/search/messages', query: {'q': query});
        return {
          'items': [
            if (found['sessions'] is List)
              for (final raw in found['sessions'] as List)
                if (raw is Map)
                  {
                    'sessionId': raw['id'] ?? '',
                    'snippet': raw['title'] ?? '',
                  },
          ],
          'hasMore': false,
        };
      case 'session/updateQueue':
        return {};
      case 'session/attachment':
        return {};
      case 'workspace/archiveSession':
        final id = _str(body['sessionId']);
        await http.postJson('/api/sessions/$id/archive', const {});
        return {'archivedSessionIds': [id]};
      case 'workspace/unarchiveSession':
        final id = _str(body['sessionId']);
        await http.postJson('/api/sessions/$id/unarchive', const {});
        return {'archivedSessionIds': <String>[]};
      case 'workspace/rename':
        return {};
      case 'workspace/pinSession':
        final id = _str(body['sessionId']);
        await http.patchJson('/api/sessions/$id', {'pinned': true});
        return {};
      case 'workspace/unpinSession':
        final id = _str(body['sessionId']);
        await http.patchJson('/api/sessions/$id', {'pinned': false});
        return {};
      case 'commands/execute':
        return {};
      case 'permissionPresets/catalog':
        return {'presets': const []};
      case 'credentials/describe':
        return {};
      case 'credentials/set':
      case 'credentials/unset':
        return {};
      case 'settings/describe':
        return {};
      case 'llm/listProviders':
        final providers = await http.getJson('/api/providers');
        return providers;
      case 'llm/listConfigurableProviders':
        return {'providers': const []};
      case 'agentPresets/list':
        return {'presets': const []};
      case 'agentPresets/read':
      case 'agentPresets/select':
        return {};
      case 'skills/list':
        return {'skills': const []};
      case 'goals/get':
        return {};
      case 'goals/create':
      case 'goals/edit':
      case 'goals/clear':
      case 'goals/pause':
      case 'goals/resume':
      case 'goals/complete':
        return {};
      case 'pluginInventory/list':
        return {'plugins': const []};
      case 'pluginManager/listPlugins':
        return {'plugins': const []};
      case 'cotTranslation/limits':
        return {};
      case 'cotTranslation/translate':
        return {};
      case 'schedule/catalog':
        return {'tasks': const []};
      case 'schedule/history':
        return {'runs': const []};
      default:
        // Unmapped endpoints answer with an empty result rather than failing
        // the whole call: the DSH UI treats most of them as optional.
        return const {};
    }
  }

  static String _str(Object? value) => value is String ? value : '';

  static String _mode(Object? value) {
    final mode = _str(value);
    if (mode == 'steer' || mode == 'queue') return mode;
    return 'queue';
  }

  /// Extracts the plain text of a DSH prompt content list.
  static String _contentText(Object? content) {
    if (content is! List) return '';
    final buffer = StringBuffer();
    for (final item in content) {
      if (item is Map && item['type'] == 'text' && item['text'] is String) {
        buffer.write(item['text'] as String);
      }
    }
    return buffer.toString();
  }

  /// One Parable session row as a DSH `SessionSummary` payload.
  static Map<String, Object?> _summaryJson(Map<Object?, Object?> raw) {
    final summary = ParableSessionSummary.fromJson(raw);
    return {
      'sessionId': summary.id,
      'updatedAt': summary.updatedAt.millisecondsSinceEpoch,
      'running': summary.running,
      'blank': summary.title.isEmpty || summary.title == 'New chat',
      'agentAvailable': true,
      'cwd': summary.workspace.isEmpty ? null : summary.workspace,
      'projections': {'asOfSeq': -1, 'values': {'title': summary.title}},
    };
  }

  static List<Object?> _messageList(Map<String, Object?> payload) {
    final messages = payload['messages'];
    return messages is List ? messages : const [];
  }

  /// One stored Parable message as a DSH log event.
  static Map<String, Object?> _messageLogEvent(Object? raw) {
    final message = parableMessageToDsh(raw, index: 0);
    final role = message.role;
    final data = <String, Object?>{
      'turn': 1,
      'step': 1,
      'message': dshMessageJson(message),
      // `user/message` puts the message directly in `data`; the other
      // families nest it under `data['message']`.
      if (role == MessageRole.user) ...dshMessageJson(message),
    };
    return logEventJson(
      seq: 0,
      type: role == MessageRole.user ? 'user/message' : 'assistant/message',
      data: data,
    );
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    return _ParableMuxLink(http, options);
  }

  @override
  Future<void> close() async => http.close();
}

/// The physical link: one SSE stream standing in for the mux WebSocket.
class _ParableMuxLink implements DshMuxLink {
  _ParableMuxLink(this.http, this.options);

  final ParableHttp http;
  final MuxOptions options;

  DshMuxFrameHandler? _onFrame;
  DshMuxLossHandler? _onLost;
  StreamSubscription<ParableEvent>? _subscription;

  /// The `HttpClient` backing the event stream, so the link can close just
  /// the event socket.
  HttpClient? _eventsClient;

  bool _lost = false;

  /// Logical streams opened on this link, keyed by stream id.
  final Map<String, _FollowStream> _streams = {};

  /// The `$events` stream id, set by the mux before the first frame arrives.
  String? _eventsStreamId;

  /// The ready handshake, buffered until the mux registers the `$events`
  /// stream.
  ///
  /// The link starts (and the SSE stream connects) before the mux calls
  /// `open` for `$events`, so `hello` can arrive first. Dropping it would
  /// leave the mux waiting for `ready` until its timeout, which looked like
  /// a hanging `listSessions`.
  Map<String, Object?>? _pendingReady;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    _onFrame = onFrame;
    _onLost = onLost;
    _eventsClient = HttpClient();
    _subscription = http
        .eventsOn(_eventsClient!)
        .listen(_onEvent, onError: _onError, onDone: _onDone, cancelOnError: true);
  }

  void _onEvent(ParableEvent event) {
    // The handshake: DSH expects a `ready` item on the `$events` stream.
    if (event.type == 'hello') {
      final ready = <String, Object?>{
        'type': 'ready',
        'clientId': 'parable',
        'host': {'home': ''},
      };
      if (_eventsStreamId == null) {
        _pendingReady = ready;
      } else {
        _emit(_eventsStreamId, ready);
      }
      return;
    }
    if (event.type == 'events.lost') {
      // The server dropped events; the client must re-read the store.
      for (final stream in _streams.values) {
        stream.invalidate();
        unawaited(stream.resync());
      }
      return;
    }
    for (final stream in _streams.values) {
      stream.accept(event);
    }
  }

  void _onError(Object error) {
    if (_lost) return;
    _lost = true;
    _onLost?.call(DshCarrierLostException('parable SSE error: $error'), error);
  }

  void _onDone() {
    if (_lost) return;
    _lost = true;
    _onLost?.call(const DshCarrierLostException('parable SSE stream closed'), null);
  }

  void _emit(String? streamId, Map<String, Object?> value) {
    if (streamId == null) return;
    _onFrame?.call({'type': 'item', 'streamId': streamId, 'value': value});
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (endpoint == r'$events') {
      _eventsStreamId = streamId;
      final ready = _pendingReady;
      if (ready != null) {
        _pendingReady = null;
        _emit(streamId, ready);
      }
      return;
    }
    if (endpoint != 'session/follow') {
      _emit(streamId, {
        'type': 'error',
        'streamId': streamId,
        'error': {'code': 'method_not_allowed', 'message': 'unsupported endpoint $endpoint'},
      });
      return;
    }
    final args = payload['args'];
    final request = args is Map ? args['request'] : null;
    // The follow request carries a session *address*:
    // `{'kind': 'session', 'sessionId': ...}`.
    final sessionId = sessionIdOfRequest(request);
    final stream = _FollowStream(http, streamId, sessionId, _emit);
    _streams[streamId] = stream;
    stream.start();
  }

  @override
  void sendItem(String streamId, Object? value) {
    // Uplink items are answers to host requests (approvals, questions).
    final stream = _streams[streamId];
    stream?.acceptUplink(value);
  }

  @override
  void endUplink(String streamId) {}

  @override
  void cancel(String streamId) {
    _streams.remove(streamId);
  }

  @override
  Future<void> close(int code, String reason) async {
    // `cancel()` on an SSE subscription waits for the HTTP response stream to
    // end, and a live event stream never ends on its own — so the socket is
    // closed first. Only the event stream's own client is closed here; the
    // REST client belongs to the carrier and stays usable.
    _eventsClient?.close(force: true);
    _eventsClient = null;
    await _subscription?.cancel();
    _subscription = null;
    _streams.clear();
  }
}

/// One `session/follow` logical stream.
class _FollowStream {
  _FollowStream(this.http, this.streamId, this.sessionId, this.emit);

  final ParableHttp http;
  final String streamId;
  final String sessionId;
  final void Function(String?, Map<String, Object?>) emit;

  /// The DSH sequence high-water mark already delivered.
  int _seq = 0;

  /// Assistant-stream revision, which DSH requires to be dense.
  int _revision = 0;

  /// Whether the assistant attempt is currently open.
  bool _streaming = false;

  /// The attempt id of the open assistant stream.
  String _attemptId = '';

  /// Buffer for a streaming text attempt, flushed as `text.done`.
  final StringBuffer _text = StringBuffer();

  /// Tool calls seen in the current step, keyed by call id.
  final Map<String, Map<String, Object?>> _toolCalls = {};

  /// Set when the server dropped events: the client must re-read the store,
  /// so the next snapshot is rebuilt from scratch.
  bool _invalidated = false;

  /// Marks the stream stale. [resync] consumes the flag.
  void invalidate() => _invalidated = true;

  /// Whether a resync is pending.
  bool get needsResync => _invalidated;

  /// Starts the stream: sends the snapshot, then the live events.
  Future<void> start() async {
    // The snapshot must arrive before any event frame, so it is produced
    // here and pushed immediately.
    final snapshot = await _buildSnapshot(limit: 20);
    emit(streamId, {'type': 'snapshot', ...snapshot});
  }

  /// Re-sends the snapshot after the server reported dropped events.
  Future<void> resync() async {
    if (!needsResync) return;
    _invalidated = false;
    _seq = 0;
    _revision = 0;
    _streaming = false;
    final snapshot = await _buildSnapshot(limit: 20);
    emit(streamId, {'type': 'snapshot', ...snapshot, 'isResync': true});
  }


  /// Whether this stored message carries a tool result rather than text the
  /// person typed.
  static bool _isToolResult(Object? raw) {
    if (raw is! Map) return false;
    final parts = raw['parts'];
    if (parts is! Map) return false;
    final user = parts['User'];
    if (user is! List || user.isEmpty) return false;
    for (final part in user) {
      if (part is Map && part.containsKey('ToolResult')) return true;
    }
    return false;
  }

  /// Builds the DSH snapshot frame from Parable's stored messages.
  Future<Map<String, Object?>> _buildSnapshot({int limit = 20}) async {
    final messages = await http.getJson(
      '/api/sessions/$sessionId/messages',
      query: {'limit': '$limit'},
    );
    final events = <Map<String, Object?>>[];
    var index = 0;
    for (final raw in messages['messages'] is List ? messages['messages'] as List : const []) {
      if (raw is! Map) continue;
      if (raw['hidden'] == true) continue;
      final message = parableMessageToDsh(raw, index: index++);
      final isUser = message.role == MessageRole.user;
      // A message whose only part is a tool result is the *answer* to a tool
      // call, not something the person typed: DSH wants it as a
      // `tool/result` event so it attaches to the call's card. Parable stores
      // it under role "user" (the model surface).
      final toolResults = message.parts.whereType<ToolCallPart>().isEmpty && _isToolResult(raw);
      if (toolResults) {
        events.add(
          logEventJson(
            seq: _seq++,
            type: 'tool/result',
            data: {
              'turn': 1,
              'step': 1,
              'message': dshMessageJson(message),
            },
          ),
        );
        continue;
      }
      final data = <String, Object?>{
        'turn': 1,
        'step': 1,
        'message': dshMessageJson(message),
        // `user/message` puts the message object directly in `data`.
        if (isUser) ...dshMessageJson(message),
      };
      events.add(
        logEventJson(
          seq: _seq++,
          type: isUser ? 'user/message' : 'assistant/message',
          data: data,
        ),
      );
    }
    return {
      'header': {
        'id': sessionId,
        'version': 1,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
        'isSeeded': false,
      },
      'cursor': _seq - 1,
      'records': events.map((e) => {'event': e}).toList(),
      'hasMore': false,
      'projections': {'asOfSeq': -1, 'values': const {}},
    };
  }

  /// Routes one Parable SSE event into the DSH frame vocabulary.
  void accept(ParableEvent event) {
    if (event.sessionId != null && event.sessionId != sessionId) return;
    switch (event.type) {
      case 'turn.start':
        _emitLog('turn/start', {'turn': 1});
      case 'text.delta':
        _beginStream();
        _text.write(event.data['text'] ?? '');
        _emitChunk({
          'type': 'text-delta',
          'index': 0,
          'text': event.data['text'] ?? '',
        });
      case 'reasoning.delta':
        _beginStream();
        _emitChunk({
          'type': 'reasoning-delta',
          'index': 0,
          'text': event.data['text'] ?? '',
        });
      case 'text.done':
        _closeStream(committed: true, committedEventType: 'assistant/message');
      case 'tool.call':
        final callId = _str(event.data['callId']);
        final name = _str(event.data['tool']);
        final args = event.data['args'];
        _toolCalls[callId] = {
          'callId': callId,
          'name': name,
          'arguments': args is Map ? _encode(args) : '{}',
        };
        _emitLog('tool/call', {
          'turn': 1,
          'step': 1,
          'callId': callId,
          'name': name,
          'arguments': args is Map ? _encode(args) : '{}',
        });
      case 'tool.result':
        final callId = _str(event.data['callId']);
        final output = event.data['output'];
        _emitLog('tool/result', {
          'turn': 1,
          'step': 1,
          'message': {
            'id': 'm_tool_$callId',
            'role': 'tool',
            'content': [
              {'type': 'text', 'text': output is String ? output : ''},
            ],
            'source': {'kind': 'tool'},
            'toolCallId': callId,
            if (event.data['ok'] == false) 'isError': true,
          },
          'error': event.data['ok'] == false
              ? {'name': 'Error', 'code': 'TOOL_FAILED', 'reason': _str(event.data['title'])}
              : null,
        });
      case 'turn.end':
        _closeStream(committed: false);
        _emitLog('turn/end', {
          'turn': 1,
          'reason': _turnReason(event.data['stopReason']),
        });
      case 'error':
        _emitLog('turn/end', {
          'turn': 1,
          'reason': 'error',
          'message': _str(event.data['message']),
        });
      case 'pending.changed':
        _emitLog('approval/asked', {
          'turn': 1,
          'approvalId': _str(event.data['callId']),
          'toolName': _str(event.data['tool']),
          'callId': _str(event.data['callId']),
        });
      default:
        // Unknown Parable events have no DSH equivalent.
        break;
    }
  }

  /// Answers an approval or question raised by the host.
  void acceptUplink(Object? value) {
    if (value is! Map) return;
    final callId = _str(value['call_id']);
    final decision = _str(value['decision']);
    if (callId.isEmpty) return;
    http
        .postJson('/api/permission', {'call_id': callId, 'decision': decision})
        .then((_) {})
        .catchError((Object _) {});
  }

  void _beginStream() {
    if (_streaming) return;
    _streaming = true;
    _attemptId = 'attempt_${_seq}';
    _text.clear();
    _revision++;
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'start',
        'attemptId': _attemptId,
        'revision': _revision,
        'turn': 1,
        'step': 1,
        'startedAfterSeq': _seq - 1,
      },
    });
  }

  void _emitChunk(Map<String, Object?> chunk) {
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'chunk',
        'attemptId': _attemptId,
        'revision': _revision,
        'index': chunk['index'] ?? 0,
        'time': DateTime.now().millisecondsSinceEpoch,
        'chunk': chunk,
      },
    });
  }

  void _closeStream({required bool committed, String? committedEventType}) {
    if (!_streaming) return;
    _streaming = false;
    emit(streamId, {
      'type': 'assistant-stream',
      'frame': {
        'type': 'end',
        'attemptId': _attemptId,
        'revision': _revision,
        'index': 0,
        'outcome': committed
            ? {'kind': 'committed', 'eventType': committedEventType, 'seq': _seq}
            : {'kind': 'abandoned'},
      },
    });
  }

  void _emitLog(String type, Map<String, Object?> data) {
    emit(streamId, {
      'type': 'event',
      'event': logEventJson(seq: _seq++, type: type, data: data),
    });
  }

  static String _str(Object? value) => value is String ? value : '';

  static String _encode(Object? value) {
    try {
      return const JsonEncoder().convert(value);
    } on JsonUnsupportedObjectError {
      return '{}';
    }
  }

  /// Parable's stop reasons mapped onto DSH's `TurnEndReason` vocabulary.
  static String _turnReason(Object? value) {
    final reason = _str(value);
    switch (reason) {
      case 'tool_use':
        return 'tool_use';
      case 'cancelled':
        return 'cancelled';
      case 'max_steps':
        return 'max_steps';
      case 'error':
        return 'error';
      default:
        return 'end_turn';
    }
  }

}
